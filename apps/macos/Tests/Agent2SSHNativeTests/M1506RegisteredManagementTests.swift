import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1506RegisteredManagementTests {
    private let fullAccess: Set<String> = [
        "remote.workflow.management", "remote.workflow.private_management", "proxies.write", "keys.manage", "hosts.import_path",
        "remote.workflow.service_management", "containers.discover", "remote.workflow.non_file",
        "remote.workflow.advanced", "webdav.dataset.v2",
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

    @Test func paletteOnlyOpensTheSelectedRegisteredDataset() async throws {
        let presentation = RemoteWorkflowStore(management: nil)
        let service = registered(presentation)
        let request = WebDavPaletteRequest(service)
        #expect(await request.prepareRegistered(in: service) { true })
        #expect(service.webdav.dataset.palettePreviewID != nil)
        let other = registered(presentation)
        #expect(!(await request.prepareRegistered(in: other) { true }))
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

    private func registered(_ workflow: RemoteWorkflowStore,
                            permissions: Set<String>? = nil, settingsAllowed: Bool = true,
                            trusted: Bool = true) -> Workspace {
        let service = Workspace()
        let capabilities = permissions ?? fullAccess
        service.seedForTest(capabilities: capabilities)
        service.seedRegisteredPresentationForTest(alias: "qa-service", workflow: workflow,
                                                  settingsAllowed: settingsAllowed, trustedTransport: trusted)
        if capabilities.contains("webdav.dataset.v2") && settingsAllowed && trusted {
            service.webdav.bindDataset(DatasetFixture(), revision: service.hostRevision,
                                       identity: "fixture", isLocal: false) { true }
        }
        return service
    }

    private func proxy(_ id: String) -> HostProxy {
        HostProxy(id: id, name: "Same name", protocolName: "http",
                  host: "proxy.invalid", port: 8080, username: nil)
    }
}
