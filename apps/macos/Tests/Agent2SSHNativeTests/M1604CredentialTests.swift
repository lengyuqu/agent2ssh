import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1604CredentialTests {
    @Test func registeredOverviewHidesStateUnlessCurrentAccessIsAvailable() throws {
        var inputs = OverviewInputs()
        inputs.remoteService = "registered-fixture"
        inputs.available = true
        inputs.credentialsSupported = true
        inputs.credentialStatus = .init(initialized: true, unlocked: true, migrationWarning: "synthetic-marker",
                                        automatic: false, keyMissing: false)

        let restricted = try #require(OverviewModel.build(inputs).card(.credentials))
        #expect(restricted.actionTitle.isEmpty)
        #expect(restricted.state == .unknown(L("不可用")))

        inputs.remoteCredentialsAvailable = true
        let connected = try #require(OverviewModel.build(inputs).card(.credentials))
        #expect(connected.state == .ready)
        #expect(connected.route == .credentials)
        #expect(!connected.actionTitle.isEmpty)
        #expect(!connected.detail.contains("synthetic-marker"))

        inputs.available = false
        let offline = try #require(OverviewModel.build(inputs).card(.credentials))
        #expect(offline.actionTitle.isEmpty)
        #expect(offline.value != connected.value)
    }

    @Test func recoveryGuideFollowsPeerStatusAndRecognizesAutomaticFirstSave() {
        let empty = CredentialStatus(initialized: false, unlocked: false, migrationWarning: nil,
                                     automatic: false, keyMissing: false)
        let ready = CredentialStatus(initialized: false, unlocked: false, migrationWarning: nil,
                                     automatic: true, keyMissing: false)
        let locked = CredentialStatus(initialized: true, unlocked: false, migrationWarning: nil,
                                      automatic: false, keyMissing: false)
        let wrapped = CredentialStatus(initialized: true, unlocked: false, migrationWarning: nil,
                                       automatic: true, keyMissing: false)
        let missing = CredentialStatus(initialized: true, unlocked: false, migrationWarning: nil,
                                       automatic: true, keyMissing: true)
        #expect(ready.registeredRecoveryGuide == nil)
        #expect(empty.registeredRecoveryGuide == L("请在登记服务所在设备初始化凭据库，然后刷新状态。"))
        #expect(locked.registeredRecoveryGuide == L("请在登记服务所在设备解锁凭据库，然后刷新状态。"))
        #expect(wrapped.registeredRecoveryGuide == L("请在登记服务所在设备使用原主密码恢复已有凭据，然后刷新状态。"))
        #expect(missing.registeredRecoveryGuide == L("请在登记服务所在设备恢复系统钥匙串或本机密钥文件，然后刷新状态。"))
    }

    @Test func registeredCredentialStoreDisablesMasterPasswordAndInvalidatesBindingOnDenial() throws {
        let daemon = Daemon(settings: try .init(environment: [
            "AGENT2SSH_CONFIG_DIR": "/synthetic/m1604",
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:1",
        ]))
        let store = CredentialStore()
        let revision = UUID()
        store.bindRegistered(daemon, revision: revision) { true }
        let original = store.bindingID
        #expect(store.canRead)
        #expect(!store.canUnlock && !store.canChangePassword)
        #expect(store.invalidateRegisteredAccess(ifDenied: DaemonError(message: "synthetic", status: 403)))
        #expect(store.status == nil)
        #expect(store.pending.isEmpty && store.answerStates.isEmpty)
        #expect(store.bindingID != original)
        #expect(!store.canRead)
        store.bindRegistered(daemon, revision: revision) { false }
        #expect(store.bindingID != original)
        #expect(!store.canRead)
        store.reset()
    }

    @Test func cacheTargetRejectsReusedAliasAndChangedJump() throws {
        let alias = "peer/host + key"
        let host = Agent2SSHNative.Host(name: alias, host: "peer.example", jumpHost: "jump")
        let jump = Agent2SSHNative.Host(name: "jump", host: "initial.example")
        let replacement = Agent2SSHNative.Host(name: "jump", host: "changed.example")
        let original = try #require(SharedHostRoute(alias: alias, hosts: [host, jump], proxies: []))
        let modified = try #require(SharedHostRoute(alias: alias, hosts: [host, replacement], proxies: []))
        let target = PassphraseCacheHost(id: alias, route: RemoteEditorRoutePayload(route: original))
        #expect(target.matches(alias, route: original))
        #expect(!target.matches("other", route: original))
        #expect(!target.matches(alias, route: modified))
        #expect(DaemonSettings.pathSegment(alias) == "peer%2Fhost%20%2B%20key")
    }
}
