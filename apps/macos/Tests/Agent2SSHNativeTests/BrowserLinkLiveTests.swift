import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct BrowserLinkLiveTests {
    private nonisolated static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M11_LINK_FIXTURE"]

    @Test(.enabled(if: BrowserLinkLiveTests.fixture != nil))
    func independentLinksPinTheSelectedSSHRouteForPermissions() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture))
        try #require(root.path.hasPrefix("/private/tmp/a5-"))
        let local = Workspace()
        local.start()
        defer { local.stop() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !local.available || local.sharedHostRoute("poc") == nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(60))
        }
        let registry = try await #require(DaemonManagementCLI.bundled()).registry()
        let peer = try await local.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { peer.stop() }
        let link = BrowserFileLink()
        defer { link.close() }
        var ids = Set<UUID>()
        for (workspace, endpoint) in [(local, "local"), (peer, "peer")] {
            let revision = try #require(workspace.hostRevision)
            let route = try #require(workspace.sharedHostRoute("poc"))
            let api = try await link.open(workspace: workspace, route: route, revision: revision)
            #expect(ids.insert(api.terminal).inserted)
            #expect(link.isConnected && link.hostKey != nil)
            let path = root.appending(path: endpoint + "/files/browser.txt").path
            let target = "/sftp/terminal/" + api.terminal.uuidString + "/advanced" +
                (endpoint == "peer" ? "?host=poc" : "")
            func action<T: Decodable & Sendable>(_ type: T.Type, _ request: SftpAdvancedRequest) async throws -> T {
                var body = request
                body.expectedRoute = RemoteEditorRoutePayload(route: route)
                return try await workspace.sharedPost(type, target, capability: "sftp.terminal.advanced",
                    revision: revision, body: body, timeout: 20, bindLocalInstance: true)
            }
            let initial = try await action(SftpStatReply.self, .init(operation: .stat, paths: [path]))
            let selected = try #require(initial.entries.first?.target)
            #expect(selected.mode == 0o600)
            let mode: UInt32 = endpoint == "peer" ? 0o640 : 0o644
            let grant = try await action(SftpModeGrant.self, .init(operation: .prepareChmod, targets: [selected], mode: mode))
            let reply = try await action(SftpModeReply.self, .init(operation: .commitChmod, grant: grant.grant))
            #expect(reply.verifies([selected], mode: mode))
            let current = try await action(SftpStatReply.self, .init(operation: .stat, paths: [path]))
            #expect(current.entries.first?.target?.mode == mode)
            #expect(workspace.tabs.live.isEmpty)
            link.close()
            #expect(!link.isConnected)
        }
    }
}
