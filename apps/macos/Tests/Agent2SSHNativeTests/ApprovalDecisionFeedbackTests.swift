import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct ApprovalDecisionFeedbackTests {
    private let revision = UUID()
    private let instance = UUID()

    private func approval(_ id: String = "request-alpha", host: String = "alpha") -> Approval {
        Approval(id: id, host: host, command: "echo synthetic-approval", riskLevel: "low",
                 requestedAt: "2026-12-25T10:00:00Z", ttlSecs: 300, status: "pending",
                 context: .init(hostAddress: nil, source: "fixture", reason: nil,
                                changeId: nil, riskDetails: nil, rewritable: nil),
                 rewrittenCommand: nil, revokedAt: nil)
    }

    private func origin(_ id: String = "request-alpha", service: String? = "fixture-service",
                        host: String = "alpha") -> ApprovalDecisionFeedback.Origin {
        .init(service: service, revision: revision, request: approval(id, host: host))
    }

    private func context(page: String = "terminal", host: String = "alpha",
                         terminal: UUID? = nil, instance: UUID? = nil) -> ApprovalFeedbackContext {
        .init(page: page, activity: nil, selectedHost: host, terminal: terminal,
              workspaceInstance: instance ?? self.instance)
    }

    @Test(arguments: [ApprovalNotificationDecision.approve, .reject])
    func acceptedDecisionNamesItsOriginAndExpires(_ decision: ApprovalNotificationDecision) async throws {
        let feedback = ApprovalDecisionFeedback(successLifetime: .milliseconds(50))
        let context = context(host: "beta")
        feedback.updateContext(context)
        let submission = feedback.begin(origin: origin(), decision: decision)
        feedback.finish(submission, outcome: .accepted)

        let visible = try #require(feedback.visible(in: context))
        #expect(visible.submission.decision == decision)
        #expect(visible.origin.service == "fixture-service")
        #expect(visible.origin.host == "alpha")
        #expect(visible.origin.requestID == "request-alpha")
        #expect(visible.origin.source == "fixture")
        #expect(visible.origin.title.contains("alpha") && visible.origin.title.contains("fixture-service"))
        #expect(feedback.issues.isEmpty)
        try await waitForTestState { feedback.visible(in: context) == nil }
    }

    @Test func aContextChangeHidesCurrentAndLateSuccessEvenAfterReturning() {
        let feedback = ApprovalDecisionFeedback()
        let original = context()
        for changed in [context(host: "beta"), context(page: "audit"),
                        context(terminal: UUID()), context(instance: UUID())] {
            feedback.updateContext(original)
            let accepted = feedback.begin(origin: origin(), decision: .reject)
            feedback.finish(accepted, outcome: .accepted)
            #expect(feedback.visible(in: original)?.id == accepted.id)
            #expect(feedback.visible(in: changed) == nil)
            feedback.updateContext(changed)
            feedback.updateContext(original)
            #expect(feedback.visible(in: original) == nil)

            let delayed = feedback.begin(origin: origin(), decision: .approve)
            feedback.updateContext(changed)
            feedback.updateContext(original)
            feedback.finish(delayed, outcome: .accepted)
            #expect(feedback.visible(in: original) == nil)
        }
    }

    @Test func aDelayedConfirmationCannotDisplaceTheCurrentReceipts() {
        let feedback = ApprovalDecisionFeedback()
        feedback.updateContext(context())
        let oldPresentation = feedback.presentation
        let changed = context(page: "audit")
        feedback.updateContext(changed)
        let recent = feedback.begin(origin: origin("recent"), decision: .approve)
        feedback.finish(recent, outcome: .accepted)
        let late = feedback.begin(origin: origin("late"), decision: .reject, presentation: oldPresentation)
        feedback.finish(late, outcome: .failed("fixture refused the decision"))

        #expect(feedback.visible(in: changed)?.id == recent.id)
        #expect(feedback.issues.map(\.id) == [late.id])
    }

    @Test func anOldTimerOrReplyCannotClearOrReplaceNewFeedback() {
        let feedback = ApprovalDecisionFeedback()
        let context = context()
        feedback.updateContext(context)
        let first = feedback.begin(origin: origin("first"), decision: .approve)
        feedback.finish(first, outcome: .accepted)
        let delayed = feedback.begin(origin: origin("delayed"), decision: .reject)
        let recent = feedback.begin(origin: origin("recent"), decision: .approve)
        feedback.finish(recent, outcome: .accepted)
        feedback.expireSuccess(first.id)
        feedback.finish(delayed, outcome: .accepted)

        #expect(feedback.visible(in: context)?.id == recent.id)
        feedback.expireSuccess(recent.id)
        #expect(feedback.visible(in: context) == nil)
    }

    @Test func failedAndUnknownDecisionsSurviveContextChangesAndDoNotExpire() throws {
        let feedback = ApprovalDecisionFeedback()
        let oldContext = context()
        feedback.updateContext(oldContext)
        let refused = feedback.begin(origin: origin("refused"), decision: .reject)
        feedback.finish(refused, outcome: .failed("fixture HTTP 400"))
        feedback.expireSuccess(refused.id)
        #expect(feedback.visible(in: oldContext)?.detail == "fixture HTTP 400")

        let unknown = feedback.begin(origin: origin(), decision: .approve)
        let newContext = context(host: "beta")
        feedback.updateContext(newContext)
        feedback.finish(unknown, outcome: .unknown("fixture lost the reply"))
        feedback.expireSuccess(unknown.id)
        let issue = try #require(feedback.issues.first)
        feedback.dismissFailure(issue)
        #expect(feedback.visible(in: newContext) == nil)
        #expect(feedback.issues.map(\.id) == [unknown.id, refused.id])
        #expect(feedback.issues.map(\.detail) == ["fixture lost the reply", "fixture HTTP 400"])

        feedback.reconcile(service: "other", revision: revision, rechecked: [approval().id], rows: [approval()])
        feedback.reconcile(service: "fixture-service", revision: UUID(), rechecked: [approval().id], rows: [approval()])
        feedback.reconcile(service: "fixture-service", revision: revision, rechecked: [approval().id],
                           rows: [approval(host: "beta")])
        feedback.reconcile(service: "fixture-service", revision: revision, rechecked: [], rows: [approval()])
        feedback.reconcile(service: "fixture-service", revision: revision, rechecked: [approval().id], rows: [])
        #expect(feedback.issues.map(\.id) == [unknown.id, refused.id])

        feedback.reconcile(service: "fixture-service", revision: revision,
                           rechecked: [approval().id], rows: [approval()])
        #expect(feedback.issues.map(\.id) == [refused.id])
        let refusal = try #require(feedback.issues.first)
        feedback.dismissFailure(refusal)
        #expect(feedback.issues.isEmpty)
    }

    @Test func changingServiceWhileSubmittingPreservesTheUnknownOutcome() throws {
        let feedback = ApprovalDecisionFeedback()
        feedback.updateContext(context())
        let pending = feedback.begin(origin: origin(), decision: .reject)
        feedback.invalidate(message: "fixture connection changed")
        feedback.finish(pending, outcome: .accepted)
        feedback.updateContext(context(instance: UUID()))

        let issue = try #require(feedback.issues.first)
        #expect(issue.origin == pending.origin && issue.outcome == .unknown("fixture connection changed"))
        feedback.reconcile(service: pending.origin.service, revision: revision, rechecked: [],
                           rows: [approval().withStatus("rejected")])
        #expect(feedback.issues.isEmpty)
    }

    @Test func reopeningTheOriginalServiceKeepsItsUnconfirmedRequest() throws {
        let store = ApprovalDecisionFeedback.IssueStore()
        let original = ApprovalDecisionFeedback(issueStore: store)
        original.updateContext(context())
        let submission = original.begin(origin: origin(), decision: .reject)
        original.invalidate(message: "fixture switched services")

        let other = ApprovalDecisionFeedback()
        #expect(other.issues.isEmpty)
        let reopened = ApprovalDecisionFeedback(issueStore: store)
        let reopenedContext = context(instance: UUID())
        reopened.updateContext(reopenedContext)
        #expect(reopened.visible(in: reopenedContext) == nil)
        #expect(reopened.issues.first?.id == submission.id)
        #expect(reopened.unconfirmedRequests(service: "fixture-service", revision: revision) == ["request-alpha"])
        #expect(reopened.unconfirmedRequests(service: "other-service", revision: revision).isEmpty)
        #expect(reopened.unconfirmedRequests(service: "fixture-service", revision: UUID()).isEmpty)
    }

    @Test func openingFeedbackLocatesTheExactSettledApproval() throws {
        let workspace = Workspace()
        let request = approval()
        workspace.seedForTest(approvals: [request], recoveryIdentity: ("/fixture", "fixture-instance"))
        let revision = try #require(workspace.daemonHealth?.revision)
        let feedback = workspace.approvalFeedback
        let visible = workspace.approvalFeedbackContext(page: "terminal")
        feedback.updateContext(visible)
        let submission = feedback.begin(origin: .init(service: nil, revision: revision, request: request),
                                        decision: .reject)
        feedback.finish(submission, outcome: .accepted)
        let entry = try #require(feedback.visible(in: visible))

        workspace.review.markDecided(request.id, status: "rejected")
        #expect(workspace.review.resolved.map(\.id) == [request.id])
        feedback.expireSuccess(entry.id)
        workspace.locateApprovalFeedback(entry)
        #expect(workspace.locateRequest?.approvalID == request.id)
        #expect(workspace.locateRequest?.revision == revision)

        workspace.locateRequest = nil
        workspace.review.replaceApprovals([approval(host: "beta")])
        workspace.locateApprovalFeedback(entry)
        #expect(workspace.locateRequest == nil)
    }
}
