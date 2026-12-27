import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M11_01_FIXTURE"] != nil,
                "Run scripts/m11-01-live.py against the isolated two-service fixture"))
@MainActor struct M11ApprovalLiveTests {
    private struct Fixture: Decodable {
        let root: String
        let registry: String
        let fixed: String
        let remote: String
    }

    @Test func realLocalAndPeerCopyUseTheirOwnRulesAndRefuseAClosedOrForeignReview() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M11_01_FIXTURE"])
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let root = URL(fileURLWithPath: fixture.root).resolvingSymlinksInPath()
        let settings = try DaemonSettings()
        let profile = root.appending(path: "local/profile").resolvingSymlinksInPath()
        try #require(root.lastPathComponent.hasPrefix("a11-01-"))
        try #require(root.deletingLastPathComponent().path == URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path)
        try #require(profile.path == settings.directory.resolvingSymlinksInPath().path)
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)
        let health = try await Daemon(settings: settings).prepare()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == profile.path)

        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        let fixed = try await pending(fixture.fixed, in: workspace)
        let peer = try await workspace.remoteWorkspace(alias: "qa-peer", registry: fixture.registry)
        peer.start()
        defer { peer.stop() }
        let remote = try await pending(fixture.remote, in: peer)
        let remoteRewrite = try #require(peer.approvalRewritePlan(remote))

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for client in [workspace, peer] {
            client.clipboard.writeClipboard = { text in
                board.clearContents()
                return board.setString(text, forType: .string)
            }
        }
        func copied(_ result: ClipboardCopyResult) -> Bool {
            if case .copied = result { return true }
            return false
        }
        let localCopy = await workspace.copyApprovalCommand(fixed, sourceID: UUID())
        #expect(copied(localCopy))
        #expect(board.string(forType: .string) ==
                fixed.command.replacingOccurrences(of: "M11_SECRET", with: "[local redacted]"))

        let draft = "echo M11_SECRET_PEER 中文"
        let peerCopy = await peer.copyApprovalCommand(remote, draft: draft, plan: remoteRewrite, sourceID: UUID())
        #expect(copied(peerCopy))
        #expect(board.string(forType: .string) == "echo [peer redacted]_PEER 中文")
        let peerPrefill = await peer.approvalExecutionPrefill(remote, draft: draft, plan: remoteRewrite)
        #expect(peerPrefill?.command == draft)
        #expect(peerPrefill?.target == .host("poc"))

        let plan = try await workspace.prepareApprovalListDecision(fixed, decision: .reject)
        #expect(plan.serviceName == nil)
        await #expect(throws: DaemonError.self) { try await peer.confirmApprovalReview(plan) { true } }
        await #expect(throws: DaemonError.self) { try await workspace.confirmApprovalReview(plan) { false } }
        #expect(try await workspace.approvalsSnapshot().contains(fixed))
        #expect(try await peer.approvalsSnapshot().contains(remote))

        let rules = profile.appending(path: "copy_redact_rules.json")
        let prior = try Data(contentsOf: rules)
        defer { try? prior.write(to: rules, options: .atomic) }
        try Data("invalid synthetic rules".utf8).write(to: rules, options: .atomic)
        let failed = await workspace.copyApprovalCommand(fixed, sourceID: UUID())
        guard case .failed = failed else {
            Issue.record("Expected corrupt real copy rules to surface a failure.")
            return
        }
        #expect(board.string(forType: .string) == "echo [peer redacted]_PEER 中文")
    }

    private func pending(_ id: String, in workspace: Workspace) async throws -> Approval {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if let approval = workspace.approvals.first(where: { $0.id == id }) { return approval }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw DaemonError(message: "M11 fixture approval was not visible")
    }
}
