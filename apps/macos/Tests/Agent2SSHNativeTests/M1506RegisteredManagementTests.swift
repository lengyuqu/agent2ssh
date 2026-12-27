import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1506RegisteredManagementTests {
    private let fullAccess: Set<String> = [
        "remote.workflow.management", "remote.workflow.private_management", "proxies.write", "keys.manage", "hosts.import_path",
        "remote.workflow.service_management", "containers.discover", "remote.workflow.non_file",
        "remote.workflow.advanced", "webdav.sync", "webdav.expected_target",
    ]

    @Test func managementModulesUseTheActiveRegisteredServiceAndItsOwnPermissions() {
        let presentation = RemoteWorkflowStore(management: nil)
        let service = registered(presentation)
        let exact = proxy("p1")
        let location = RemoteManagementLocation(.proxy(exact), workspace: service)

        #expect(location.matches(service))
        #expect(RemoteManagementDestination.importSSH.isAvailable(in: service))
        #expect(NavigationModule.proxies.isAvailable(in: service))
        #expect(NavigationModule.keys.isAvailable(in: service))
        #expect(NavigationModule.recordings.isAvailable(in: service))
        #expect(NavigationModule.sync.isAvailable(in: service))
        #expect(NavigationModule.containers.isAvailable(in: service))
        #expect(RemoteManagementDestination.review.isAvailable(in: service))
        #expect(RemoteManagementDestination(module: .sync) == .settings(.webdav))
        #expect(RemoteManagementDestination(module: .config) == .settings(.snapshots))

        let untrusted = registered(presentation, trusted: false)
        #expect(!location.matches(service))
        #expect(!location.matches(untrusted))
        #expect(NavigationModule.proxies.isAvailable(in: untrusted))
        #expect(!NavigationModule.sync.isAvailable(in: untrusted))
        #expect(!NavigationModule.recordings.isAvailable(in: untrusted))

        let limited = registered(presentation, permissions: [], settingsAllowed: false)
        #expect(!NavigationModule.proxies.isAvailable(in: limited))
        #expect(!NavigationModule.keys.isAvailable(in: limited))
        #expect(!RemoteManagementDestination.importSSH.isAvailable(in: limited))
        #expect(!RemoteManagementDestination.review.isAvailable(in: limited))
        #expect(!RemoteManagementDestination.settings(.webdav).isAvailable(in: limited))
        #expect(!RemoteManagementDestination.settings(.webdav).isAvailable(in: Workspace()))
    }

    @Test func proxyLocateRejectsMissingDuplicateAndReusedIds() {
        let target = proxy("p1")
        let other = proxy("p2")
        var replacement = target
        replacement.host = "replacement.invalid"

        #expect(RemoteManagementDestination.matchingProxy(target, in: [other, target]) == target)
        #expect(RemoteManagementDestination.matchingProxy(target, in: [other]) == nil)
        #expect(RemoteManagementDestination.matchingProxy(target, in: [other, replacement]) == nil)
        #expect(RemoteManagementDestination.matchingProxy(target, in: [target, replacement]) == nil)
    }

    @Test func normalPaletteReadsTheRegisteredTargetThenRequiresExplicitConfirmation() async throws {
        let presentation = RemoteWorkflowStore(management: nil)
        let dav = WebDavFixture()
        let service = registered(presentation, dav: dav)
        let row = try #require(PaletteModel.commands(for: service).first { $0.id == "tool:webdav-sync" })
        guard case .webDavSync(let request) = row.destination else {
            Issue.record("Expected the WebDAV confirmation destination")
            return
        }
        #expect(row.isEnabled)
        #expect(dav.reads == 0)
        var opens = 0
        #expect(await request.prepareRegistered(in: service) { opens += 1; return true })
        let canceled = try #require(service.webdav.pendingConfirmation)
        #expect(canceled.target == DesktopWebDavTarget(dav.configView))
        #expect(canceled.message.contains(dav.path))
        #expect(opens == 1 && dav.reads == 1 && dav.attempts.isEmpty)
        service.webdav.cancelConfirmation(id: canceled.id)
        #expect(!(await service.webdav.confirmPending(id: canceled.id, presentedWorkspace: service)))
        #expect(dav.attempts.isEmpty)

        let fresh = WebDavPaletteRequest(service)
        #expect(await fresh.prepareRegistered(in: service) { true })
        let confirmed = try #require(service.webdav.pendingConfirmation)
        #expect(await service.webdav.confirmPending(id: confirmed.id, presentedWorkspace: service))
        #expect(!(await service.webdav.confirmPending(id: confirmed.id, presentedWorkspace: service)))
        #expect(dav.attempts == [DesktopWebDavTarget(dav.configView)])
        #expect(dav.writes == 1)
    }

    @Test func changedTargetsDraftsAndSwitchesCannotWriteOrRetarget() async throws {
        let presentation = RemoteWorkflowStore(management: nil)
        let dav = WebDavFixture()
        let first = registered(presentation, dav: dav)
        await first.webdav.loadConfig()
        let captured = WebDavPaletteRequest(first)
        dav.path = "replacement/backup.a2s"
        #expect(!(await captured.prepareRegistered(in: first) {
            Issue.record("Opened a replaced target")
            return true
        }))
        #expect(first.webdav.pendingConfirmation == nil)
        #expect(dav.attempts.isEmpty)

        let current = WebDavPaletteRequest(first)
        first.webdav.setRemotePath("unsaved/draft.a2s")
        #expect(!current.availability(in: first).isEnabled)
        #expect(first.webdav.draftRemotePath == "unsaved/draft.a2s")

        let otherDav = WebDavFixture()
        let second = registered(presentation, dav: otherDav)
        #expect(!(await current.prepareRegistered(in: second) { true }))
        #expect(await WebDavPaletteRequest(second).prepareRegistered(in: second) { true })
        let confirmation = try #require(second.webdav.pendingConfirmation)
        presentation.seedActiveForTest(first)
        #expect(!(await second.webdav.confirmPending(id: confirmation.id, presentedWorkspace: second)))
        #expect(dav.attempts.isEmpty && otherDav.attempts.isEmpty)
    }

    @Test func serverChecksTheFrozenTargetAndLostReceiptsAreNeverResent() async throws {
        let presentation = RemoteWorkflowStore(management: nil)
        let dav = WebDavFixture()
        let service = registered(presentation, dav: dav)
        #expect(await WebDavPaletteRequest(service).prepareRegistered(in: service) { true })
        let stale = try #require(service.webdav.pendingConfirmation)
        dav.path = "external/change.a2s"
        #expect(await service.webdav.confirmPending(id: stale.id, presentedWorkspace: service))
        #expect(dav.attempts == [stale.target].compactMap { $0 })
        #expect(dav.writes == 0)

        dav.loseReceipt = true
        #expect(await WebDavPaletteRequest(service).prepareRegistered(in: service) { true })
        let unknown = try #require(service.webdav.pendingConfirmation)
        #expect(await service.webdav.confirmPending(id: unknown.id, presentedWorkspace: service))
        #expect(!(await service.webdav.confirmPending(id: unknown.id, presentedWorkspace: service)))
        #expect(dav.attempts.count == 2 && dav.writes == 1)
        #expect(service.webdav.actionError != nil)
    }

    @Test func residentShortcutUsesTheSelectedServiceEnvironmentAndRefusesDisappearedSessions() {
        let session = ResidentSessionSummary(id: "resident", host: "local:named", label: "", idleSecs: nil, dead: false)
        #expect(RegisteredResidentOneShot.resolve("resident", sessions: [session]) == .namedEnvironment("local:named"))
        #expect(RegisteredResidentOneShot.resolve("removed", sessions: [session]) == nil)
        #expect(RegisteredResidentOneShot.resolve(nil, sessions: [session]) == .local)
        let presentation = RemoteWorkflowStore(management: nil)
        let first = registered(presentation)
        let frozen = RegisteredResidentOneShot(first)
        #expect(frozen.matches(first))
        let second = registered(presentation)
        #expect(!frozen.matches(first) && !frozen.matches(second))
        #expect(!first.execution.openRegisteredOneShot(frozen))
        #expect(first.execution.model == nil)
    }

    private func registered(_ workflow: RemoteWorkflowStore, dav: WebDavFixture = WebDavFixture(),
                            permissions: Set<String>? = nil, settingsAllowed: Bool = true,
                            trusted: Bool = true) -> Workspace {
        let service = Workspace()
        let capabilities = permissions ?? fullAccess
        service.seedForTest(capabilities: capabilities)
        service.seedRegisteredPresentationForTest(alias: "qa-service", workflow: workflow,
                                                  settingsAllowed: settingsAllowed, trustedTransport: trusted)
        service.webdav.bind(dav, revision: service.hostRevision, capabilities: capabilities,
                            requiresExpectedTarget: true)
        return service
    }

    private func proxy(_ id: String) -> HostProxy {
        HostProxy(id: id, name: "Same name", protocolName: "http",
                  host: "proxy.invalid", port: 8080, username: nil)
    }
}

@MainActor
private final class WebDavFixture: WebDavService {
    var path = "fixture/backup.a2s"
    var reads = 0
    var attempts: [DesktopWebDavTarget] = []
    var writes = 0
    var loseReceipt = false

    private let status = DesktopWebDavStatus(
        configured: true, enabled: true, lastAction: "upload", lastSuccess: true, lastMessage: nil,
        lastSyncAt: nil, lastUploadedBytes: nil, lastRemotePath: nil, portableDigest: nil,
        syncState: "in_sync", syncSummary: "fixture")

    var configView: DesktopWebDavConfigView {
        DesktopWebDavConfigView(enabled: true, configured: true, url: "https://dav.invalid",
                                username: "fixture", remotePath: path, passwordConfigured: true,
                                syncPasswordConfigured: true, status: status)
    }

    func config() async throws -> DesktopWebDavConfigView {
        reads += 1
        return configView
    }

    func push(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        attempts.append(expected)
        guard expected == DesktopWebDavTarget(configView) else {
            throw DaemonError(message: "Target changed", status: 412)
        }
        writes += 1
        if loseReceipt { throw DaemonError(message: "Response lost", kind: .resultUnknown) }
        return status
    }

    func update(_ request: DesktopWebDavUpdateRequest) async throws -> DesktopWebDavConfigView {
        throw DaemonError(message: "Unexpected update")
    }

    func test() async throws -> DesktopWebDavStatus { throw DaemonError(message: "Unexpected test") }

    func pull() async throws -> DesktopWebDavPullResult { throw DaemonError(message: "Unexpected pull") }

    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult {
        throw DaemonError(message: "Unexpected restore")
    }
}
