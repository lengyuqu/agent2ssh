import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07602ApprovalPresentationTests {
    private func request(requestedAt: String = "2026-12-25T10:00:00Z",
                         changeID: String = "change-first") -> Approval {
        Approval(id: "approval-fixture", host: "shared-host", command: "echo original-fixture-command",
                 riskLevel: "high", requestedAt: requestedAt, ttlSecs: 10, status: "pending",
                 context: .init(hostAddress: nil, source: "ssh_exec", reason: "fixture-only",
                                changeId: changeID, riskDetails: nil, rewritable: nil),
                 rewrittenCommand: nil, revokedAt: nil)
    }

    @Test func theInspectorSuppressesOnlyTheBannerAndDoesNotDismissThePendingRequest() throws {
        let item = request()
        let now = try #require(item.expiresAt).addingTimeInterval(-2)
        let review = ApprovalNotificationReview()
        #expect(review.visible(in: [item], now: now)?.id == item.id)
        #expect(review.visible(in: [item], now: now, inspectorVisible: true) == nil)
        #expect(review.visible(in: [item], now: now)?.id == item.id)
        #expect(review.plan == nil && !review.submitting)
        #expect(review.visible(in: [item], now: now.addingTimeInterval(3)) == nil)
    }

    @Test func timeShowsTheLastSecondElapsedAndUnavailable() throws {
        let row = request()
        let expiry = try #require(row.expiresAt)
        #expect(ApprovalReviewTime(request: row, now: expiry.addingTimeInterval(-0.1)) == .remaining(1))
        #expect(ApprovalReviewTime(request: row, now: expiry) == .elapsed)
        #expect(ApprovalReviewTime(request: row, now: expiry.addingTimeInterval(1)) == .elapsed)
        let malformed = request(requestedAt: "fixture-invalid-date")
        #expect(ApprovalReviewTime(request: malformed, now: expiry) == .unavailable)
    }

    @Test func lateUnknownReceiptKeepsItsOriginalIdentity() throws {
        let feedback = ApprovalDecisionFeedback()
        let earlierContext = ApprovalFeedbackContext(page: "terminal", activity: nil, selectedHost: "other-host",
                                                     terminal: nil, workspaceInstance: UUID())
        let laterContext = ApprovalFeedbackContext(page: "terminal", activity: nil, selectedHost: "shared-host",
                                                   terminal: nil, workspaceInstance: UUID())
        let first = request()
        let second = request(requestedAt: "2026-12-25T11:00:00Z", changeID: "change-second")
        let firstRevision = UUID()
        feedback.updateContext(earlierContext)
        let earlier = feedback.begin(origin: .init(service: "service-first", revision: firstRevision, request: first),
                                     decision: .reject)
        feedback.updateContext(laterContext)
        let later = feedback.begin(origin: .init(service: "service-second", revision: UUID(), request: second),
                                   decision: .approve)

        feedback.finish(later, outcome: .accepted)
        feedback.finish(earlier, outcome: .unknown("fixture-network-response-lost"))
        feedback.finish(earlier, outcome: .accepted)

        let current = try #require(feedback.visible(in: laterContext))
        #expect(current.id == later.id)
        #expect(current.heading == L("已提交批准决定"))
        #expect(current.statusNote == L("实际执行结果以原操作回执为准。"))
        #expect(feedback.visible(in: earlierContext) == nil)

        let issue = try #require(feedback.issues.first)
        #expect(issue.id == earlier.id)
        #expect(issue.heading == L("拒绝决定提交状态未知"))
        #expect(issue.statusNote == L("服务是否收到决定尚未确认，请在原服务核对。"))
        #expect(issue.origin.revision == firstRevision)
        #expect(issue.origin.matches(first))
        #expect(!issue.origin.matches(second))
        let reference = AgentOperationReference.approval(first, service: "service-first")
        #expect(issue.origin.reference == reference)
        let data = Data(reference.copyText.utf8)
        let copied = try JSONDecoder().decode([String: String].self, from: data)
        #expect(copied == ["type": "approval", "id": "approval-fixture", "host": "shared-host",
                           "service_kind": "registered", "service": "service-first", "source": "ssh_exec",
                           "change_id": "change-first"])
    }
}
