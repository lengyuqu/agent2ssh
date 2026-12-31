import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct ApprovalNotificationTests {
    private func request(id: String = "request", command: String = "echo fixture",
                         requestedAt: Date = .now, risk: String = "high", status: String = "pending") -> Approval {
        Approval(id: id, host: "fixture-host", command: command, riskLevel: risk,
                 requestedAt: APITime.string(requestedAt), ttlSecs: 60, status: status,
                 context: nil, rewrittenCommand: nil, revokedAt: nil)
    }

    private func plan(_ request: Approval, revision: UUID = UUID(),
                      instance: String = "fixture-daemon") -> ApprovalNotificationPlan {
        ApprovalNotificationPlan(request: request, revision: revision,
                                 daemonInstance: instance, workspaceInstance: UUID(),
                                 serviceName: nil, decision: .approve)
    }

    @Test func confirmationConsumesOnePlanEvenIfSubmissionFails() async throws {
        let review = ApprovalNotificationReview()
        let candidate = plan(request())
        var submits = [ApprovalNotificationPlan]()
        try await review.open { candidate }
        #expect(review.plan == candidate)
        do {
            try await review.confirm(candidate.id) {
                submits.append($0)
                throw DaemonError(message: "fixture dropped reply", kind: .resultUnknown)
            }
            Issue.record("Expected the fixture's lost reply")
        } catch let error as DaemonError {
            #expect(error.kind == .resultUnknown)
        }
        try await review.confirm(candidate.id) { submits.append($0) }
        #expect(submits == [candidate])
        #expect(review.plan == nil)
    }

    @Test func cancellationAndInstanceResetDiscardAConfirmation() async throws {
        let review = ApprovalNotificationReview()
        let candidate = plan(request())
        var submits = 0
        try await review.open { candidate }
        review.cancel()
        try await review.confirm(candidate.id) { _ in submits += 1 }
        try await review.open { candidate }
        review.reset()
        try await review.confirm(candidate.id) { _ in submits += 1 }
        #expect(submits == 0)
    }

    @Test func aSecondNotificationCannotReplaceAnOpenConfirmation() async throws {
        let review = ApprovalNotificationReview()
        let first = plan(request(id: "one"))
        let second = plan(request(id: "two"))
        try await review.open { first }
        try await review.open {
            Issue.record("An open confirmation already freezes another request")
            return second
        }
        #expect(review.plan?.request.id == "one")
    }

    @Test func requestIdentityAndExactReviewedContentAreFrozen() {
        let original = request()
        let revision = UUID()
        let instance = UUID().uuidString
        let confirmed = plan(original, revision: revision, instance: instance)
        #expect(confirmed.matches(original, revision: revision, daemonInstance: instance))
        #expect(!confirmed.matches(request(id: "other"), revision: revision, daemonInstance: instance))
        #expect(!confirmed.matches(request(command: "echo modified"), revision: revision, daemonInstance: instance))
        #expect(!confirmed.matches(original, revision: UUID(), daemonInstance: instance))
        #expect(!confirmed.matches(original, revision: revision, daemonInstance: UUID().uuidString))
    }

    @Test func bannerDismissalAndEligibilityRespectRequestIdentity() {
        let review = ApprovalNotificationReview()
        let now = Date.now
        let expired = request(id: "expired", requestedAt: now.addingTimeInterval(-90))
        let live = request(id: "live", requestedAt: now)
        let rows = [expired, live]
        #expect(review.visible(in: rows, now: now)?.id == "live")
        review.dismiss("live")
        #expect(review.visible(in: rows, now: now) == nil)
        review.reset()
        #expect(review.visible(in: rows, now: now)?.id == "live")
        #expect(ApprovalEligibility.of(id: expired.id, in: rows, now: now) == .expired)
        #expect(ApprovalEligibility.of(id: live.id, in: [live.withStatus("approved")], now: now) == .notPending("approved"))
        #expect(ApprovalEligibility.of(id: live.id, in: rows, busy: [live.id], now: now) == .busy)
        #expect(ApprovalEligibility.of(id: live.id, in: rows, uncertain: [live.id], now: now) == .uncertain)
    }

    @Test func automaticPromptRejectsOnlyTheDisplayedCommandAndAdvancesOnce() async throws {
        let review = ApprovalNotificationReview()
        let first = request(id: "first", command: "reboot", requestedAt: .now.addingTimeInterval(-2), risk: "blocked")
        let next = request(id: "second")
        let rows = [request(id: "low", risk: "low"), next, first, request(id: "expired", requestedAt: .distantPast)]
        #expect(review.nextPrompt(in: rows) == first)
        try await review.openPrompt(first) { plan(first) }
        let frozen = try #require(review.plan)
        #expect(frozen.automatic && review.nextPrompt(in: rows) == nil)
        var decisions: [ApprovalNotificationPlan] = []
        try await review.confirm(frozen.id, rejecting: true) { decisions.append($0) }
        try await review.confirm(frozen.id) { decisions.append($0) }
        #expect(decisions.count == 1 && decisions.first?.decision == .reject)
        #expect(decisions.first?.request == first)
        #expect(review.nextPrompt(in: rows) == next)
        review.reset()
        #expect(review.nextPrompt(in: rows) == first)
    }
}
