import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct M10ApprovalRewriteTests {
    private func request(host: String = "poc", command: String = "echo original", rewritable: Bool? = true,
                         seconds: Int = 120) throws -> Approval {
        var context: [String: Any] = ["source": "approval-fixture"]
        if let rewritable { context["rewritable"] = rewritable }
        let wire: [String: Any] = [
            "id": "approval-1", "host": host, "command": command,
            "requested_at": APITime.string(.now), "ttl_secs": seconds,
            "risk_level": "low", "status": "pending", "context": context,
        ]
        return try Daemon.decode(Approval.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    @Test func bindsTheExactPendingRequestAndRejectsBlankOrUnchangedDrafts() throws {
        let original = try request()
        let revision = UUID()
        let workspace = UUID()
        let daemon = UUID().uuidString
        let plan = ApprovalRewritePlan(request: original, workspaceInstance: workspace,
                                       revision: revision, daemonInstance: daemon, serviceName: nil)
        #expect(plan.replacement("  echo revised\n") == "echo revised")
        #expect(plan.replacement("\n  ") == nil)
        #expect(plan.replacement("  echo original\n") == nil)
        #expect(plan.matches(original, workspaceInstance: workspace, revision: revision, daemonInstance: daemon))
        #expect(!plan.matches(original, workspaceInstance: UUID(), revision: revision, daemonInstance: daemon))
        #expect(!plan.matches(original, workspaceInstance: workspace, revision: UUID(), daemonInstance: daemon))
        #expect(!plan.matches(original, workspaceInstance: workspace, revision: revision, daemonInstance: "other"))
        let changed = try request(command: "echo changed")
        #expect(!plan.matches(changed, workspaceInstance: workspace, revision: revision, daemonInstance: daemon))
        #expect(!plan.matches(original.withStatus("approved"), workspaceInstance: workspace,
                              revision: revision, daemonInstance: daemon))
    }

    @Test func anAbsentOrFalseCapabilityCannotProduceAReplacement() throws {
        for flag: Bool? in [nil, false] {
            let fixed = try request(rewritable: flag)
            #expect(fixed.context?.rewritable == flag)
            let plan = ApprovalRewritePlan(request: fixed, workspaceInstance: UUID(), revision: UUID(),
                                           daemonInstance: "fixture-instance", serviceName: nil)
            #expect(plan.replacement("echo revised") == nil)
        }
    }

    @Test func prefillUsesThePendingRequestsTargetAndProtectsTheCurrentDraft() async throws {
        let host = Agent2SSHNative.Host(name: "poc", host: "127.0.0.1", user: "fixture", port: 2222)
        let local = try request(host: "local", rewritable: false)
        let workspace = Workspace()
        workspace.seedForTest(hosts: [host], approvals: [local])
        let model = ExecutionModel(workspace: workspace)
        model.launchPrefill(target: .host("poc"), command: "echo keep this")
        let mapping = await workspace.approvalExecutionPrefill(local)
        let prefill = try #require(mapping)
        let pending = model.launchPrefill(target: prefill.target, command: prefill.command)
        #expect(pending.target == .local)
        #expect(pending.command == local.command)
        #expect(pending.needsConfirmation)
        #expect(model.singleTarget == .host("poc"))
        #expect(model.singleCommand == "echo keep this")
        #expect(workspace.approvals == [local])
        #expect(model.singleRun == nil)
        model.cancelPrefill()
        #expect(model.singleTarget == .host("poc"))
        #expect(model.singleCommand == "echo keep this")

        let accepted = model.launchPrefill(target: prefill.target, command: prefill.command)
        model.applyPrefill(accepted)
        #expect(model.singleTarget == .local)
        #expect(model.singleCommand == local.command)
        #expect(model.singleRun == nil)
    }

    @Test func missingApprovalTargetDoesNotCreateAnExecutionDraft() async throws {
        let remote = try request(host: "missing")
        let workspace = Workspace()
        workspace.seedForTest(approvals: [remote])
        let mapping = await workspace.approvalExecutionPrefill(remote)
        #expect(mapping == nil)
        #expect(workspace.execution.model == nil)
        #expect(workspace.approvals == [remote])
    }
}
