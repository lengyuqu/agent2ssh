import Foundation

/// Facets are local to the applied daemon query. Each chart omits its own
/// facet, so its alternatives remain available while a filter is selected.
struct AuditLocalFilters: Equatable, Sendable {
    enum Facet: Hashable, Sendable { case risk, source, host }

    static let riskLevels = ["low", "medium", "high", "blocked"]
    var risk = ""
    var result = ""
    // An empty source is a selectable bucket for records from older daemons.
    var source: String?
    var host: String?

    var isEmpty: Bool { self == Self() }

    func matches(_ row: AuditEntry, excluding facet: Facet? = nil) -> Bool {
        if !result.isEmpty, result != row.result { return false }
        if facet != .risk, !risk.isEmpty, risk != row.riskLevel { return false }
        if facet != .source, let source, source != Self.sourceKey(row) { return false }
        if facet != .host, let host, host != row.host { return false }
        return true
    }

    mutating func replaceServerScope(from previous: AuditQuery, to requested: AuditQuery) {
        let changes = { (left: String, right: String) in
            let a = left.trimmingCharacters(in: .whitespacesAndNewlines)
            let b = right.trimmingCharacters(in: .whitespacesAndNewlines)
            return a.caseInsensitiveCompare(b) != .orderedSame
        }
        if changes(previous.host, requested.host) { host = nil }
        if changes(previous.agent, requested.agent) { source = nil }
    }

    static func sourceKey(_ row: AuditEntry) -> String { row.source ?? "" }

    static func sourceLabel(_ source: String) -> String {
        source.isEmpty ? L("来源未记录") : source
    }

    var summary: String {
        var parts: [String] = []
        if !risk.isEmpty { parts.append(L("风险 \(ReviewLabels.risk(risk))")) }
        if !result.isEmpty { parts.append(L("结果 \(ReviewLabels.outcome(result))")) }
        if let source { parts.append(L("图表来源 \(Self.sourceLabel(source))")) }
        if let host { parts.append(L("图表主机 \(host)")) }
        return parts.joined(separator: " · ")
    }
}

struct AuditDisplay: Equatable {
    static let sizes = [50, 100, 200, 500]
    private(set) var size = 50
    private(set) var limit = 50

    mutating func setSize(_ size: Int) {
        guard Self.sizes.contains(size) else { return }
        self.size = size
        reset()
    }

    mutating func reset() { limit = size }

    mutating func loadMore() { limit = min(limit + size, AuditQuery.limit) }
}

extension AuditEntry {
    var auditDate: Date? {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return (try? fractional.parse(ts)) ?? (try? Date.ISO8601FormatStyle().parse(ts))
    }
}

struct AuditSort: Equatable {
    var column: AuditColumn = .time
    var ascending = false

    mutating func toggle(_ column: AuditColumn) {
        if self.column == column {
            ascending.toggle()
        } else {
            self.column = column
            ascending = column != .time
        }
    }

    func sorted(_ rows: [AuditEntry]) -> [AuditEntry] {
        // Parse each timestamp at most once. Swift's stable sort keeps daemon
        // order for equal values, including rows written at the same instant.
        if column == .time {
            return rows.map { (row: $0, date: $0.auditDate) }.sorted { left, right in
                isBefore(compare(left.date, right.date))
            }.map(\.row)
        }
        return rows.sorted { isBefore(compare($0, $1)) }
    }

    private func isBefore(_ order: ComparisonResult) -> Bool {
        order == (ascending ? .orderedAscending : .orderedDescending)
    }

    private func compare(_ left: AuditEntry, _ right: AuditEntry) -> ComparisonResult {
        switch column {
        case .host: left.host.localizedStandardCompare(right.host)
        case .source: AuditLocalFilters.sourceKey(left).localizedStandardCompare(AuditLocalFilters.sourceKey(right))
        case .time: .orderedSame // parsed and sorted in a single pass above
        case .command: left.command.localizedStandardCompare(right.command)
        case .decision: (left.decision ?? "").compare(right.decision ?? "")
        case .result: left.result.compare(right.result)
        case .exitCode: compare(left.executionExitCode, right.executionExitCode)
        case .risk: compare(AuditLocalFilters.riskLevels.firstIndex(of: left.riskLevel),
                            AuditLocalFilters.riskLevels.firstIndex(of: right.riskLevel))
        case .duration: compare(left.durationMs, right.durationMs)
        case .changeID: (left.changeId ?? "").localizedStandardCompare(right.changeId ?? "")
        case .reason: (left.reason ?? "").localizedStandardCompare(right.reason ?? "")
        case .id: left.id.compare(right.id)
        }
    }

    private func compare<Value: Comparable>(_ left: Value?, _ right: Value?) -> ComparisonResult {
        switch (left, right) {
        case (.none, .none): return .orderedSame
        case (.none, .some): return .orderedAscending
        case (.some, .none): return .orderedDescending
        case let (.some(a), .some(b)):
            if a == b { return .orderedSame }
            return a < b ? .orderedAscending : .orderedDescending
        }
    }
}
