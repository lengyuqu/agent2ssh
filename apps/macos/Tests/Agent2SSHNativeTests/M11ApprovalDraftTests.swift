import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct M11ApprovalDraftTests {
    private let host = Host(name: "fixture", host: "127.0.0.1", user: "fixture", port: 2222)

    private func request(command: String = "echo fixture", rewritable: Bool = true,
                         expiresIn: Int = 90) -> Approval {
        Approval(id: "test-approval", host: host.name, command: command, riskLevel: "low",
                 requestedAt: APITime.string(.now), ttlSecs: expiresIn, status: "pending",
                 context: .init(hostAddress: nil, source: nil, reason: nil, changeId: nil,
                                riskDetails: nil, rewritable: rewritable),
                 rewrittenCommand: nil, revokedAt: nil)
    }

    @Test func draftTextAndTargetAreProtectedByTheExistingExecutionConfirmation() async throws {
        let workspace = Workspace()
        let original = request()
        workspace.seedForTest(hosts: [host], approvals: [original],
                              capabilities: ["approval.notification_instance"],
                              recoveryIdentity: ("/tmp/m11-approval-test", "fixture-instance"))
        let plan = try #require(workspace.approvalRewritePlan(original))
        let draft = "  echo edited\n"
        let draftPrefill = await workspace.approvalExecutionPrefill(original, draft: draft, plan: plan)
        let mapped = try #require(draftPrefill)
        #expect(mapped.target == .host(host.name))
        #expect(mapped.command == draft)
        let blankPrefill = await workspace.approvalExecutionPrefill(original, draft: "\n\t ", plan: plan)
        #expect(blankPrefill?.command == original.command)

        let model = ExecutionModel(workspace: workspace)
        model.launchPrefill(target: .local, command: "echo old draft")
        let proposed = model.launchPrefill(target: mapped.target, command: mapped.command)
        #expect(proposed.needsConfirmation)
        model.cancelPrefill()
        #expect(model.singleTarget == .local)
        #expect(model.singleCommand == "echo old draft")
        model.applyPrefill(model.launchPrefill(target: mapped.target, command: mapped.command))
        #expect(model.singleTarget == .host(host.name))
        #expect(model.singleCommand == draft)
        #expect(model.singleRun == nil)
        #expect(workspace.approvals == [original])

        let closed = await workspace.openApprovalInExecution(original, draft: draft, plan: plan) { false }
        #expect(!closed)
        #expect(workspace.execution.model == nil)
        workspace.seedForTest(hosts: [host], approvals: [original], capabilities: ["approval.notification_instance"],
                              recoveryIdentity: ("/tmp/m11-approval-test", "replaced-instance"))
        let refused = await workspace.approvalExecutionPrefill(original, draft: draft, plan: plan)
        #expect(refused == nil)
    }

    @Test func fixedRequestCopiesRedactedTextAndKeepsClipboardOnFailure() async throws {
        let workspace = Workspace()
        let fixed = request(command: "echo M11_SYNTHETIC", rewritable: false)
        workspace.seedForTest(hosts: [host], approvals: [fixed])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        workspace.clipboard.writeClipboard = { text in
            board.clearContents()
            return board.setString(text, forType: .string)
        }
        workspace.clipboard.redact = { input in
            #expect(input == fixed.command)
            return "echo [redacted]"
        }
        let source = UUID()
        let copied = await workspace.copyApprovalCommand(fixed, sourceID: source)
        #expect(copied == .copied(originalBytes: fixed.command.utf8.count, redactedBytes: 15))
        #expect(board.string(forType: .string) == "echo [redacted]")

        workspace.clipboard.redact = { _ in
            throw DaemonError(message: "copy redaction rules are unavailable", status: 500, kind: .response)
        }
        let failed = await workspace.copyApprovalCommand(fixed, sourceID: source)
        if case .failed(let message) = failed {
            #expect(message.contains("脱敏"))
        } else {
            Issue.record("Expected an explicit copy-redaction failure.")
        }
        #expect(board.string(forType: .string) == "echo [redacted]")
        let mapped = await workspace.approvalExecutionPrefill(fixed)
        #expect(mapped?.target == .host(host.name))
        #expect(mapped?.command == fixed.command)
        #expect(workspace.approvals == [fixed])
    }

    @Test func expiredRequestAndClosedCopySourceCannotWrite() async {
        let workspace = Workspace()
        let live = request()
        workspace.seedForTest(hosts: [host], approvals: [live])
        var open = true
        workspace.clipboard.redact = { _ in
            open = false
            return "[redacted]"
        }
        workspace.clipboard.writeClipboard = { _ in
            Issue.record("A reply after the source closes cannot write the clipboard.")
            return true
        }
        let copy = await workspace.copyApprovalCommand(live, sourceID: UUID()) { open }
        #expect(copy == .superseded)
        let expired = request(expiresIn: -1)
        workspace.seedForTest(hosts: [host], approvals: [expired])
        let mapped = await workspace.approvalExecutionPrefill(expired)
        #expect(mapped == nil)
    }

    @Test func keyboardSelectionFollowsVisibleIDsAndStopsAtEitherEnd() {
        let ids = ["first", "second", "third"]
        #expect(ApprovalPanel.adjacentApprovalID(nil, in: ids, direction: 1) == "first")
        #expect(ApprovalPanel.adjacentApprovalID("second", in: ids, direction: -1) == "first")
        #expect(ApprovalPanel.adjacentApprovalID("second", in: ids, direction: 1) == "third")
        #expect(ApprovalPanel.adjacentApprovalID("first", in: ids, direction: -1) == "first")
        #expect(ApprovalPanel.adjacentApprovalID("third", in: ids, direction: 1) == "third")
        #expect(ApprovalPanel.adjacentApprovalID("hidden", in: ["second"], direction: 1) == "second")
        #expect(ApprovalPanel.adjacentApprovalID("first", in: [], direction: 1) == nil)
    }
}
