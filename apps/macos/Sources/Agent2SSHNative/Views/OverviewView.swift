import SwiftUI

/// Activity → 概览. Six lightweight summaries over state the workspace already
/// holds. No chart, no dashboard home page, no new navigation item: every card
/// jumps to an existing page or panel.
struct OverviewView: View {
    let workspace: Workspace
    var navigate: (OverviewRoute) -> Void = { _ in }
    var canNavigate: (OverviewRoute) -> Bool = { _ in true }
    var refreshRemote: (() -> Void)?
    @State private var windowVisible = false
    @State private var sshAction: SSHAction?
    @State private var sshNotice: String?

    private enum SSHAction: Equatable {
        case locate(RecentSSHFailure), recheck(RecentSSHFailure)
    }

    private struct Presentation: Equatable {
        let revision: UUID
        let instance: UUID
    }

    private var presentation: Presentation? {
        guard windowVisible, workspace.available, let revision = workspace.hostRevision,
              workspace.remoteServiceName == nil || workspace.remoteOverviewAuditAvailable else { return nil }
        return Presentation(revision: revision, instance: workspace.instanceToken)
    }

    private var snapshot: OverviewSnapshot { OverviewModel.snapshot(workspace) }

    var body: some View {
        let snapshot = snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                header(snapshot)
                if !snapshot.online {
                    offlineBanner(snapshot)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10, alignment: .top)],
                          alignment: .leading, spacing: 10) {
                    ForEach(snapshot.cards) { card in
                        cardView(card)
                    }
                }
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    recentSSHFailures(workspace.recentSSHFailures(at: context.date))
                }
                if workspace.remoteServiceName == nil || workspace.remoteOverviewAuditAvailable { footer }
            }
            .padding(12)
        }
        .background(.background)
        .background(OverviewWindowVisibility { visible in
            windowVisible = visible
            if !visible { workspace.showOverviewAudit(revision: nil) }
        })
        .onChange(of: presentation, initial: true) { _, current in
            workspace.showOverviewAudit(revision: current?.revision)
            if current != nil { workspace.refreshOverview() }
        }
        .onAppear {
            if workspace.remoteServiceName != nil { workspace.refreshOverview() }
        }
        .task(id: windowVisible && workspace.remoteOverviewAuditAvailable) {
            guard windowVisible, workspace.remoteOverviewAuditAvailable else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                workspace.refreshTopology()
            }
        }
        .task(id: sshAction) {
            if let sshAction { await performSSHAction(sshAction) }
        }
        .onChange(of: workspace.instanceToken) { _, _ in clearSSHAction() }
        .onDisappear {
            workspace.showOverviewAudit(revision: nil)
            clearSSHAction()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview")
    }

    private func recentSSHFailures(_ failures: [RecentSSHFailure]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("近期主动 SSH 连接失败"), systemImage: "exclamationmark.circle")
                .font(.headline)
            Text(L("过去 24 小时 · 每台主机保留最近一次失败，最多 \(RecentSSHFailures.limit) 台。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("overview-ssh-failures-scope")
            if failures.isEmpty {
                Text(L("暂无近期主动 SSH 连接失败。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("overview-ssh-failures-empty")
            }
            ForEach(failures) { failure in
                Divider()
                recentSSHFailureRow(failure)
            }
            if let sshNotice {
                Text(sshNotice).font(.caption)
                    .accessibilityIdentifier("overview-ssh-failures-result")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NativeAppColors.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(NativeAppColors.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview-ssh-failures")
    }

    private func recentSSHFailureRow(_ failure: RecentSSHFailure) -> some View {
        let identifier = "overview-ssh-failure-\(failure.host)"
        let available = workspace.recentSSHFailureRoute(failure) != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(failure.host).font(.callout.weight(.semibold))
                Spacer()
                Text(failure.occurredAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier(identifier + "-time")
            }
            Text(failure.reason.title).font(.caption)
                .accessibilityIdentifier(identifier + "-reason")
            if failure.reason.kind == .unknown, let reason = failure.reason.raw {
                Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack {
                Button(L("定位主机")) { startSSHAction(.locate(failure)) }
                    .disabled(!available || !canNavigate(.hosts) || sshAction != nil)
                    .accessibilityIdentifier(identifier + "-locate")
                Button(sshAction == .recheck(failure) ? L("正在检查…") : L("再次检查 SSH 连接")) {
                    startSSHAction(.recheck(failure))
                }
                .disabled(!available || !workspace.canRecheckRecentSSHFailure || sshAction != nil)
                .help(workspace.available && !workspace.canRecheckRecentSSHFailure
                      ? L("当前服务不支持按已核对的 SSH 路由检查。") : L("再次检查 SSH 连接"))
                .accessibilityIdentifier(identifier + "-recheck")
                SSHFailureDetailsButton(failure: failure.reason, identifier: identifier)
            }
            .font(.caption)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private func startSSHAction(_ action: SSHAction) {
        guard sshAction == nil else { return }
        sshNotice = nil
        sshAction = action
    }

    private func clearSSHAction() {
        sshAction = nil
        sshNotice = nil
    }

    private func performSSHAction(_ action: SSHAction) async {
        defer { if sshAction == action { sshAction = nil } }
        do {
            switch action {
            case .locate(let failure):
                try await workspace.locateRecentSSHFailure(failure)
                if workspace.remoteServiceName != nil { navigate(.hosts) }
            case .recheck(let failure):
                let reachable = try await workspace.recheckRecentSSHFailure(failure)
                guard !Task.isCancelled else { return }
                sshNotice = reachable ? L("「\(failure.host)」的 SSH 连接检查成功。")
                    : L("「\(failure.host)」的 SSH 连接仍然失败。")
            }
        } catch {
            if !Task.isCancelled { sshNotice = error.localizedDescription }
        }
    }

    private func header(_ snapshot: OverviewSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(connectionLabel(online: snapshot.online))
                .font(.caption)
                .foregroundStyle(workspace.available ? Color.secondary : Color.orange)
                .accessibilityIdentifier("overview-connection")
            Spacer()
            if let at = snapshot.generatedAt {
                Text(L("快照时间 \(OverviewModel.time(at))"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("overview-snapshot-time")
            }
            Button(L("刷新"), systemImage: "arrow.clockwise") {
                if let refreshRemote { refreshRemote() }
                else { workspace.refreshOverview() }
            }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityIdentifier("overview-refresh")
        }
    }

    private func connectionLabel(online: Bool) -> String {
        if let service = workspace.remoteServiceName {
            return online ? L("登记服务 \(service) 在线") : L("登记服务 \(service) 离线")
        }
        return online ? L("本地 daemon 在线") : L("本地 daemon 离线")
    }

    private func offlineBanner(_ snapshot: OverviewSnapshot) -> some View {
        let message = if workspace.remoteServiceName != nil {
            L("当前无法读取所选登记服务。")
        } else {
            snapshot.generatedAt.map { L("daemon 当前离线，显示最后一次有效快照（\(OverviewModel.time($0))）。") }
                ?? L("daemon 当前离线，尚未取得有效快照。")
        }
        return Label(message,
              systemImage: "wifi.slash")
            .font(.caption)
            .foregroundStyle(.orange)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("overview-offline-banner")
    }

    private func cardView(_ card: OverviewCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: card.kind.systemImage)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Text(card.kind.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                stateBadge(card.state)
            }
            Text(card.value)
                .font(.title3.weight(.semibold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("overview-value-\(card.kind.rawValue)")
            Text(card.detail)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let scope = card.scope {
                Text(scope).font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("overview-scope-\(card.kind.rawValue)")
            }
            Spacer(minLength: 0)
            if !card.actionTitle.isEmpty, canNavigate(card.route) {
                HStack {
                    Spacer()
                    Button(card.actionTitle) { navigate(card.route) }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("overview-action-\(card.kind.rawValue)")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 124, alignment: .topLeading)
        .background(NativeAppColors.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(NativeAppColors.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("overview-card-\(card.kind.rawValue)")
    }

    @ViewBuilder private func stateBadge(_ state: OverviewCardState) -> some View {
        switch state {
        case .loading:
            ProgressView().controlSize(.mini).accessibilityLabel(L("加载中"))
        case .ready: EmptyView()
        case .empty:
            Text(L("无待办")).font(.caption2).foregroundStyle(.secondary)
        case .offline:
            Text(L("离线快照")).font(.caption2).foregroundStyle(.orange)
        case .unknown(let reason):
            Text(L("未知 · \(reason)")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .failed(let reason):
            Text(L("失败")).font(.caption2).foregroundStyle(.orange).help(reason)
        }
    }

    private var footer: some View {
        Text(L("审计摘要使用独立的 24 小时查询，在概览可见时约每 60 秒刷新。"))
            .font(.caption2).foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("overview-scope-note")
    }
}
