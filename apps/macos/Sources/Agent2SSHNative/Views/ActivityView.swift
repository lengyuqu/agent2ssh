import SwiftUI

/// Which section of the activity page is showing.
enum TunnelSection: Hashable {
    /// PM24: the lightweight summary segment. Still inside the activity page —
    /// no new navigation destination and never the default landing page.
    case overview
    case events
    case tunnels
    /// Daemon persistent PTY sessions and resident shells (PM15). A third
    /// segment, not a new destination: the activity page stays one place.
    case sessions
    case jobs
    /// Local container runtimes and containers (PM21). Shown only when the
    /// daemon advertises `containers.discover`.
    case containers
}

struct ActivityView: View {
    let review: ReviewStore
    let online: Bool
    @Bindable var layout: LayoutPreferences
    /// The tunnels section needs the workspace (it owns the store and the host
    /// list); the event list above does not. Optional so the activity list still
    /// renders in contexts that only have the review store.
    var workspace: Workspace?
    /// Overview card navigation, supplied by the window that owns the page and
    /// the approval sidebar. It only selects existing pages and panels.
    var navigateOverview: (OverviewRoute) -> Void = { _ in }
    var registeredEventsOnly = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localSection = TunnelSection.events

    private var section: TunnelSection {
        get { registeredEventsOnly ? .events : workspace?.activitySection ?? localSection }
        nonmutating set {
            guard !registeredEventsOnly else { return }
            if let workspace { workspace.activitySection = newValue } else { localSection = newValue }
        }
    }
    @State private var newestFirst = true
    /// Events-only filter. It never touches the tunnels or sessions sections,
    /// and it never triggers a session read.
    @State private var filter = ActivityFilter()
    @State private var filtering = false
    @State private var expanded: Set<String> = []
    /// The event a tapped notification asked for, highlighted until the user acts.
    @State private var revealed: String?
    @State private var revealTask: Task<Void, Never>?
    /// The filter in force before a reveal had to lift it, restored afterwards.
    @State private var filterBeforeReveal: ActivityFilter?
    @State private var filteringBeforeReveal: Bool?

    private var rows: [ReviewStore.Activity] {
        // The filter applies to events only: a gap row is not an event and is
        // always shown, because hiding a hole in the stream is the one thing a
        // filter must not do.
        let filtered = review.activity.filter { item in
            guard filter.isEmpty else {
                switch item {
                case .gap: return true
                case .event(let event): return filter.matches(event)
                }
            }
            return true
        }
        return newestFirst ? filtered : filtered.reversed()
    }

    private var sources: [String] {
        Array(Set(review.activity.compactMap { item -> String? in
            guard case .event(let event) = item else { return nil }
            return event.data?.source
        })).sorted()
    }

    private var kinds: [String] {
        Array(Set(review.activity.compactMap { item -> String? in
            guard case .event(let event) = item else { return nil }
            return event.eventType
        })).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("实时活动")).font(.headline)
                if registeredEventsOnly, let service = workspace?.remoteServiceName {
                    WorkbenchPreviewText(value: service).foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-activity-service")
                }
                Spacer()
                if registeredEventsOnly {
                    Label(online ? L("事件流在线") : L("事件流离线"), systemImage: online ? "wifi" : "wifi.slash")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier(online ? "remote-activity-stream-online" : "activity-stream-offline")
                } else if !online {
                    Label(L("事件流离线"), systemImage: "wifi.slash")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("activity-stream-offline")
                }
            }
            .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
            if registeredEventsOnly, let error = workspace?.eventError, !online {
                WorkbenchPreviewText(value: error, lines: 2, truncation: .tail)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.bottom, 4)
                    .accessibilityIdentifier("remote-activity-error")
            }
            if !registeredEventsOnly, let workspace {
                Picker("", selection: Binding(get: { section }, set: { section = $0 })) {
                    Text(L("概览")).tag(TunnelSection.overview)
                    Text(L("事件")).tag(TunnelSection.events)
                    Text(L("隧道")).tag(TunnelSection.tunnels)
                    Text(L("会话")).tag(TunnelSection.sessions)
                    if workspace.hasSharedCapability("exec.tasks") || workspace.hasSharedCapability("sftp.managed_transfers") || workspace.hasSharedCapability("playbooks.runs") {
                        Text(L("任务")).tag(TunnelSection.jobs)
                    }
                    if workspace.supports(.containersDiscover) {
                        Text(L("容器")).tag(TunnelSection.containers)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12).padding(.bottom, 6)
                .accessibilityIdentifier("activity-section")
            }
            if section == .overview, let workspace {
                OverviewView(workspace: workspace, navigate: navigateOverview)
            } else if section == .sessions, let workspace {
                SessionsView(workspace: workspace, layout: layout)
            } else if section == .tunnels, let workspace {
                // The tunnels section owns its own toolbar and fold entry; it
                // reuses the `activity` region rather than adding an 18th one.
                TunnelsView(workspace: workspace, layout: layout)
            } else if section == .jobs, let workspace {
                SharedJobsView(workspace: workspace)
            } else if section == .containers, let workspace,
                      workspace.supports(.containersDiscover) {
                ContainersView(workspace: workspace)
            } else {
                eventsSection
            }
        }
        .background(.background)
        .onDisappear {
            revealTask?.cancel()
            revealTask = nil
            endReveal()
        }
        .onChange(of: workspace?.locateRequest, initial: true) { _, request in
            guard let request else { return }
            reveal(request)
        }
        .onChange(of: (workspace?.hasSharedCapability("exec.tasks") ?? false) ||
            (workspace?.hasSharedCapability("sftp.managed_transfers") ?? false) ||
            (workspace?.hasSharedCapability("playbooks.runs") ?? false)) { _, supported in
            if !supported, section == .jobs { section = .events }
        }
        .onChange(of: workspace?.supports(.containersDiscover) ?? false) { _, supported in
            if !supported, section == .containers { section = .events }
        }
    }

    static func shouldConsumeLocate(_ request: LocateRequest) -> Bool {
        request.eventID != nil
    }

    /// Make one event visible, or report why it cannot be.
    ///
    /// A tapped notification can arrive while the page is on the tunnels or
    /// sessions segment, while the events region is folded, while a filter hides
    /// the row, and while the row's details are collapsed. All four are handled;
    /// the highlight fades out without pulling the user away from the event.
    private func reveal(_ request: LocateRequest) {
        guard let id = request.eventID else { return }
        guard let workspace else { return }
        if registeredEventsOnly && (!workspace.isPresentedService || !workspace.remoteEventsSupported) {
            workspace.finishLocate(.staleInstance)
            return
        }
        guard request.revision == nil || request.revision == workspace.hostRevision else {
            workspace.finishLocate(.staleInstance)
            return
        }
        guard let event = review.activity.compactMap({ item -> DaemonEvent? in
            guard case .event(let event) = item, event.id == id else { return nil }
            return event
        }).first else {
            // A gap row has no event id, and an evicted event is simply gone.
            workspace.finishLocate(.gone)
            return
        }
        revealTask?.cancel()
        endReveal()
        var clearedFilter = false
        // The event is only reachable on the events segment.
        if section != .events {
            section = .events
        }
        if !filter.matches(event) {
            filterBeforeReveal = filter
            filteringBeforeReveal = filtering
            filter = ActivityFilter()
            filtering = true
            clearedFilter = true
        }
        // A revealed row shows its details: the notification was about this event,
        // and a one-line row is not enough to recognise it.
        expanded.insert(id)
        revealed = id
        workspace.finishLocate(clearedFilter ? .revealedAfterClearingFilter : .revealed)
        revealTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2.5)) } catch { return }
            endReveal()
            revealTask = nil
        }
    }

    private func endReveal() {
        revealed = nil
        if let previous = filterBeforeReveal, filter == ActivityFilter() {
            filter = previous
            if let wasOpen = filteringBeforeReveal { filtering = wasOpen }
        }
        filterBeforeReveal = nil
        filteringBeforeReveal = nil
    }

    @ViewBuilder private var eventsSection: some View {
        HStack(spacing: 8) {
            Button(newestFirst ? L("最新在前") : L("最早在前"), systemImage: "arrow.up.arrow.down") {
                newestFirst.toggle()
            }
            .buttonStyle(.borderless).font(.caption)
            .accessibilityIdentifier("activity-order")
            Button {
                filtering.toggle()
            } label: {
                Image(systemName: filter.isEmpty
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
            }
            .buttonStyle(.borderless).font(.caption)
            .help(filter.isEmpty ? L("筛选事件") : L("筛选生效中：\(filter.summary)"))
            .accessibilityIdentifier("activity-filter-toggle")
            Spacer()
        }
        .padding(.horizontal, 12).padding(.bottom, 4)
        if filtering { filterBar }
        Divider()
        if review.activity.isEmpty {
            ContentUnavailableView(L("暂无活动"), systemImage: "list.bullet",
                                   description: Text(L("连接后收到的服务事件会显示在这里。")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                List(rows) { row in
                    switch row {
                    case let .gap(_, date, skipped):
                        // A counted gap and an inferred one are different facts: the
                        // daemon either said how many events it dropped, or the
                        // stream broke and nobody knows. Never invent a count.
                        Label(skipped.map {
                            L("\(date.formatted(date: .omitted, time: .standard)) · 事件流中断，服务端丢弃了 \($0) 个事件，已触发状态补查。")
                        } ?? L("\(date.formatted(date: .omitted, time: .standard)) · 事件流曾中断，漏收数量未知，请在审计中补查。"),
                              systemImage: "wifi.slash")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("activity-gap")
                    case let .event(event):
                        eventRow(event)
                            .id(event.id)
                            .listRowBackground(
                                revealed == event.id
                                    ? NativeAppColors.selected(fallback: .accentColor.opacity(0.16)) : .clear)
                    }
                }
                .listStyle(.inset)
                .accessibilityIdentifier("activity-list")
                .onChange(of: revealed, initial: true) { _, id in
                    guard let id else { return }
                    withTransaction(WorkbenchLocateScroll.transaction(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(id, anchor: .center)
                    }
                }
            }
            .overlay {
                if rows.isEmpty && !review.activity.isEmpty {
                    Text(L("没有匹配的事件。清除筛选可看到全部 \(review.activity.count) 项。"))
                        .font(.callout).foregroundStyle(.secondary)
                        .padding()
                        .accessibilityIdentifier("activity-no-match")
                }
            }
        }
    }

    @ViewBuilder private var filterBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(L("搜索事件、主机、命令或原因"), text: $filter.search)
                    .textFieldStyle(.roundedBorder).font(.caption)
                    .accessibilityIdentifier("activity-search")
                if !filter.isEmpty {
                    Button(L("清除")) { filter = ActivityFilter() }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("activity-filter-clear")
                }
            }
            HStack(spacing: 6) {
                Picker("", selection: $filter.source) {
                    Text(L("全部来源")).tag("")
                    ForEach(sources, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("activity-filter-source")
                Picker("", selection: $filter.kind) {
                    Text(L("全部类型")).tag("")
                    ForEach(kinds, id: \.self) { Text(ReviewLabels.event($0)).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("activity-filter-kind")
                Toggle(L("仅需关注"), isOn: $filter.attentionOnly)
                    .toggleStyle(.checkbox).font(.caption)
                    .accessibilityIdentifier("activity-filter-attention")
            }
            Text(L("\(filter.summary) · 匹配 \(rows.count) / 共 \(review.activity.count)"))
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("activity-filter-summary")
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.quinary)
    }

    private func eventRow(_ event: DaemonEvent) -> some View {
        let detail = event.data
        let isExpanded = expanded.contains(event.id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if revealed == event.id {
                    Image(systemName: "scope")
                        .font(.system(size: 12))
                        .foregroundStyle(NativeAppColors.accent)
                        .accessibilityHidden(true)
                }
                WorkbenchPreviewText(value: ReviewLabels.event(event.eventType)).fontWeight(.medium)
                Spacer(minLength: 4)
                if let ts = event.timestamp, let date = APITime.date(ts) {
                    Text(date.formatted(date: .omitted, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let host = detail?.host {
                WorkbenchPreviewText(value: L("主机：\(host)")).font(.caption).foregroundStyle(.secondary)
            }
            if let source = detail?.source {
                WorkbenchPreviewText(value: L("来源：\(source)")).font(.caption).foregroundStyle(.secondary)
            }
            if let command = detail?.command ?? detail?.commandPreview {
                WorkbenchPreviewText(value: command, lines: isExpanded ? nil : 3, truncation: .tail)
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            HStack(spacing: 8) {
                if let status = detail?.status, event.eventType == "approval_responded" {
                    Text(ReviewLabels.decision(status))
                }
                if let mode = detail?.mode { Text(mode == "paused" ? L("已暂停") : L("已恢复")) }
                if let exit = detail?.exitCode { Text(L("退出码 \(exit)")) }
                if let limit = detail?.limit { Text(L("限制 \(limit)")) }
            }.font(.caption).foregroundStyle(.secondary)
            if let reason = detail?.reason, !isExpanded {
                WorkbenchPreviewText(value: reason, lines: 2, truncation: .tail)
                    .font(.caption).textSelection(.enabled)
            }
            if isExpanded {
                // Only fields the daemon actually sent; a missing one says so
                // rather than showing an empty row that looks like a zero.
                VStack(alignment: .leading, spacing: 2) {
                    detailRow(L("事件 ID"), event.id)
                    detailRow(L("类型"), event.eventType)
                    detailRow(L("时间"), event.timestamp ?? L("未提供"))
                    detailRow(L("主机"), detail?.host ?? L("未提供"))
                    detailRow(L("来源"), detail?.source ?? L("未提供"))
                    detailRow(L("会话"), detail?.id ?? L("未提供"))
                    detailRow(L("状态"), detail?.status.map(ReviewLabels.decision) ?? L("未提供"))
                    detailRow(L("变更编号"), detail?.commandPreview == nil ? L("未提供") : (detail?.id ?? L("未提供")))
                    detailRow(L("原因"), detail?.reason ?? L("未提供"))
                    detailRow(L("需关注"), ActivityAttention.needsAttention(event) ? L("是") : L("否"))
                }
                .padding(.top, 3)
                .accessibilityIdentifier("activity-detail")
            }
            Button(isExpanded ? L("收起详情") : L("详情")) {
                if isExpanded { expanded.remove(event.id) } else { expanded.insert(event.id) }
            }
            .buttonStyle(.link).font(.caption2)
            .accessibilityIdentifier("activity-detail-toggle")
        }
        .padding(.vertical, 5)
        .accessibilityIdentifier("activity-\(event.eventType)")
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label).font(.caption2).foregroundStyle(.tertiary)
                .frame(width: 64, alignment: .leading)
            Text(value).font(.caption2).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
