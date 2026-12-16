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

struct Approval: Decodable, Identifiable {
    struct Context: Decodable {
        struct RiskDetails: Decodable {
            let matchedPolicy: String?
            let riskUnclassified: Bool?
        }
        let hostAddress: String?
        let source: String?
        let reason: String?
        let changeId: String?
        let riskDetails: RiskDetails?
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

    var expiresAt: Date? { APITime.date(requestedAt)?.addingTimeInterval(Double(ttlSecs)) }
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

struct AuditQuery: Equatable {
    static let limit = 50

    var host = ""
    var agent = ""
    var search = ""
    var decision = ""
    var since: Date?
    var until: Date?

    var valid: Bool {
        guard let since, let until else { return true }
        return since <= until
    }

    var parameters: [URLQueryItem] {
        var items = [URLQueryItem(name: "limit", value: String(Self.limit))]
        for (name, value) in [("host", host), ("agent", agent), ("search", search), ("decision", decision)] {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { items.append(URLQueryItem(name: name, value: trimmed)) }
        }
        if let since { items.append(URLQueryItem(name: "since", value: APITime.string(since))) }
        if let until { items.append(URLQueryItem(name: "until", value: APITime.string(until))) }
        return items
    }
}

struct AuditEntry: Decodable, Identifiable {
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

    // Older daemons use a prefixed command and exit_code=0 for a PTY write.
    var terminalInput: Bool {
        action == "terminal_send" || (durationMs == 0 && command.hasPrefix("terminal command "))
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
    var executionExitCode: Int? { terminalInput || prevented ? nil : exitCode }
}
