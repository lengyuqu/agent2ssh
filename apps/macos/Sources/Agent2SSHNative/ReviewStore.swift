import Foundation
import Observation

/// A one-shot audit lookup requested from somewhere else, such as an approved
/// approval card. It carries only what the daemon can actually filter on.
struct AuditPrefill: Identifiable, Equatable {
    let id = UUID()
    let host: String
    let source: String?
    // Only host and source are submitted as filters. The caller's original
    // object stays visible for comparison, never as a claimed audit match.
    var origin: AgentOperationReference? = nil
    var originScope: SharedTaskServiceScope? = nil

    @MainActor func isCurrent(in workspace: Workspace) -> Bool {
        guard let originScope else { return origin == nil }
        guard let origin else { return false }
        return workspace.isPresentedService && workspace.available && originScope.revision != nil
            && originScope == SharedTaskServiceScope(workspace)
            && origin.service == workspace.remoteServiceName
            && origin.host.utf8.elementsEqual(host.utf8) && origin.source == source
            && (origin.kind == .task || origin.kind == .approval) && !origin.id.isEmpty
    }
}

@MainActor @Observable
final class ReviewStore {
    enum Activity: Identifiable {
        case event(DaemonEvent)
        /// A hole in the stream. `skipped` is the daemon's own count when it
        /// said how many events it dropped; nil when the gap was inferred from
        /// a reconnect or a silence, where no count exists.
        case gap(UUID, Date, skipped: Int?)

        var id: String {
            switch self {
            case .event(let event): event.id
            case .gap(let id, _, _): id.uuidString
            }
        }
    }

    private(set) var approvals = [Approval]()
    private(set) var approvalTime: Date?
    private(set) var activity = [Activity]()
    var audit = [AuditEntry]()
    /// Raw wire objects keyed by record ID, so copy/export keep the daemon's
    /// original fields and values instead of a lossy re-encoding.
    var auditRaw = [String: AuditJSONValue]()
    var auditTime: Date?
    var auditError: String?
    var auditLoading = false
    private(set) var auditSampleQuery: AuditQuery?
    private(set) var auditReceivedCount = 0
    var auditReachedLimit: Bool { auditReceivedCount >= AuditQuery.limit }
    var auditQuery = AuditQuery()
    @ObservationIgnored private var auditRequest: UUID?

    func applyAuditQuery(_ query: AuditQuery) {
        if query != auditQuery {
            cancelAuditRequest()
            clearAuditSample()
        }
        auditQuery = query
    }

    func beginAuditRequest() -> UUID {
        let token = UUID()
        auditRequest = token
        auditLoading = true
        auditError = nil
        return token
    }

    func finishAuditRequest(_ token: UUID, query: AuditQuery,
                            result: Result<AuditService.Rows, any Error>) {
        guard auditRequest == token else { return }
        cancelAuditRequest()
        switch result {
        case .success(let payload):
            auditReceivedCount = payload.entries.count
            audit = payload.entries.prefix(AuditQuery.limit).filter { row in
                guard let date = row.auditDate, let since = query.since, let until = query.until else { return true }
                return date >= since && date <= until
            }
            auditRaw = payload.raw
            auditSampleQuery = query
            auditTime = .now
        case .failure(let error):
            auditError = error.localizedDescription
        }
    }

    func cancelAuditRequest() {
        auditRequest = nil
        auditLoading = false
    }

    private func clearAuditSample() {
        audit.removeAll()
        auditRaw.removeAll()
        auditTime = nil
        auditSampleQuery = nil
        auditReceivedCount = 0
        auditError = nil
    }

    @ObservationIgnored private var recentEvents = RecentEvents(capacity: 512)
    @ObservationIgnored private var decided = [String: String]()

    func record(_ event: DaemonEvent) -> Bool {
        // The daemon's "events were dropped" control frame is not an event: it
        // is the only place the count of lost events exists, so it becomes a
        // gap record rather than a feed row of its own kind.
        if event.isLaggedNotice {
            prepend(.gap(UUID(), .now, skipped: event.skipped))
            return true
        }
        guard recentEvents.insert(event.id) else { return false }
        // These are metadata for the terminal stream, frequently emitted
        // per chunk. The user-facing feed tracks lifecycle and decisions.
        if !["stream_connected", "session_input", "session_output", "exec_output"].contains(event.eventType) {
            prepend(.event(event))
        }
        return true
    }

    /// A gap with no count: the stream broke or went silent, so how much was
    /// missed is unknown. Kept distinct from the counted case on purpose.
    func markGap() { prepend(.gap(UUID(), .now, skipped: nil)) }

    private func prepend(_ item: Activity) {
        activity.insert(item, at: 0)
        if activity.count > 200 { activity.removeLast() }
    }

    func replaceApprovals(_ snapshot: [Approval]) {
        let sorted = snapshot.sorted { $0.requestedAt > $1.requestedAt }
        var known = Set<String>()
        approvals = sorted.filter { known.insert($0.id).inserted }
        // A decision that was already acknowledged cannot become pending
        // again if an older snapshot finishes after the POST.
        decided = decided.filter { id, _ in approvals.contains { $0.id == id && $0.status == "pending" } }
        approvalTime = .now
    }

    func markDecided(_ id: String, status: String) { decided[id] = status }

    func status(of approval: Approval) -> String {
        approval.status == "pending" ? decided[approval.id] ?? approval.status : approval.status
    }

    var pending: [Approval] {
        approvals.filter { status(of: $0) == "pending" }.reversed()
    }

    var resolved: [Approval] {
        approvals.filter { status(of: $0) != "pending" }
    }

    /// Today's intake, split into settled and still waiting.
    ///
    /// The list below the pending cards used to show only the most recent 25
    /// decided rows, which cannot answer "how much did today bring". This is the
    /// whole snapshot grouped by `requested_at` — the only time the contract
    /// carries — with its own scope stated, and it is computed from every row
    /// the daemon returned rather than from a truncated display list.
    func digest(now: Date = .now, calendar: Calendar = .current) -> ApprovalDayDigest {
        // `status(of:)` folds in a decision this client already acknowledged,
        // so a row the snapshot still calls pending but which was just decided
        // here counts as processed — the same view the cards show.
        let effective = approvals.map { row -> Approval in
            let status = status(of: row)
            guard status != row.status else { return row }
            return row.withStatus(status)
        }
        return ApprovalDayDigest.of(effective, now: now, calendar: calendar)
    }

    func reset() {
        approvals.removeAll()
        approvalTime = nil
        decided.removeAll()
        recentEvents = RecentEvents(capacity: 512)
        activity.removeAll()
        cancelAuditRequest()
        clearAuditSample()
    }
}
