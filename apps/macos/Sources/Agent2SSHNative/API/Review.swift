import Foundation

struct EmptyResponse: Decodable {}
struct Acknowledgment: Decodable { let ok: Bool }

enum APITime {
    static func date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = .withInternetDateTime
        return formatter.date(from: string)
    }

    static func string(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }
}

struct Approval: Decodable, Identifiable, Equatable {
    struct Context: Decodable, Equatable {
        struct RiskDetails: Decodable, Equatable {
            let matchedPolicy: String?
            let riskUnclassified: Bool?
        }
        let hostAddress: String?
        let source: String?
        let reason: String?
        let changeId: String?
        let riskDetails: RiskDetails?
        let rewritable: Bool?
    }
    let id: String
    let host: String
    let command: String
    let riskLevel: String
    let requestedAt: String
    let ttlSecs: Int
    let status: String
    let context: Context?
    let rewrittenCommand: String?
    /// Set when an already-approved request was withdrawn. It is the only
    /// decision timestamp the contract carries, and only for that one status.
    let revokedAt: String?

    var expiresAt: Date? { APITime.date(requestedAt)?.addingTimeInterval(Double(ttlSecs)) }

    /// When the request was raised, as a date. Nil when the daemon sent a
    /// timestamp this client cannot parse — a row with no usable time is never
    /// placed in a day bucket by guesswork.
    var requestedDate: Date? { APITime.date(requestedAt) }

    /// The command that actually ran, when an approval rewrote it. Kept
    /// separate from `command` so a decision list never shows the rewritten
    /// text as if it were what was requested.
    var effectiveCommand: String { rewrittenCommand ?? command }

    /// The same row with a status this client knows better than the snapshot
    /// does. Used only to render a decision that was just acknowledged: the
    /// daemon's next snapshot still wins, and nothing here is ever sent.
    func withStatus(_ status: String) -> Approval {
        Approval(id: id, host: host, command: command, riskLevel: riskLevel,
                 requestedAt: requestedAt, ttlSecs: ttlSecs, status: status,
                 context: context, rewrittenCommand: rewrittenCommand,
                 revokedAt: revokedAt)
    }
}

struct ApprovalRewritePlan: Identifiable, Equatable {
    let id = UUID()
    let request: Approval
    let workspaceInstance: UUID
    let revision: UUID
    let daemonInstance: String
    let serviceName: String?

    func replacement(_ draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = request.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard request.context?.rewritable == true, !trimmed.isEmpty, trimmed != original else { return nil }
        return trimmed
    }

    func matches(_ current: Approval, workspaceInstance: UUID, revision: UUID, daemonInstance: String) -> Bool {
        request == current && self.workspaceInstance == workspaceInstance &&
            self.revision == revision && self.daemonInstance == daemonInstance
    }
}

struct ApprovalRewriteBody: Encodable, Sendable {
    let command: String
}

struct Gate: Decodable {
    struct Update: Encodable {
        let source = "native"
        let reason: String?
    }
    let mode: String
    let reason: String?
    let updatedAt: String?
    let updatedBy: String?

    var paused: Bool { mode == "paused" }
}

/// `GET` / `PUT /approval/mode`.
///
/// The daemon's `PUT` answers with the value it actually persisted (it re-loads
/// from disk rather than echoing the request), so the response is a read-back.
struct ApprovalModeResponse: Decodable, Sendable {
    let mode: String
}

struct ApprovalModeUpdate: Encodable, Sendable {
    let mode: String
}

struct AuditQuery: Equatable, Sendable {
    static let limit = 5_000

    var host = ""
    var agent = ""
    var search = ""
    var decision = ""
    var since: Date?
    var until: Date?
    var range = AuditStatistics.Range.day

    var hasCustomDates: Bool { since != nil || until != nil }

    var valid: Bool { resolved() != nil }

    /// Freeze both inclusive bounds once, even for a rolling preset. Explicit
    /// dates can anchor a historical window. An open start is bounded to 30 days.
    func resolved(now: Date = .now) -> AuditQuery? {
        let upper = until ?? now
        let lower = since ?? upper.addingTimeInterval(-(hasCustomDates ? AuditStatistics.Range.month : range).seconds)
        guard lower <= upper, upper.timeIntervalSince(lower) <= AuditStatistics.Range.month.seconds else { return nil }
        var query = self
        query.since = Self.millisecond(lower)
        query.until = Self.millisecond(upper)
        return query
    }

    private static func millisecond(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded(.down) / 1_000)
    }

    var parameters: [URLQueryItem] {
        var items = [URLQueryItem(name: "limit", value: String(Self.limit))]
        for (name, value) in [("host", host), ("agent", agent), ("search", search), ("decision", decision)] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { items.append(URLQueryItem(name: name, value: trimmed)) }
        }
        let formatter = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let since { items.append(URLQueryItem(name: "since", value: formatter.format(since))) }
        if let until { items.append(URLQueryItem(name: "until", value: formatter.format(until))) }
        return items
    }
}

struct AuditEntry: Decodable, Identifiable, Sendable {
    let id: String
    let ts: String
    let host: String
    let command: String
    let exitCode: Int?
    let durationMs: Double
    let riskLevel: String
    let reason: String?
    let changeId: String?
    let source: String?
    let action: String?
    let outcome: String?
    let decision: String?
    let decidedBy: String?
    let originalCommand: String?
    let riskUnclassified: Bool?

    var terminalOpen: Bool { action == "terminal_open" }

    // Older daemons use a prefixed command and exit_code=0 for a PTY write.
    var terminalInput: Bool {
        action == "terminal_send" || (!terminalOpen && durationMs == 0 && command.hasPrefix("terminal command "))
    }
    var prevented: Bool {
        switch decision {
        case "rejected", "timed_out", "blocked": true
        default: false
        }
    }
    var result: String {
        if prevented { return "not_executed" }
        if terminalInput, outcome == "submitted" || (exitCode == 0 && outcome != "blocked") {
            return "terminal_input"
        }
        if let outcome { return outcome }
        if let exitCode { return exitCode == 0 ? "success" : "error" }
        return "unknown"
    }
    var executionExitCode: Int? { terminalOpen || terminalInput || prevented ? nil : exitCode }
}
