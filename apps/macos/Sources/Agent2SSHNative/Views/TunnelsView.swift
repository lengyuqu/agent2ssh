import SwiftUI

/// The tunnels section of the activity page, plus the list every other entry
/// point shows.
///
/// Nothing here invents state: a rule's port, connections and bytes come from
/// `GET /forwards/stats` joined by id, and a daemon without that route is told
/// apart from a daemon with no tunnels.
struct TunnelsView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    var paletteTarget: RemotePaletteTunnelTarget?
    @State private var editor: TunnelEditorDraft?
    @State private var creationBatch: TunnelBatch?
    @State private var showingCreationBatch = false
    @State private var deletion: Tunnel?
    @State private var selectedRules: Set<UUID> = []
    @State private var batchConfirmation: TunnelControlSelection?
    @State private var batchOperation: UUID?
    private var batchBusy: Bool { batchOperation != nil }
    @State private var batchMessage: String?
    @State private var batchResults: [UUID: String] = [:]

    private var store: TunnelStore { workspace.tunnels }

    private var topologyTarget: TopologyTunnelTarget? {
        guard let reveal = workspace.topology.reveal, reveal.scope == TopologyNavigationScope(workspace),
              case .tunnels(let target) = reveal.destination else { return nil }
        return target
    }

    private func matchingRules(for target: TopologyTunnelTarget) -> Set<UUID> {
        if let matches = target.matches(workspace.tunnels.rules) { return matches }
        let request = TopologyNavigationRequest.endpoint(nodeID: target.nodeID, address: target.address)
        guard case .success(.tunnels(let current)) = TopologyModel.navigation(
            request, in: workspace, from: TopologyNavigationScope(workspace)) else { return [] }
        return Set(target.ruleIDs).intersection(current.ruleIDs)
    }

    private var currentScope: TunnelListScope {
        TunnelListScope(sorted: store.sorted, host: store.hostFilter,
                        revealing: topologyTarget.map(matchingRules(for:)) ?? [])
    }

    var body: some View {
        let target = paletteTarget == nil ? topologyTarget : nil
        let relatedIDs = target.map(matchingRules(for:)) ?? []
        let scope = TunnelListScope(sorted: store.sorted, host: store.hostFilter, revealing: relatedIDs)
        VStack(alignment: .leading, spacing: 0) {
            header
            if paletteTarget == nil {
                toolbar(scope)
                if store.loaded && store.capability != .unsupported { filterBar(scope) }
            }
            if let target {
                topologyLocation(target, relatedCount: relatedIDs.count, filterLifted: scope.liftedForTopology)
            }
            if let batchMessage {
                Text(batchMessage).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12)
            }
            Divider()
            if let paletteTarget {
                paletteContent(paletteTarget)
            } else {
                content(scope: scope, relatedIDs: relatedIDs)
            }
        }
        .background(.background)
        .task {
            if !store.loaded || paletteTarget != nil { store.reload() }
            if paletteTarget == nil { store.startPolling() }
        }
        .onDisappear { if paletteTarget == nil { store.stopPolling() } }
        .onChange(of: workspace.instanceToken) { _, _ in clearBatchState() }
        .onChange(of: workspace.hostRevision) { _, _ in clearBatchState() }
        .onChange(of: scope.visibleIDs) { _, ids in selectedRules.formIntersection(ids) }
        .onChange(of: store.rules.map(\.id)) { _, ids in
            let current = Set(ids)
            batchResults = batchResults.filter { current.contains($0.key) }
        }
        .sheet(item: $editor) { draft in
            TunnelEditor(workspace: workspace, draft: draft) { editor = nil }
        }
        .sheet(isPresented: $showingCreationBatch) {
            if let creationBatch {
                TunnelBatchEditor(workspace: workspace, model: creationBatch,
                    finish: { showingCreationBatch = false }, startNew: { openCreationBatch(fresh: true) })
                .nativeAppTheme()
            }
        }
        .confirmationDialog(L("删除隧道「\(deletion?.rule.label ?? "")」？"),
                            isPresented: Binding(get: { deletion != nil },
                                                 set: { if !$0 { deletion = nil } }),
                            presenting: deletion) { tunnel in
            Button(L("删除"), role: .destructive) {
                let id = tunnel.id
                deletion = nil
                guard paletteTarget == nil || (paletteTarget?.scope.matches(workspace) == true
                    && store.rules.filter({ $0.id == id }) == [tunnel.rule] && !store.uncertain) else { return }
                store.delete(id)
            }
            Button(L("取消"), role: .cancel) { deletion = nil }
        } message: { tunnel in
            Text(describe(tunnel) + L("\n\n删除后该端口立即释放，正在经它传输的连接会中断。"))
        }
    }

    @ViewBuilder private func paletteContent(_ target: RemotePaletteTunnelTarget) -> some View {
        if !target.scope.matches(workspace) {
            Text(L("导航来源已变化，请重新选择。"))
        } else if store.loading {
            ProgressView().controlSize(.small)
        } else if let error = store.error, store.uncertain {
            unavailable(error)
        } else {
            let available = store.sorted.filter { target.rule == nil || $0.rule == target.rule }
            if available.isEmpty {
                unavailable(L("当前服务中未找到所指定的隧道。"))
            } else {
                list(available, relatedIDs: Set(available.map(\.id)))
            }
        }
    }

    private func clearBatchState() {
        batchOperation = nil
        batchConfirmation = nil
        selectedRules.removeAll()
        batchResults.removeAll()
        batchMessage = nil
    }

    private func topologyLocation(_ target: TopologyTunnelTarget, relatedCount: Int, filterLifted: Bool) -> some View {
        let unavailableCount = target.unavailableCount + target.ruleIDs.count - relatedCount
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Label(L("拓扑目标 \(target.address) · 定位 \(relatedCount) 条隧道"), systemImage: "scope")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("topology-tunnel-reveal")
                Spacer(minLength: 4)
                Button(L("关闭"), systemImage: "xmark") { workspace.topology.clearReveal() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(L("关闭"))
                    .accessibilityIdentifier("topology-tunnel-reveal-close")
            }
            if filterLifted {
                Text(L("已显示全部主机以定位关联隧道。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("topology-tunnel-filter-lifted")
            }
            if !workspace.available {
                Text(L("服务离线，显示缓存的拓扑位置。"))
                    .accessibilityIdentifier("topology-tunnel-offline")
            }
            if unavailableCount > 0 {
                Text(L("\(unavailableCount) 条关联隧道已无法定位。"))
                    .accessibilityIdentifier("topology-tunnel-reveal-message")
            }
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label(L("隧道"), systemImage: "arrow.left.arrow.right").font(.headline)
            Spacer()
            if store.capability == .withoutStats {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
                    .help(store.capability.detail)
                    .accessibilityIdentifier("tunnel-stats-missing")
            }
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 4)
    }

    private func toolbar(_ scope: TunnelListScope) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                creationButtons
                operationButtons(scope)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { creationButtons }
                HStack(spacing: 8) { operationButtons(scope) }
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.bottom, 4)
        .confirmationDialog(batchConfirmation?.action.title ?? "",
                            isPresented: Binding(get: { batchConfirmation != nil },
                                                 set: { if !$0 { batchConfirmation = nil } }),
                            presenting: batchConfirmation) { selection in
            Button(selection.action.title) {
                batchConfirmation = nil
                guard Set(selection.ids) == selectedRules else {
                    batchMessage = L("可见规则或服务已变化，请重新选择。")
                    return
                }
                control(selection, reportingStaleSelection: true)
            }
            .accessibilityIdentifier("tunnel-batch-confirm")
            Button(L("取消"), role: .cancel) { batchConfirmation = nil }
        } message: { selection in
            Text(L("对所选的 \(selection.ids.count.formatted()) 条可见隧道执行操作？"))
        }
    }

    @ViewBuilder private var creationButtons: some View {
        Button(L("新建隧道…")) { editor = TunnelEditorDraft(host: workspace.selected ?? workspace.hosts.first?.name ?? "") }
            .disabled(!canManage || workspace.hosts.isEmpty)
            .accessibilityIdentifier("tunnel-new")
        Button(L("批量创建…")) { openCreationBatch() }
            .disabled(!canManage || workspace.hosts.isEmpty || workspace.hostRevision == nil)
            .accessibilityIdentifier("tunnels-add-batch")
    }

    @ViewBuilder private func operationButtons(_ scope: TunnelListScope) -> some View {
        if workspace.supportsShared("forwards.control") {
            batchMenu(scope)
        }
        if batchBusy { ProgressView().controlSize(.small) }
        Button(L("刷新"), systemImage: "arrow.clockwise") { store.reload() }
            .labelStyle(.iconOnly)
            .disabled(store.loading)
            .help(L("重新读取规则与统计"))
            .accessibilityIdentifier("tunnel-refresh")
    }

    private func batchMenu(_ scope: TunnelListScope) -> some View {
        Menu(L("批量")) {
            Button(L("全选可见规则")) { selectedRules = currentScope.visibleIDs }
                .disabled(scope.visible.isEmpty)
                .accessibilityIdentifier("tunnel-select-visible")
            Button(L("取消选择")) { selectedRules.removeAll() }
                .disabled(selectedRules.isEmpty)
                .accessibilityIdentifier("tunnel-clear-selection")
            Divider()
            batchButton(.start, scope: scope)
            batchButton(.stop, scope: scope)
            batchButton(.restart, scope: scope)
            batchButton(.probe, scope: scope)
        }
        .disabled(batchBusy || !workspace.isPresentedService)
        .accessibilityIdentifier("tunnel-batch")
    }

    private func batchButton(_ action: TunnelControlAction, scope: TunnelListScope) -> some View {
        Button(action.title) {
            batchConfirmation = controlSelection(action, ids: selectedRules)
        }
        .disabled(!canControl(selectedRules, in: scope))
        .accessibilityIdentifier("tunnel-batch-\(action.rawValue)")
    }

    private func filterBar(_ scope: TunnelListScope) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                filterMenu(scope)
                filterSummary(scope)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                filterMenu(scope)
                filterSummary(scope)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func filterMenu(_ scope: TunnelListScope) -> some View {
        let title = scope.host ?? L("全部主机")
        return Menu {
            hostFilterOption(nil, scope: scope)
            if !scope.hosts.isEmpty { Divider() }
            ForEach(scope.hosts, id: \.self) { alias in hostFilterOption(alias, scope: scope) }
        } label: {
            Label(title, systemImage: "line.3.horizontal.decrease.circle")
                .lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton)
        .disabled(batchBusy)
        .help(L("按隧道所属主机筛选"))
        .accessibilityLabel(title)
        .accessibilityIdentifier("tunnel-host-filter")
    }

    private func hostFilterOption(_ alias: String?, scope: TunnelListScope) -> some View {
        let title = alias ?? L("全部主机")
        return Button {
            guard !batchBusy else { return }
            if topologyTarget != nil { workspace.topology.clearReveal() }
            store.filterHosts(to: alias)
            selectedRules.formIntersection(currentScope.visibleIDs)
            batchMessage = nil
        } label: {
            if alias == scope.host { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .accessibilityIdentifier(alias.map { "tunnel-host-filter-host-\($0)" } ?? "tunnel-host-filter-all")
    }

    private func filterSummary(_ scope: TunnelListScope) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { filterSummaryItems(scope) }
            VStack(alignment: .leading, spacing: 3) { filterSummaryItems(scope) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private func filterSummaryItems(_ scope: TunnelListScope) -> some View {
        Text(L("显示 \(scope.visible.count.formatted()) 条规则"))
            .accessibilityIdentifier("tunnel-filter-count")
        if scope.hasStats {
            Label(L("\(scope.listeningCount) 个监听中"), systemImage: "bolt.horizontal.fill")
                .foregroundStyle(scope.listeningCount > 0 ? Color.green : Color.secondary)
                .accessibilityIdentifier("tunnel-running-count")
            let bytes = ByteCountFormatter.string(fromByteCount: scope.totalBytes, countStyle: .binary)
            Text(L("连接 \(scope.totalConnections.formatted()) · 流量 \(bytes)"))
                .accessibilityIdentifier("tunnel-totals")
        }
    }

    private func openCreationBatch(fresh: Bool = false) {
        guard let revision = workspace.hostRevision,
              let host = workspace.selected ?? workspace.hosts.first?.name else { return }
        if fresh || creationBatch?.revision != revision || creationBatch?.service != workspace.remoteServiceName {
            creationBatch = TunnelBatch(host: host, revision: revision, service: workspace.remoteServiceName)
        }
        showingCreationBatch = true
    }

    private var canManage: Bool { store.capability != .unsupported && workspace.available }

    @ViewBuilder private func content(scope: TunnelListScope, relatedIDs: Set<UUID>) -> some View {
        if let error = store.error, store.rules.isEmpty {
            unavailable(error)
        } else if store.capability == .unsupported {
            unavailable(store.capability.detail)
        } else if !store.loaded && store.loading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.rules.isEmpty {
            emptyState
        } else {
            list(scope.visible, relatedIDs: relatedIDs)
        }
    }

    private func unavailable(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").font(.title3).foregroundStyle(.orange)
            Text(message).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(.horizontal, 16)
            Button(L("重试")) { store.reload() }.buttonStyle(.link).font(.caption)
                .accessibilityIdentifier("tunnel-retry")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("tunnel-unavailable")
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(L("还没有隧道"), systemImage: "arrow.left.arrow.right")
        } description: {
            Text(L("隧道把本机端口转发到远端，或把远端端口转发回本机。规则由本地服务保存，重启服务后不会自动重建。"))
        } actions: {
            Button(L("新建隧道…")) { editor = TunnelEditorDraft(host: workspace.selected ?? workspace.hosts.first?.name ?? "") }
                .disabled(!canManage || workspace.hosts.isEmpty)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("tunnel-empty")
    }

    private func list(_ visible: [Tunnel], relatedIDs: Set<UUID>) -> some View {
        let firstMatch = visible.first { relatedIDs.contains($0.id) }?.id
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let report = store.lastEditReport, !report.succeeded { editReportBanner(report) }
                    if store.uncertain { uncertainBanner }
                    ForEach(visible) { tunnel in
                        row(tunnel, highlighted: relatedIDs.contains(tunnel.id))
                            .id(tunnel.id)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .accessibilityIdentifier("tunnel-list")
            .onChange(of: firstMatch, initial: true) { _, id in
                if let id { reader.scrollTo(id, anchor: .center) }
            }
            .onChange(of: workspace.topology.reveal?.id) { _, _ in
                if let firstMatch { reader.scrollTo(firstMatch, anchor: .center) }
            }
        }
    }

    /// What an unfinished edit actually left behind, kept on the page after the
    /// editor closes. It names the original configuration, whether a
    /// replacement exists, which step failed and what can be done — the four
    /// things a person needs to get back to a working tunnel.
    private func editReportBanner(_ report: TunnelEditReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(report.outcome.title, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(report.outcome == .originalLost ? .red : .orange)
                Spacer()
                Button(L("刷新")) { store.reload() }.buttonStyle(.link).font(.caption)
                Button(L("知道了")) { store.dismissEditReport() }.buttonStyle(.link).font(.caption)
                    .accessibilityIdentifier("tunnel-edit-report-dismiss")
            }
            Text(report.detail)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityIdentifier("tunnel-edit-report")
    }

    private var uncertainBanner: some View {
        HStack(spacing: 8) {
            Label(L("上一步的结果待确认，已重新读取真实状态。"), systemImage: "questionmark.circle")
                .font(.callout).foregroundStyle(.orange)
            Spacer()
            Button(L("刷新")) { store.reload() }.buttonStyle(.link).font(.caption)
                .accessibilityIdentifier("tunnel-recheck")
        }
        .accessibilityIdentifier("tunnel-uncertain")
    }

    private func row(_ tunnel: Tunnel, highlighted: Bool) -> some View {
        let rule = tunnel.rule
        let busy = store.busy.contains(tunnel.id) || store.deleting.contains(tunnel.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if paletteTarget == nil, workspace.supportsShared("forwards.control") {
                    Toggle("", isOn: Binding(get: { selectedRules.contains(rule.id) }, set: {
                        guard currentScope.visibleIDs.contains(rule.id) else { return }
                        if $0 { selectedRules.insert(rule.id) } else { selectedRules.remove(rule.id) }
                    }))
                    .labelsHidden().disabled(batchBusy)
                    .accessibilityLabel(L("选择隧道 \(rule.label)"))
                    .accessibilityIdentifier("tunnel-select-\(rule.id.uuidString)")
                }
                stateBadge(tunnel)
                Text(rule.label).fontWeight(.medium)
                HostReferenceLink(workspace: workspace, alias: rule.host, source: .tunnel(rule),
                                  identifier: "tunnel-locate-host-\(rule.id.uuidString)")
                    .font(.caption)
                if highlighted && paletteTarget == nil {
                    Text(L("拓扑目标")).font(.caption2).foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("topology-tunnel-match-\(rule.id.uuidString)")
                }
                Spacer(minLength: 6)
                if busy { ProgressView().controlSize(.mini) }
                if paletteTarget == nil, workspace.supportsShared("forwards.control") {
                    Menu {
                        if workspace.supportsShared("forwards.control.save_current") {
                            Button(L("保存规则")) { save(rule, autoStart: false) }
                                .disabled(tunnel.state != .stopped && tunnel.state != .error)
                            Button(L("保存（启动后随服务恢复）")) { save(rule, autoStart: true) }
                                .disabled(tunnel.state != .stopped && tunnel.state != .error)
                        }
                        Button(L("检测目标")) { control(.probe, ids: [rule.id]) }
                        Button(L("重启")) { control(.restart, ids: [rule.id]) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(batchBusy || busy)
                }
                if let paletteTarget {
                    paletteControls(tunnel, target: paletteTarget, busy: busy)
                } else {
                    controls(tunnel, busy: busy || batchBusy)
                }
            }
            Text(describe(tunnel))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
            if let note = store.failures[tunnel.id] {
                Label(note, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("tunnel-failure-\(rule.id.uuidString)")
            }
            if let policy = tunnel.stats?.saved {
                Text(policy.autoStart ? (policy.desiredRunning ? L("服务重启时恢复") : L("已保存规则 · 启动后随服务恢复")) : L("已保存规则"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let probe = tunnel.stats?.targetProbe {
                Text((probe.reachable ? L("上次检测目标可达") : L("上次检测目标不可达 · \(probe.error ?? "")")) + " · " + probe.checkedAt)
                    .font(.caption).foregroundStyle(probe.reachable ? .green : .orange)
            }
            if let result = batchResults[rule.id] {
                Text(result).font(.caption).foregroundStyle(.secondary)
            }
            statsRow(tunnel)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted ? AnyShapeStyle(Color.accentColor.opacity(0.12)) : AnyShapeStyle(.quinary),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(tunnel.stats?.state.isFailure == true
                          ? AnyShapeStyle(Color.orange.opacity(0.5)) : AnyShapeStyle(.quaternary)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tunnel-row-\(rule.id.uuidString)")
    }

    private func canControl(_ ids: Set<UUID>, in scope: TunnelListScope) -> Bool {
        !ids.isEmpty && ids.isSubset(of: scope.visibleIDs) &&
            ids.isDisjoint(with: store.busy) && ids.isDisjoint(with: store.deleting)
    }

    private func controlSelection(_ action: TunnelControlAction, ids: Set<UUID>) -> TunnelControlSelection? {
        let scope = currentScope
        guard !batchBusy, workspace.isPresentedService, workspace.supportsShared("forwards.control"),
              let revision = workspace.hostRevision, canControl(ids, in: scope),
              let rules = scope.selectedRules(ids) else { return nil }
        return TunnelControlSelection(action: action, rules: rules, instance: workspace.instanceToken, revision: revision)
    }

    private func control(_ action: TunnelControlAction, ids: Set<UUID>) {
        guard let selection = controlSelection(action, ids: ids) else { return }
        control(selection)
    }

    private func control(_ selection: TunnelControlSelection, reportingStaleSelection: Bool = false) {
        let ids = selection.ids
        let requested = Set(ids)
        let revision = selection.revision
        let scope = currentScope
        guard !batchBusy, workspace.isPresentedService, workspace.supportsShared("forwards.control"),
              selection.matches(scope, instance: workspace.instanceToken, revision: workspace.hostRevision),
              canControl(requested, in: scope) else {
            if reportingStaleSelection { batchMessage = L("可见规则或服务已变化，请重新选择。") }
            return
        }
        let operation = UUID()
        batchOperation = operation
        batchMessage = nil
        for id in ids { batchResults.removeValue(forKey: id) }
        Task {
            defer { if batchOperation == operation { batchOperation = nil } }
            do {
                let scope = currentScope
                guard workspace.isPresentedService, batchOperation == operation,
                      selection.matches(scope, instance: workspace.instanceToken, revision: workspace.hostRevision),
                      canControl(requested, in: scope) else {
                    if reportingStaleSelection, batchOperation == operation {
                        batchMessage = L("可见规则或服务已变化，请重新选择。")
                    }
                    return
                }
                let report = try await workspace.sharedPost(ForwardControlReport.self, "/forwards/control",
                    capability: "forwards.control", revision: revision,
                    body: ForwardControlRequest(action: selection.action.rawValue, ids: ids), timeout: 600)
                guard selection.instance == workspace.instanceToken, revision == workspace.hostRevision,
                      batchOperation == operation else { return }
                for id in ids { batchResults[id] = L("结果待确认") }
                for row in report.results where requested.contains(row.id) {
                    if let error = row.error {
                        batchResults[row.id] = error.text
                    } else if let probe = row.result?.targetProbe {
                        batchResults[row.id] = probe.reachable == true ? L("目标可达") : L("目标不可达 · \(probe.error ?? "")")
                    } else {
                        batchResults[row.id] = row.result?.ok == true ? L("操作成功") : L("结果待确认")
                    }
                }
            } catch {
                guard selection.instance == workspace.instanceToken, revision == workspace.hostRevision,
                      batchOperation == operation else { return }
                batchMessage = error.localizedDescription
            }
            store.reload()
        }
    }

    private func save(_ rule: ForwardRule, autoStart: Bool) {
        guard !batchBusy, workspace.supportsShared("forwards.control.save_current"),
              !store.busy.contains(rule.id), !store.deleting.contains(rule.id),
              store.rules.contains(rule), let revision = workspace.hostRevision else { return }
        let operation = UUID()
        batchOperation = operation
        batchMessage = nil
        batchResults.removeValue(forKey: rule.id)
        Task {
            defer { if batchOperation == operation { batchOperation = nil } }
            do {
                let report = try await workspace.sharedPost(ForwardSaveResult.self, "/forwards/control",
                    capability: "forwards.control.save_current", revision: revision,
                    body: ForwardControlRequest(action: "save_current", ids: nil, rule: rule, autoStart: autoStart))
                guard revision == workspace.hostRevision, batchOperation == operation else { return }
                batchResults[rule.id] = report.rule == rule && report.autoStart == autoStart ? L("已保存规则") : L("结果待确认")
            } catch {
                guard revision == workspace.hostRevision, batchOperation == operation else { return }
                batchMessage = error.localizedDescription
            }
            store.reload()
        }
    }

    private func stateBadge(_ tunnel: Tunnel) -> some View {
        let (text, color): (String, Color) = {
            guard let stats = tunnel.stats else {
                return (tunnel.statsAvailable ? L("读取中") : L("状态未知"), .secondary)
            }
            return (stats.state.title, stats.state.isFailure ? .orange
                    : (stats.state == .active ? .green : .secondary))
        }()
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption).foregroundStyle(color)
        }
        .accessibilityIdentifier("tunnel-state-\(tunnel.id.uuidString)")
    }

    /// Port, connections and traffic, or an explicit "unknown" — never a zero
    /// standing in for "this daemon cannot tell".
    private func statsRow(_ tunnel: Tunnel) -> some View {
        HStack(spacing: 12) {
            Label(tunnel.bindingSummary, systemImage: tunnel.listeningPort == nil ? "circle.dashed" : "dot.radiowaves.left.and.right")
                .font(.caption)
                .foregroundStyle(tunnel.listeningPort == nil ? .secondary : .primary)
                .accessibilityIdentifier("tunnel-binding-\(tunnel.id.uuidString)")
            if let connections = tunnel.connections {
                Text(L("连接 \(connections.formatted())")).font(.caption).foregroundStyle(.secondary)
                    .help(L("累计接受的连接数，停止后保留"))
                    .accessibilityIdentifier("tunnel-connections-\(tunnel.id.uuidString)")
            }
            if let tx = tunnel.bytesTx, let rx = tunnel.bytesRx {
                Text("↑ \(bytes(tx))  ↓ \(bytes(rx))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .help(L("↑ 客户端→目标  ↓ 目标→客户端，均为累计值"))
                    .accessibilityIdentifier("tunnel-bytes-\(tunnel.id.uuidString)")
            }
            if tunnel.stats == nil && tunnel.statsAvailable {
                Text(L("统计尚未返回")).font(.caption2).foregroundStyle(.tertiary)
            } else if !tunnel.statsAvailable {
                Text(L("统计不可用")).font(.caption2).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("tunnel-stats-unknown-\(tunnel.id.uuidString)")
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func paletteControls(_ tunnel: Tunnel, target: RemotePaletteTunnelTarget, busy: Bool) -> some View {
        let stillCurrent = target.scope.matches(workspace) && !store.uncertain
            && store.rules.filter { $0.id == tunnel.id } == [tunnel.rule]
        switch target.operation {
        case .control:
            Button(tunnel.isRunning ? L("停止") : L("启动")) {
                guard target.scope.matches(workspace), !store.uncertain,
                      store.rules.filter({ $0.id == tunnel.id }) == [tunnel.rule] else { return }
                store.setRunning(tunnel.id, !tunnel.isRunning)
            }
            .disabled(!stillCurrent || !tunnel.canToggle || busy || !canManage ||
                      !workspace.supportsShared("forwards.control"))
            .accessibilityIdentifier("remote-mcp-tunnel-control-\(tunnel.id.uuidString)")
        case .remove:
            Button(L("删除…"), role: .destructive) { deletion = tunnel }
                .disabled(!stillCurrent || busy || !canManage)
                .accessibilityIdentifier("remote-mcp-tunnel-remove-\(tunnel.id.uuidString)")
        }
    }

    @ViewBuilder private func controls(_ tunnel: Tunnel, busy: Bool) -> some View {
        HStack(spacing: 6) {
            if tunnel.isRunning {
                Button(L("停止")) { store.setRunning(tunnel.id, false) }
                    .accessibilityIdentifier("tunnel-stop-\(tunnel.id.uuidString)")
            } else {
                Button(L("启动")) { store.setRunning(tunnel.id, true) }
                    .accessibilityIdentifier("tunnel-start-\(tunnel.id.uuidString)")
            }
            Menu {
                Button(L("编辑…")) { editor = TunnelEditorDraft(tunnel: tunnel) }
                    .accessibilityIdentifier("tunnel-edit-\(tunnel.id.uuidString)")
                Button(L("复制为新隧道…")) { editor = TunnelEditorDraft(copying: tunnel) }
                    .accessibilityIdentifier("tunnel-copy-\(tunnel.id.uuidString)")
                Divider()
                Button(L("删除…"), role: .destructive) { deletion = tunnel }
                    .accessibilityIdentifier("tunnel-delete-\(tunnel.id.uuidString)")
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(L("更多隧道操作"))
            .accessibilityIdentifier("tunnel-more-\(tunnel.id.uuidString)")
        }
        .buttonStyle(.borderless).font(.caption)
        .disabled(busy || !canManage)
    }

    private func describe(_ tunnel: Tunnel) -> String {
        let rule = tunnel.rule
        let via = rule.via.map { L(" · 经 \($0)") } ?? ""
        return "\(rule.direction.title) · \(rule.host)\(via)\n"
            + "\(rule.direction == .local ? L("本机") : L("远端")) :\(rule.bindPort == 0 ? L("自动") : String(rule.bindPort))"
            + " → \(rule.targetHost):\(rule.targetPort)"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }
}

struct RemotePaletteTunnelTarget {
    let operation: RemotePaletteRequest.TunnelAction
    let rule: ForwardRule?
    let scope: RemotePaletteScope
}

/// What the editor is editing: a new rule, an existing rule, or a copy of one.
struct TunnelEditorDraft: Identifiable {
    let id = UUID()
    /// The rule being replaced, when editing. `nil` for a new rule or a copy.
    var replacing: UUID?
    var host: String
    var direction: ForwardRule.Direction
    var bindPort: String
    var targetHost: String
    var targetPort: String
    var via: String

    var isEditing: Bool { replacing != nil }

    init(host: String) {
        replacing = nil
        self.host = host
        direction = .local
        bindPort = "0"
        targetHost = "127.0.0.1"
        targetPort = ""
        via = ""
    }

    init(tunnel: Tunnel) {
        replacing = tunnel.id
        host = tunnel.rule.host
        direction = tunnel.rule.direction
        bindPort = String(tunnel.rule.bindPort)
        targetHost = tunnel.rule.targetHost
        targetPort = String(tunnel.rule.targetPort)
        via = tunnel.rule.via ?? ""
    }

    init(copying tunnel: Tunnel) {
        replacing = nil
        host = tunnel.rule.host
        direction = tunnel.rule.direction
        bindPort = String(tunnel.rule.bindPort)
        targetHost = tunnel.rule.targetHost
        targetPort = String(tunnel.rule.targetPort)
        via = tunnel.rule.via ?? ""
    }

    var request: ForwardAddRequest? {
        let bind = bindPort.trimmingCharacters(in: .whitespaces)
        guard let target = Int(targetPort.trimmingCharacters(in: .whitespaces)) else { return nil }
        let binding = bind.isEmpty ? 0 : Int(bind)
        guard let binding else { return nil }
        return ForwardAddRequest(host: host, direction: direction, bindPort: binding,
                                 targetHost: targetHost.trimmingCharacters(in: .whitespaces),
                                 targetPort: target)
    }
}
