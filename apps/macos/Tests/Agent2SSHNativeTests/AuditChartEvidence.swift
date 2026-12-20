import SwiftUI
@testable import Agent2SSHNative

/// A standalone rendering of the audit aggregates, used only for evidence
/// screenshots: the page itself keeps the charts collapsed by default, so the
/// chart area cannot otherwise be captured without a click.
struct AuditChartEvidence: View {
    let statistics: AuditStatistics

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("审计统计").font(.headline)
            Text(statistics.sampleNote)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            trend
            HStack(alignment: .top, spacing: 16) {
                slices("风险等级", statistics.risks)
                slices("请求来源", statistics.sources)
            }
            heat
        }
        .padding(14)
    }

    private var trend: some View {
        let peak = max(1, statistics.buckets.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text("事件量趋势").font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let slot = statistics.buckets.isEmpty
                    ? geometry.size.width
                    : geometry.size.width / CGFloat(statistics.buckets.count)
                HStack(alignment: .bottom, spacing: 1) {
                    ForEach(statistics.buckets) { bucket in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.accentColor.opacity(0.75))
                            .frame(width: max(1, slot - 1),
                                   height: max(2, CGFloat(bucket.count) / CGFloat(peak) * 60))
                    }
                }
                .frame(width: geometry.size.width, height: 64, alignment: .bottomLeading)
            }
            .frame(height: 64)
        }
    }

    private func slices(_ title: String, _ values: [AuditStatistics.Slice]) -> some View {
        let peak = max(1, values.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            if values.isEmpty {
                Text("无").font(.caption2).foregroundStyle(.tertiary)
            } else {
                ForEach(values.prefix(5)) { slice in
                    HStack(spacing: 4) {
                        Text(slice.label).font(.caption2).frame(width: 60, alignment: .leading)
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.accentColor.opacity(0.65))
                                .frame(width: max(2, geometry.size.width * CGFloat(slice.count) / CGFloat(peak)),
                                       height: 10)
                        }
                        .frame(height: 10)
                        Text(slice.count.formatted()).font(.caption2).monospacedDigit()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heat: some View {
        let peak = max(1, statistics.heat.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text("主机 × 小时").font(.caption2).foregroundStyle(.secondary)
            ForEach(statistics.hosts, id: \.self) { host in
                HStack(spacing: 1) {
                    Text(host).font(.caption2).frame(width: 60, alignment: .leading)
                    ForEach(0..<24, id: \.self) { hour in
                        let count = statistics.heat.first { $0.host == host && $0.hour == hour }?.count ?? 0
                        Rectangle()
                            .fill(count == 0 ? Color.secondary.opacity(0.10)
                                  : Color.accentColor.opacity(0.25 + 0.75 * Double(count) / Double(peak)))
                            .frame(width: 12, height: 12)
                    }
                }
            }
        }
    }
}
