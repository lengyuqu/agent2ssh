import Foundation
import Observation

/// Where the user was when they submitted a decision. The decision's actual
/// target lives in Origin and can differ from the terminal they were viewing.
struct ApprovalFeedbackContext: Equatable {
    let page: String
    let activity: TunnelSection?
    let selectedHost: String?
    let terminal: UUID?
    let workspaceInstance: UUID
}

@MainActor @Observable
final class ApprovalDecisionFeedback {
    struct Origin: Equatable {
        let revision: UUID
        let requestedAt: String
        let reference: AgentOperationReference

        var service: String? { reference.service }
        var requestID: String { reference.id }
        var host: String { reference.host }
        var source: String? { reference.source }

        init(service: String?, revision: UUID, request: Approval) {
            self.revision = revision
            requestedAt = request.requestedAt
            reference = .approval(request, service: service)
        }

        func matches(_ request: Approval) -> Bool {
            request.id == requestID && request.host == host && request.requestedAt == requestedAt
        }

        var title: String {
            L("来源服务：\(service ?? L("本机")) · 目标：\(host)")
        }
    }

    struct Submission: Identifiable, Equatable {
        let id = UUID()
        let origin: Origin
        let decision: ApprovalNotificationDecision
    }

    enum Outcome: Equatable {
        case accepted
        case failed(String)
        case unknown(String)
    }

    struct Entry: Identifiable, Equatable {
        let submission: Submission
        let outcome: Outcome

        var id: UUID { submission.id }
        var origin: Origin { submission.origin }

        var heading: String {
            switch (submission.decision, outcome) {
            case (.approve, .accepted): L("已提交批准决定")
            case (.reject, .accepted): L("已提交拒绝决定")
            case (.approve, .failed): L("批准决定提交失败")
            case (.reject, .failed): L("拒绝决定提交失败")
            case (.approve, .unknown): L("批准决定提交状态未知")
            case (.reject, .unknown): L("拒绝决定提交状态未知")
            }
        }

        var statusNote: String? {
            switch (submission.decision, outcome) {
            case (.approve, .accepted): L("实际执行结果以原操作回执为准。")
            case (_, .unknown): L("服务是否收到决定尚未确认，请在原服务核对。")
            default: nil
            }
        }

        var detail: String? {
            switch outcome {
            case .accepted: nil
            case .failed(let detail), .unknown(let detail): detail
            }
        }
    }

    /// A registered service can be deselected and opened in a new workspace.
    /// Keep unresolved feedback with that service's profile for this app run.
    @MainActor @Observable
    final class IssueStore {
        fileprivate var entries: [Entry] = []
    }

    private let issueStore: IssueStore
    var issues: [Entry] { issueStore.entries }
    private var context: ApprovalFeedbackContext?
    private var visibleEntry: Entry?
    @ObservationIgnored private(set) var presentation = UUID()
    @ObservationIgnored private var latestSubmission: UUID?
    @ObservationIgnored private var pending: [UUID: Submission] = [:]
    @ObservationIgnored private var expires: Task<Void, Never>?
    private let successLifetime: Duration

    init(successLifetime: Duration = .seconds(5), issueStore: IssueStore = IssueStore()) {
        self.successLifetime = successLifetime
        self.issueStore = issueStore
    }

    func unconfirmedRequests(service: String?, revision: UUID?) -> Set<String> {
        Set(issues.compactMap { entry in
            guard case .unknown = entry.outcome, entry.origin.service == service,
                  entry.origin.revision == revision else { return nil }
            return entry.origin.requestID
        })
    }

    func updateContext(_ context: ApprovalFeedbackContext?) {
        guard self.context != context else { return }
        self.context = context
        presentation = UUID()
        latestSubmission = nil
        visibleEntry = nil
        expires?.cancel()
    }

    func leaveContext(_ context: ApprovalFeedbackContext) {
        if self.context == context { updateContext(nil) }
    }

    func visible(in context: ApprovalFeedbackContext) -> Entry? {
        self.context == context ? visibleEntry : nil
    }

    func begin(origin: Origin, decision: ApprovalNotificationDecision, presentation: UUID? = nil) -> Submission {
        let submission = Submission(origin: origin, decision: decision)
        pending[submission.id] = submission
        guard presentation == nil || presentation == self.presentation else { return submission }
        latestSubmission = submission.id
        visibleEntry = nil
        expires?.cancel()
        return submission
    }

    func isSubmitting(_ id: UUID) -> Bool { pending[id] != nil }

    func finish(_ submission: Submission, outcome: Outcome) {
        guard pending.removeValue(forKey: submission.id) != nil else { return }
        issueStore.entries.removeAll { $0.origin == submission.origin }
        let entry = Entry(submission: submission, outcome: outcome)
        if outcome != .accepted { issueStore.entries.insert(entry, at: 0) }
        guard latestSubmission == submission.id, context != nil else { return }
        visibleEntry = entry
        guard outcome == .accepted else { return }
        expires = Task { [weak self, successLifetime] in
            do {
                try await Task.sleep(for: successLifetime)
                self?.expireSuccess(submission.id)
            } catch {
                return
            }
        }
    }

    func expireSuccess(_ id: UUID) {
        guard visibleEntry?.id == id, visibleEntry?.outcome == .accepted else { return }
        visibleEntry = nil
    }

    func invalidate(message: String) {
        updateContext(nil)
        for submission in Array(pending.values) {
            finish(submission, outcome: .unknown(message))
        }
    }

    func dismissFailure(_ entry: Entry) {
        guard case .failed = entry.outcome else { return }
        removeIssue(entry)
    }

    func reconcile(service: String?, revision: UUID, rechecked: Set<String>, rows: [Approval]) {
        let resolved = issues.filter { issue in
            guard case .unknown = issue.outcome,
                  issue.origin.service == service, issue.origin.revision == revision else { return false }
            // Fresh history can settle an unknown write. While the row is
            // pending, require a deliberate recheck before enabling a retry.
            return rows.contains { issue.origin.matches($0) &&
                ($0.status != "pending" || rechecked.contains($0.id)) }
        }
        for entry in resolved { removeIssue(entry) }
    }

    private func removeIssue(_ entry: Entry) {
        issueStore.entries.removeAll { $0.id == entry.id }
        if visibleEntry?.id == entry.id { visibleEntry = nil }
    }
}
