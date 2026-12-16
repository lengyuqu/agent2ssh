import SwiftUI

struct ActivityView: View {
    let review: ReviewStore
    let online: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("实时活动").font(.headline)
                Spacer()
                if !online { Text("事件流离线").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(12)
            Divider()
            if review.activity.isEmpty {
                ContentUnavailableView("暂无活动", systemImage: "list.bullet",
                                       description: Text("连接后收到的服务事件会显示在这里。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(review.activity) { row in
                    switch row {
                    case let .gap(_, date):
                        Label("\(date.formatted(date: .omitted, time: .standard)) · 事件流曾中断，请在审计中补查。",
                              systemImage: "wifi.slash")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("activity-gap")
                    case let .event(event):
                        eventRow(event)
                    }
                }
                .listStyle(.inset)
                .accessibilityIdentifier("activity-list")
            }
        }
        .background(.background)
    }

    private func eventRow(_ event: DaemonEvent) -> some View {
        let detail = event.data
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(ReviewLabels.event(event.eventType)).fontWeight(.medium)
                if let host = detail?.host { Text(host).foregroundStyle(.secondary) }
                Spacer(minLength: 5)
                if let ts = event.timestamp, let date = APITime.date(ts) {
                    Text(date.formatted(date: .omitted, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let command = detail?.command ?? detail?.commandPreview {
                Text(command).font(.system(.caption, design: .monospaced)).lineLimit(3).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if let source = detail?.source { Text(source) }
                if let status = detail?.status, event.eventType == "approval_responded" {
                    Text(ReviewLabels.decision(status))
                }
                if let mode = detail?.mode { Text(mode == "paused" ? "已暂停" : "已恢复") }
                if let exit = detail?.exitCode { Text("退出码 \(exit)") }
                if let limit = detail?.limit { Text("限制 \(limit)") }
            }.font(.caption).foregroundStyle(.secondary)
            if let reason = detail?.reason { Text(reason).font(.caption).textSelection(.enabled) }
        }
        .padding(.vertical, 5)
        .accessibilityIdentifier("activity-\(event.eventType)")
    }
}
