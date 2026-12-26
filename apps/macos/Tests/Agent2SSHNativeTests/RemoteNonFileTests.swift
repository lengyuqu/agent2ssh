import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Remote non-file workflow")
struct RemoteNonFileTests {
    @Test func legacyAndScopedBindingsDoNotGrantOperations() throws {
        let legacy = Data("""
        {"health":{"ok":true,"version":"0.6.0","pid":4,"config_dir":"/fixture"},
         "hosts":[],"routes":[],"terminal":true,"files":false}
        """.utf8)
        let bound = try Daemon.decode(RemoteWorkflowBinding.self, from: legacy)
        #expect(bound.nonFile == nil)
        #expect(bound.terminal)
        for (raw, expected) in [("false", false), ("true", true)] {
            let payload = Data("{\"hosts\":[],\"routes\":[],\"non_file\":\(raw)}".utf8)
            let inventory = try Daemon.decode(RemoteWorkflowInventory.self, from: payload)
            #expect(inventory.nonFile == expected)
        }
    }

    private static let live = ProcessInfo.processInfo.environment["AGENT2SSH_M6_02_FIXTURE"] == "1"

    @Test(.enabled(if: RemoteNonFileTests.live))
    func selectedDaemonSuppliesAuditAndConsumesPtyOutputOnce() async throws {
        let cli = try #require(DaemonManagementCLI.bundled())
        let local = Daemon(settings: try DaemonSettings())
        let localHealth = try await local.prepare()
        let localRevision = try #require(localHealth.revision)
        let registry = try await cli.registry()
        let (remote, binding) = try await local.bindRemoteWorkflow(alias: "qa-peer",
                                                                  registry: registry.revision,
                                                                  revision: localRevision)
        let revision = try #require(binding.health.revision)
        #expect(binding.nonFile == true)
        let verified = try await remote.verifyReviewBinding(revision: revision)
        #expect(verified.instanceId == binding.health.instanceId)
        #expect(verified.instanceId != localHealth.instanceId)

        let inventory = try await remote.get(RemoteWorkflowInventory.self, "/access", revision: revision)
        let route = try #require(inventory.hostRoutes()["poc"])
        let body = PersistentSessionOpenBody(host: "poc", expectedRoute: RemoteEditorRoutePayload(route: route))
        let pty = try await remote.post(PersistentSessionOpenReply.self, "/sessions", body: body, revision: revision)
        let path = "/sessions/" + DaemonSettings.pathSegment(pty.id)
        let own = try await local.get([PersistentSession].self, "/sessions", revision: localRevision)
        #expect(!own.contains { $0.id == pty.id })
        do {
            let line = "printf 'm6-swift-%s\\n' peer"
            let sent = try await remote.post(SessionWriteAck.self, path + "/write",
                                             body: SessionWriteBody(input: line + "\n"), revision: revision)
            #expect(sent.ok)
            // Login output and command echo can arrive in earlier reads.
            // Keep the write single-shot and accumulate split PTY frames.
            let deadline = ContinuousClock.now + .seconds(10)
            var text = ""
            while !text.contains("m6-swift-peer") && ContinuousClock.now < deadline {
                let page = try await remote.getConsuming(SessionRead.self, path + "/read", revision: revision)
                text += page.output
                if page.output.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(text.components(separatedBy: "m6-swift-peer").count == 2)
            let next = try await remote.getConsuming(SessionRead.self, path + "/read", revision: revision)
            #expect(!next.output.contains("m6-swift-peer"))

            var query = AuditQuery()
            query.host = "poc"
            query.agent = "native-remote"
            query.search = "m6-swift-"
            let window = try #require(query.resolved())
            let rows = try await AuditService.fetchRows(daemon: remote, revision: revision, query: window)
            #expect(rows.entries.contains { $0.host == "poc" && $0.command.contains("m6-swift-") })
            let localRows = try await AuditService.fetchRows(daemon: local, revision: localRevision, query: window)
            #expect(localRows.entries.isEmpty)
        } catch {
            _ = try? await remote.mutate(Acknowledgment.self, path, method: "DELETE", revision: revision)
            throw error
        }
        let closed = try await remote.mutate(Acknowledgment.self, path, method: "DELETE", revision: revision)
        #expect(closed.ok)
    }
}
