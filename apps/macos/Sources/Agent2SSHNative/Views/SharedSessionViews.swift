import SwiftUI

struct SessionOccupancyView: View {
    let workspace: Workspace
    @State private var report: SessionOccupancy?
    private struct ClosePlan: Identifiable {
        let row: SessionOccupancy.Row
        let revision: UUID
        var id: UUID { row.id }
    }
    @State private var closing: ClosePlan?
    @State private var closingBusy = false
    @State private var actionError: String?
    @State private var reportRevision: UUID?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let actionError { Text(actionError).foregroundStyle(.orange).font(.caption) }
                if !workspace.available {
                    Text(L("不可用")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("session-occupancy-unavailable")
                } else if let error, reportRevision == workspace.hostRevision {
                    Text(error).foregroundStyle(.orange).font(.caption)
                        .accessibilityIdentifier("session-occupancy-unavailable")
                } else if let report, reportRevision == workspace.hostRevision {
                    Text(L("当前占用 \(report.sessions.count) 个会话")).font(.headline)
                        .accessibilityIdentifier("session-occupancy-count")
                    Text(L("占用按此服务登记的会话统计，包括交互终端和持久终端。"))
                        .font(.caption).foregroundStyle(.secondary)
                    if !report.limits.enabled { Text(L("会话限额未启用")).font(.caption) }
                    ForEach(report.counts) { count in
                        HStack {
                            Text(count.title)
                                .help(count.id)
                                .accessibilityHint(Text(count.id))
                            Spacer()
                            Text(count.limit == 0 ? "\(count.count)" : "\(count.count) / \(count.limit)")
                                .monospacedDigit()
                                .foregroundStyle(report.limits.enabled && count.limit > 0 && count.count >= count.limit
                                    ? .orange : .secondary)
                        }
                        .font(.caption)
                    }
                    Divider()
                    ForEach(report.sessions) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(row.host).fontWeight(.medium)
                                Spacer()
                                Text(row.pending ? L("等待建立") : SessionOccupancyLabels.kind(row.kind))
                                    .foregroundStyle(.secondary)
                                if row.kind == "agent" && !row.pending {
                                    Button(L("关闭会话…")) {
                                        if let revision = reportRevision { closing = ClosePlan(row: row, revision: revision) }
                                    }
                                    .disabled(closingBusy || reportRevision != workspace.hostRevision || !workspace.available)
                                }
                            }
                            Text(SessionOccupancyLabels.source(row.source) + " · " + L("空闲 \(row.idleSecs) 秒"))
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("session-occupancy-source-\(row.id.uuidString)")
                            DisclosureGroup(L("详情")) {
                                VStack(alignment: .leading, spacing: 2) {
                                    LabeledContent(L("来源")) {
                                        Text(row.source).accessibilityIdentifier("session-occupancy-source-raw-\(row.id.uuidString)")
                                    }
                                    LabeledContent(L("类型"), value: row.kind)
                                    Text(row.id.uuidString)
                                }
                                .font(.caption2.monospaced())
                                .textSelection(.enabled).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            .accessibilityIdentifier("session-occupancy-details-\(row.id.uuidString)")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("session-occupancy-row-\(row.id.uuidString)")
                        Divider()
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }.padding(12)
        }
        .confirmationDialog(L("关闭会话？"), isPresented: Binding(get: { closing != nil }, set: {
            if !$0 { closing = nil }
        }), presenting: closing) { plan in
            Button(L("关闭"), role: .destructive) {
                closing = nil
                closingBusy = true
                actionError = nil
                Task {
                    defer { closingBusy = false }
                    guard plan.revision == workspace.hostRevision else { return }
                    let outcome = await workspace.sessions.close(persistent: plan.row.id.uuidString.lowercased(), expectedRevision: plan.revision)
                    guard plan.revision == workspace.hostRevision else { return }
                    if case .failure(let failure) = outcome { self.actionError = failure.text }
                    workspace.sessions.refreshAfterClose()
                }
            }
        } message: { plan in
            Text(plan.row.host + " · " + plan.row.id.uuidString + " · " + L("空闲 \(plan.row.idleSecs) 秒"))
        }
        .accessibilityIdentifier("session-occupancy")
        .task(id: workspace.hostRevision) {
            let revision = workspace.hostRevision
            report = nil
            error = nil
            closing = nil
            reportRevision = revision
            actionError = nil
            while !Task.isCancelled && workspace.hasSharedCapability("sessions.usage") {
                do {
                    let snapshot = try await workspace.sharedGet(SessionOccupancy.self, "/sessions/usage",
                        capability: "sessions.usage", revision: revision)
                    guard !Task.isCancelled, revision == workspace.hostRevision else { return }
                    report = snapshot
                    error = nil
                } catch {
                    guard !Task.isCancelled, revision == workspace.hostRevision else { return }
                    self.error = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

extension Connection {
    var automaticTransport: AutoReuse? { connected || reconnecting ? nil : autoReuse }

    var diagnosticTitle: String {
        if reconnecting { return L("正在重连") }
        if connected { return healthy ? L("已连接") : L("连接异常") }
        switch automaticTransport?.state {
        case "connecting": return L("自动复用 · 正在连接")
        case "active": return L("自动复用 · 使用中")
        case "idle": return L("自动复用 · 空闲")
        case .some: return L("自动复用")
        case nil: return L("未连接")
        }
    }

    var diagnosticChannels: String? {
        if let reuse = automaticTransport {
            let counts = L("活动通道 \(reuse.activeChannels) · 已复用通道 \(reuse.reusedChannels)")
            if reuse.state == "idle", let seconds = reuse.idleRemainingSecs {
                return counts + " · " + L("约 \(seconds) 秒后回收")
            }
            return counts
        }
        guard let activeChannels, let reusedChannels else { return nil }
        return L("活动通道 \(activeChannels) · 已复用通道 \(reusedChannels)")
    }
}

struct ConnectionDiagnosticsView: View {
    let workspace: Workspace
    @State private var rows: [Connection]?
    @State private var snapshotRevision: UUID?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !workspace.available {
                    Text(L("不可用")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("session-connections-unavailable")
                } else if let error, snapshotRevision == workspace.hostRevision {
                    Text(error).font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("session-connections-unavailable")
                } else if let rows, snapshotRevision == workspace.hostRevision {
                    connectionRows(rows)
                } else {
                    ProgressView().controlSize(.small)
                }
            }.padding(12)
        }
        .accessibilityIdentifier("connection-diagnostics")
        .task(id: workspace.hostRevision) {
            let revision = workspace.hostRevision
            rows = nil
            error = nil
            snapshotRevision = revision
            while !Task.isCancelled && workspace.hasSharedCapability("connections.reconnect") {
                do {
                    let snapshot = try await workspace.sharedGet([Connection].self, "/connections",
                        capability: "connections.reconnect", revision: revision)
                    guard !Task.isCancelled, revision == workspace.hostRevision else { return }
                    rows = snapshot.sorted { $0.host < $1.host }
                    error = nil
                } catch {
                    guard !Task.isCancelled, revision == workspace.hostRevision else { return }
                    self.error = error.localizedDescription
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private func connectionRows(_ rows: [Connection]) -> some View {
        if rows.isEmpty {
            Text(L("暂无连接记录")).font(.caption).foregroundStyle(.secondary)
        }
        ForEach(rows, id: \.host) { row in
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(row.host).fontWeight(.medium)
                    Spacer()
                    Text(row.diagnosticTitle)
                        .foregroundStyle(row.healthy ? .green : .secondary)
                    let automatic = row.automaticTransport != nil
                    Button(automatic ? L("保持连接") : (row.connected ? L("重新连接") : L("连接"))) {
                        guard snapshotRevision == workspace.hostRevision else { return }
                        if automatic {
                            workspace.retain(row.host, connect: true)
                        } else {
                            workspace.reconnectRetained(row.host)
                        }
                    }
                    .accessibilityIdentifier("connection-action-\(row.host)")
                    .disabled(row.reconnecting || !workspace.available || workspace.connectionRequests.contains(row.host) ||
                        snapshotRevision != workspace.hostRevision)
                }
                if let channels = row.diagnosticChannels {
                    Text(channels)
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let attempt = row.attempt {
                    Text(L("阶段 \(attempt.phase) · 跳数 \(attempt.hop) · \(attempt.totalMs) ms"))
                        .font(.caption)
                    ForEach(Array(attempt.phases.enumerated()), id: \.offset) { _, phase in
                        Text("\(phase.host) \(phase.address) · \(phase.phase) · \(phase.durationMs) ms")
                            .font(.caption2).foregroundStyle(.secondary)
                        if let error = phase.error { Text(error).font(.caption).foregroundStyle(.orange) }
                    }
                    if let error = attempt.error { Text(error).font(.caption).foregroundStyle(.orange) }
                }
                if let error = row.lastError { Text(error).font(.caption).foregroundStyle(.orange) }
            }
            Divider()
        }
    }
}
