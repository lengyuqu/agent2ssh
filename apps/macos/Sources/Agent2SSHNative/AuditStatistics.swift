import Foundation

/// Aggregates the audit rows the client actually loaded.
///
/// The daemon's query limit is 50 and this client does not raise it. So every
/// number here describes **the loaded sample**, never "all history" — the type
/// carries the range and the truncation fact so the UI cannot present a 50-row
/// slice as a 30-day total.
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

    /// How many rows the daemon returned, and whether that hit the cap.
    let loaded: Int
    let limit: Int
    /// The window the rows were asked for.
    let range: Range
    let since: Date?
    let until: Date?
    let buckets: [Bucket]
    let risks: [Slice]
    let sources: [Slice]
    let hosts: [String]
    let heat: [HeatCell]
    /// Rows whose timestamp could not be parsed. Counted, never guessed at.
    let undated: Int

    var isTruncated: Bool { loaded >= limit }
    var isEmpty: Bool { loaded == 0 }

    /// The sentence the UI must show next to the charts.
    var sampleNote: String {
        let span = [since, until].compactMap { $0 }.map {
            $0.formatted(date: .numeric, time: .shortened)
        }
        let window = span.count == 2 ? "\(span[0]) – \(span[1])" : range.title
        var note = L("统计基于已载入的 \(loaded) 条记录（上限 \(limit)），范围 \(window)，按本机时区分桶。")
        if isTruncated {
            note += L("已达到查询上限，更早的记录没有载入，因此这不是完整\(range.title)的统计。")
        }
        if undated > 0 {
            note += L("另有 \(undated) 条时间无法解析，未计入趋势。")
        }
        return note
    }

    /// Build from the rows the client holds. Pure, so the arithmetic is pinned
    /// without a daemon.
    static func compute(rows: [AuditEntry], range: Range, limit: Int,
                        now: Date = .now, calendar: Calendar = .current) -> AuditStatistics {
        let since = now.addingTimeInterval(-range.seconds)
        var dated: [(date: Date, entry: AuditEntry)] = []
        var undated = 0
        for row in rows {
            if let date = APITime.date(row.ts) {
                dated.append((date, row))
            } else {
                undated += 1
            }
        }
        let inside = dated.filter { $0.date >= since && $0.date <= now }

        // Buckets: hourly for a day, daily otherwise. The bucket size follows
        // the range so a 30-day chart is not 720 invisible slivers.
        let hourSpan = range == .day
        var bucketCounts: [Date: Int] = [:]
        for (date, _) in inside {
            let start = bucketStart(date, hourly: hourSpan, calendar: calendar)
            bucketCounts[start, default: 0] += 1
        }
        let buckets = bucketCounts
            .map { Bucket(start: $0.key, count: $0.value) }
            .sorted { $0.start < $1.start }

        func slices(_ key: (AuditEntry) -> String?) -> [Slice] {
            var counts: [String: Int] = [:]
            for (_, entry) in inside {
                guard let value = key(entry), !value.isEmpty else { continue }
                counts[value, default: 0] += 1
            }
            return counts.map { Slice(label: $0.key, count: $0.value) }
                .sorted { $0.count == $1.count ? $0.label < $1.label : $0.count > $1.count }
        }

        // Heat: host × hour-of-day, over the same sample.
        var heatCounts: [String: [Int]] = [:]
        for (date, entry) in inside {
            let hour = calendar.component(.hour, from: date)
            heatCounts[entry.host, default: Array(repeating: 0, count: 24)][hour] += 1
        }
        var heat: [HeatCell] = []
        for (host, hours) in heatCounts {
            for (hour, count) in hours.enumerated() where count > 0 {
                heat.append(HeatCell(host: host, hour: hour, count: count))
            }
        }

        return AuditStatistics(
            loaded: rows.count, limit: limit, range: range,
            since: since, until: now, buckets: buckets,
            risks: slices { $0.riskLevel.isEmpty ? nil : $0.riskLevel },
            sources: slices { $0.source },
            hosts: Array(Set(rows.map(\.host))).sorted(),
            heat: heat,
            undated: undated)
    }

    private static func bucketStart(_ date: Date, hourly: Bool, calendar: Calendar) -> Date {
        let components: Set<Calendar.Component> = hourly
            ? [.year, .month, .day, .hour]
            : [.year, .month, .day]
        return calendar.date(from: calendar.dateComponents(components, from: date)) ?? date
    }
}
