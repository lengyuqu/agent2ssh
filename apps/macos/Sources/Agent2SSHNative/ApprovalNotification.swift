import Foundation
import Observation

enum ApprovalNotificationDecision: Equatable, Sendable {
    case approve, reject

    var reviewTitle: String {
        switch self {
        case .approve: L("核对并批准")
        case .reject: L("核对并拒绝")
        }
    }

    var approve: Bool { self == .approve }
}

struct ApprovalNotificationPlan: Identifiable, Equatable {
    let id = UUID()
    let request: Approval
    let revision: UUID
    let daemonInstance: String
    let workspaceInstance: UUID
    let serviceName: String?
    let decision: ApprovalNotificationDecision
    var registeredNotification: SystemNotifier.Route? = nil

    /// Match the exact request the user reviewed, including its command and context.
    func matches(_ fresh: Approval, revision: UUID, daemonInstance: String) -> Bool {
        self.revision == revision && self.daemonInstance == daemonInstance && request == fresh
    }
}

@MainActor @Observable
final class ApprovalNotificationReview {
    private(set) var plan: ApprovalNotificationPlan?
    private(set) var loading = false
    private(set) var submitting = false
    private var dismissed = Set<String>()
    private var readToken = UUID()

    func visible(in pending: [Approval], now: Date = .now, inspectorVisible: Bool = false) -> Approval? {
        guard !inspectorVisible else { return nil }
        return pending.first {
            !dismissed.contains($0.id) && $0.expiresAt.map { $0 > now } == true
        }
    }

    func dismiss(_ id: String) { dismissed.insert(id) }

    func open(_ load: @MainActor () async throws -> ApprovalNotificationPlan) async throws {
        guard plan == nil, !loading, !submitting else { return }
        loading = true
        let token = readToken
        defer { if readToken == token { loading = false } }
        do {
            let candidate = try await load()
            guard readToken == token, !Task.isCancelled else { return }
            plan = candidate
        } catch {
            guard readToken == token, !Task.isCancelled else { return }
            throw error
        }
    }

    func cancel() {
        readToken = UUID()
        loading = false
        plan = nil
    }

    func reset() {
        cancel()
        dismissed.removeAll()
    }

    func confirm(_ id: UUID, submit: @MainActor (ApprovalNotificationPlan) async throws -> Void) async throws {
        guard !submitting, let plan, plan.id == id else { return }
        submitting = true
        self.plan = nil
        defer { submitting = false }
        try await submit(plan)
    }
}
