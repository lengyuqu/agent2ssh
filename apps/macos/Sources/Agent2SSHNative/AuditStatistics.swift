import Foundation

/// Counts the shared audit sample. The trend uses the current local filters;
/// each facet uses the same rows with just that facet's selection omitted.
struct AuditStatistics: Equatable, Sendable {
    enum Range: String, CaseIterable, Identifiable, Sendable {
        case day, week, month

        var id: String { rawValue }
        var title: String {
            switch self {
            case .day: L("24 小时")
            case .week: L("7 天")
            case .month: L("30 天")
            }
        }
        var seconds: TimeInterval {
            switch self {
            case .day: 24 * 3600
            case .week: 7 * 24 * 3600
            case .month: 30 * 24 * 3600
            }
        }
    }

    struct Bucket: Identifiable, Equatable, Sendable {
        let start: Date
        let count: Int
        var id: Date { start }
    }

    struct Slice: Identifiable, Equatable, Sendable {
        let label: String
        let count: Int
        var id: String { label }
    }

    struct HeatCell: Identifiable, Equatable, Sendable {
        let host: String
        let hour: Int
        let count: Int
        var id: String { "\(host)#\(hour)" }
    }

    let loaded: Int
    let matched: Int
    let limit: Int
    let range: Range
    let since: Date
    let until: Date
    let buckets: [Bucket]
    let risks: [Slice]
    let sources: [Slice]
    let hosts: [String]
    let heat: [HeatCell]
    let undated: Int

    var isTruncated: Bool { loaded >= limit }
    var isEmpty: Bool { loaded == 0 }

    var sampleNote: String {
        let span = [since, until].map { $0.formatted(date: .numeric, time: .shortened) }
        let window = "\(span[0]) – \(span[1])"
        var note = L("统计基于已载入的 \(loaded) 条记录（上限 \(limit)），范围 \(window)，按本机时区分桶。")
        if isTruncated {
            note += L("已达样本上限。统计只覆盖本次载入的记录，可能有更早的匹配项。")
        }
        if undated > 0 {
            note += L("另有 \(undated) 条时间无法解析，未计入趋势。")
        }
        return note
    }

    static func compute(rows: [AuditEntry], range: Range, limit: Int,
                        now: Date = .now, since: Date? = nil, filters: AuditLocalFilters = .init(),
                        calendar: Calendar = .current, loadedCount: Int? = nil) -> AuditStatistics {
        let start = since ?? now.addingTimeInterval(-range.seconds)
        let component: Calendar.Component = now.timeIntervalSince(start) <= Range.day.seconds ? .hour : .day
        var matched = 0
        var undated = 0
        var bucketCounts: [Date: Int] = [:]
        var riskCounts: [String: Int] = [:]
        var sourceCounts: [String: Int] = [:]
        var heatCounts: [String: [Int]] = [:]
        for row in rows {
            let date = row.auditDate
            if let date, date < start || date > now { continue }
            if filters.matches(row, excluding: .risk), !row.riskLevel.isEmpty {
                riskCounts[row.riskLevel, default: 0] += 1
            }
            if filters.matches(row, excluding: .source) {
                sourceCounts[AuditLocalFilters.sourceKey(row), default: 0] += 1
            }
            if filters.matches(row, excluding: .host), let date {
                let hour = calendar.component(.hour, from: date)
                heatCounts[row.host, default: Array(repeating: 0, count: 24)][hour] += 1
            }
            if filters.matches(row) {
                matched += 1
                if let date, let interval = calendar.dateInterval(of: component, for: date) {
                    bucketCounts[interval.start, default: 0] += 1
                } else {
                    undated += 1
                }
            }
        }
        let buckets = bucketCounts.isEmpty ? [] : timeline(from: start, through: now, component: component,
                                                          counts: bucketCounts, calendar: calendar)
        let heat = heatCounts.flatMap { host, hours in
            hours.enumerated().compactMap { hour, count in
                count > 0 ? HeatCell(host: host, hour: hour, count: count) : nil
            }
        }
        let hosts = heatCounts.mapValues { $0.reduce(0, +) }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map(\.key)
        return AuditStatistics(loaded: loadedCount ?? rows.count, matched: matched, limit: limit, range: range,
                               since: start, until: now, buckets: buckets, risks: slices(riskCounts),
                               sources: slices(sourceCounts), hosts: hosts, heat: heat, undated: undated)
    }

    private static func slices(_ counts: [String: Int]) -> [Slice] {
        counts.map { Slice(label: $0.key, count: $0.value) }
            .sorted { $0.count == $1.count ? $0.label < $1.label : $0.count > $1.count }
    }

    private static func timeline(from lower: Date, through upper: Date, component: Calendar.Component,
                                 counts: [Date: Int], calendar: Calendar) -> [Bucket] {
        var buckets: [Bucket] = []
        var cursor = lower
        while cursor <= upper, let interval = calendar.dateInterval(of: component, for: cursor), interval.end > cursor {
            buckets.append(Bucket(start: interval.start, count: counts[interval.start, default: 0]))
            cursor = interval.end
        }
        return buckets
    }
}
