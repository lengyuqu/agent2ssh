import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1603RemoteSyncToolsTests {
    @Test func registeredExportFreezesTargetAndRechecksDifferencesIgnoringRowOrder() async throws {
        let service = SshSyncFixture()
        let store = boundStore(service)
        let target = try #require(service.registeredSyncToolsTarget)
        await store.loadSshSyncDiff()
        store.beginSshExport(registeredTarget: target)
        let firstPlan = try #require(store.pendingConfirmation)
        #expect(firstPlan.message.contains(RegisteredSyncToolsTarget.sshInclude))
        #expect(service.registeredWrites.isEmpty)
        store.cancelConfirmation()
        #expect(!(await store.confirmPending(id: firstPlan.id)))

        store.beginSshExport(registeredTarget: target)
        let current = try #require(store.pendingConfirmation)
        #expect(!(await store.confirmPending(id: firstPlan.id)))
        service.matching.reverse()
        #expect(await store.confirmPending(id: current.id))
        #expect(service.registeredWrites == [target])
        #expect(service.localWrites == 0)
        #expect(store.lastSshExport?.path == "/fixture/.ssh/config.d/agent2ssh.conf")
    }

    @Test func changedDiffAndChangedTargetRejectTheFrozenPlan() async throws {
        let service = SshSyncFixture()
        let store = boundStore(service)
        let target = try #require(service.registeredSyncToolsTarget)
        await store.loadSshSyncDiff()
        store.beginSshExport(registeredTarget: target)
        service.matching = ["one", "replacement"]
        #expect(!(await store.confirmPending()))
        #expect(store.sshDiff?.matching == ["one", "replacement"])
        #expect(store.sshError != nil)

        store.beginSshExport(registeredTarget: target)
        #expect(store.pendingConfirmation != nil)
        service.afterRead = {
            service.registeredSyncToolsTarget = .init(
                serviceName: target.serviceName, instance: target.instance, hostRevision: UUID())
        }
        #expect(!(await store.confirmPending()))
        #expect(service.registeredWrites.isEmpty)
        #expect(service.localWrites == 0)
    }

    @Test func unknownReceiptRefreshesReadOnlyAndCannotReplayConfirmation() async throws {
        let service = SshSyncFixture()
        let store = boundStore(service)
        let target = try #require(service.registeredSyncToolsTarget)
        service.loseReceipt = true
        await store.loadSshSyncDiff()
        store.beginSshExport(registeredTarget: target)
        let confirmation = try #require(store.pendingConfirmation)
        #expect(await store.confirmPending(id: confirmation.id))
        #expect(!(await store.confirmPending(id: confirmation.id)))
        #expect(service.registeredWrites == [target])
        #expect(service.localWrites == 0)
        #expect(service.reads == 3)
        #expect(store.sshNotice != nil)
        #expect(store.lastSshExport == nil)
    }

    @Test func decodesStructuredDoctorReport() throws {
        let report = try Daemon.decode(RegisteredServiceDoctorReport.self, from: Data("""
        {"version":"0.6.0","uptime_secs":23,"overall_status":"error","checks":[
          {"id":"daemon","status":"ok","detail":"serving"},
          {"id":"hosts_config","status":"error","detail":"invalid"},
          {"id":"embedded_ssh","status":"ok","detail":"built_in"}
        ]}
        """.utf8))
        #expect(report.version == "0.6.0")
        #expect(report.uptimeSecs == 23)
        #expect(report.overallStatus == .error)
        #expect(report.checks.map(\.id) == [.daemon, .hostsConfig, .embeddedSSH])
        #expect(report.checks[1].detail == .invalid)
    }

    private func boundStore(_ service: SshSyncFixture) -> ConfigSyncStore {
        let store = ConfigSyncStore()
        store.bind(service, revision: UUID(), capabilities: ["remote.workflow.extended_settings"])
        return store
    }
}

@MainActor
private final class SshSyncFixture: ConfigSyncService {
    var registeredSyncToolsTarget: RegisteredSyncToolsTarget? = .init(
        serviceName: "ssh-fixture", instance: UUID(), hostRevision: UUID())
    var matching = ["one", "two"]
    var afterRead: (() -> Void)?
    var loseReceipt = false
    var reads = 0
    var registeredWrites: [RegisteredSyncToolsTarget] = []
    var localWrites = 0

    func sshSyncDiff() async throws -> SshSyncDiff {
        reads += 1
        afterRead?()
        return .init(onlyInAgent2Ssh: [], onlyInSshConfig: [], conflicts: [], matching: matching,
                     summary: "\(matching.count) matching")
    }

    func sshSyncExport(expected target: RegisteredSyncToolsTarget) async throws -> SshSyncExportResult {
        registeredWrites.append(target)
        if loseReceipt { throw DaemonError(message: "fixture lost response", kind: .resultUnknown) }
        return .init(path: "/fixture/.ssh/config.d/agent2ssh.conf", hostsExported: 2)
    }

    func sshSyncExport() async throws -> SshSyncExportResult {
        localWrites += 1
        throw unexpected
    }

    private let unexpected = DaemonError(message: "Unexpected ConfigSyncService fixture call")
    func listSnapshots() async throws -> [ConfigSnapshotInfo] { throw unexpected }
    func createSnapshot(label: String?) async throws -> ConfigSnapshotInfo { throw unexpected }
    func restoreSnapshot(id: String) async throws -> ConfigSnapshotRestoreResponse { throw unexpected }
    func deleteSnapshot(id: String) async throws -> Bool { throw unexpected }
    func listTemplates() async throws -> [ConfigTemplateInfo] { throw unexpected }
    func applyTemplate(id: String) async throws -> ConfigTemplateApplyResponse { throw unexpected }
    func exportTeamConfig() async throws -> Data { throw unexpected }
    func previewTeamImport(_ bundle: Data) async throws -> TeamConfigImportPreview { throw unexpected }
    func importTeamConfig(_ bundle: Data) async throws -> TeamConfigImportResult { throw unexpected }
}
