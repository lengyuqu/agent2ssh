import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AuditView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    /// A one-shot request to look up related records by host and source.
    var prefill: AuditPrefill?
    var consumePrefill: () -> Void = {}
    var relatedQuery: Binding<AuditRelatedQuery>?
    /// Leaves the audit page for the terminal, optionally on a specific pane.
    /// Owned by the window: the page cannot un-hide itself, and removing the
    /// visibility guard instead would deliver text into a pane nobody is looking
    /// at.
    var goToTerminal: (() -> Void)?
    var exportOnly = false
    @State private var draft = AuditQuery()
    @State private var localFilters = AuditLocalFilters()
    @State private var identifierFilter = AuditIdentifierFilter()
    @State private var localRelatedQuery = AuditRelatedQuery()
    @State private var relatedNotice: String?
    @State private var display = AuditDisplay()
    @State private var sort = AuditSort()
    @State private var startEnabled = false
    @State private var endEnabled = false
    @State private var start = Calendar.current.date(byAdding: .day, value: -1, to: .now) ?? .now
    @State private var end = Date.now
    @State private var dateMenu = false
    /// Multi-selection is keyed by record ID, never by row index.
    @State private var selection = Set<String>()
    @State private var detailID: String?
    /// Charts are collapsed by default so the list keeps the space it had.
    @State private var chartsExpanded = false
    @State private var copyNotice: String?
    @State private var bulkNotice: String?
    @State private var columns = AuditColumns()
    @State private var exporter = AuditExportController()
    /// The insertion the user has confirmed and which is waiting for the terminal
    /// page to be on screen. Frozen: the pane, its identity and the exact text.
    @State private var pendingInsertion: AuditInsertion?
    @State private var pendingQuickTerminal: QuickTerminalPlan?

    /// A confirmed insertion, frozen at the moment the user agreed.
    ///
    /// The pane object is the identity, not the host: two panes on one host are
    /// two different targets, and a pane that reconnected is a new session.
    struct AuditInsertion: Identifiable, Equatable {
        let id = UUID()
        let paneId: UUID
        let paneTitle: String
        let host: String
        let command: String
        let entryId: String
    }

    var body: some View {
        // Use the proposed viewport, not the minimum width requested by
        // the currently visible columns. The latter can prevent folding.
        GeometryReader { viewport in
            content(width: viewport.size.width)
        }
    }

    private func content(width contentWidth: CGFloat) -> some View {
        let review = workspace.review
        let scope = relation.scope
        let sample = relatedScopeExpired ? [] : review.audit.filter {
            (scope?.matches($0) ?? true) && identifierFilter.matches($0)
        }
        let filtered = sample.filter { localFilters.matches($0) }
        // The daemon already returns its newest-first order, including ties.
        let matches = sort == AuditSort() ? filtered : sort.sorted(filtered)
        let rows = Array(matches.prefix(display.limit))
        let narrow = AuditColumns.isNarrow(width: contentWidth > 0 ? contentWidth : nil)
        let renderedColumns = columns.rendered(width: contentWidth > 0 ? contentWidth : nil)
        return VStack(alignment: .leading, spacing: 0) {
            filters.disabled(relatedScopeExpired)
            if scope != nil || relatedNotice != nil {
                Divider()
                relatedScopeBar
            }
            if !relatedScopeExpired {
                Divider()
                actionsBar(rows: rows, matches: matches, width: contentWidth)
                Divider()
                statusBar(shown: rows.count, matched: matches.count)
                if chartsExpanded, let query = review.auditSampleQuery {
                    statistics(query, rows: sample)
                } else {
                    foldedCharts
                }
            }
            if rows.isEmpty {
                emptyState
            } else if renderedColumns.isEmpty {
                ContentUnavailableView(L("没有可见列。可在「列」中启用或恢复默认。"),
                                       systemImage: "columns")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columnHeader(renderedColumns, narrow: narrow)
                List(rows, selection: selectionBinding(rows)) { entry in
                    auditRow(entry, columns: renderedColumns, narrow: narrow)
                }
                .listStyle(.inset).accessibilityIdentifier("audit-list")
                .onChange(of: selection) { old, new in
                    if new.isEmpty {
                        detailID = nil
                    } else if new.count == 1 {
                        detailID = new.first
                    } else if let current = detailID, !new.contains(current) {
                        let added = new.subtracting(old)
                        detailID = matches.first(where: { added.contains($0.id) })?.id
                            ?? matches.first(where: { new.contains($0.id) })?.id
                    }
                }
                if matches.count > rows.count {
                    Button(L("显示更多（还有 \(matches.count - rows.count) 条）")) { display.loadMore() }
                        .buttonStyle(.borderless)
                        .padding(8)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("audit-load-more")
                }
                if !exportOnly, let entry = detailEntry(matches) {
                    Divider()
                    if let plan = pendingQuickTerminal {
                        quickTerminalConfirm(plan)
                    } else if let insertion = pendingInsertion {
                        insertionConfirm(insertion)
                    }
                    detail(entry)
                }
            }
        }
        .background(.background)
        .onAppear {
            if let previous = relation.takeSavedView(binding: auditServiceBinding, applied: review.auditQuery) {
                localFilters = previous.filters
                identifierFilter = previous.identifier
                setDraft(previous.draft)
            } else {
                setDraft(review.auditQuery)
            }
            if !applyPrefillIfNeeded(), relation.scope == nil, review.auditTime == nil, !review.auditLoading {
                workspace.queryAudit(review.auditQuery)
            }
        }
        .onChange(of: prefill?.id) { _, _ in _ = applyPrefillIfNeeded() }
        .onChange(of: detailID) { _, _ in
            pendingInsertion = nil
            pendingQuickTerminal = nil
            copyNotice = nil
        }
        .onChange(of: matches.map(\.id)) { _, _ in pruneSelection(matches) }
        .onChange(of: localFilters) { _, _ in
            sampleFiltersChanged()
        }
        .onChange(of: identifierFilter) { _, _ in sampleFiltersChanged() }
        .onChange(of: auditServiceBinding) { _, _ in
            exporter.cancelPending(reason: .daemonChanged)
            workspace.auditMaintenance.cancel()
            localFilters = .init()
            identifierFilter = .init()
            resetSelection()
        }
        .sheet(item: Binding(get: { workspace.auditMaintenance.plan },
                             set: { if $0 == nil { workspace.auditMaintenance.cancel() } })) { plan in
            AuditMaintenanceConfirmation(plan: plan, confirm: {
                Task {
                    await workspace.auditMaintenance.confirm(plan.id, apply: workspace.confirmAuditMaintenance)
                }
            }, cancel: workspace.auditMaintenance.cancel)
        }
        .onChange(of: review.auditQuery) { _, _ in
            display.reset()
            resetSelection()
            exporter.cancelPending(reason: .superseded)
        }
        .onDisappear {
            if relatedQuery != nil, !relatedScopeExpired {
                relation.remember(querySnapshot, binding: auditServiceBinding)
            }
            exporter.cancelPending(reason: .cancelled)
            workspace.auditMaintenance.cancel()
        }
    }

    // MARK: - Status, selection and export

    private var relation: AuditRelatedQuery {
        get { relatedQuery?.wrappedValue ?? localRelatedQuery }
        nonmutating set {
            if let relatedQuery {
                relatedQuery.wrappedValue = newValue
            } else {
                localRelatedQuery = newValue
            }
        }
    }

    private var auditServiceBinding: AuditRelatedQuery.ServiceBinding {
        .init(service: workspace.remoteServiceName, instance: workspace.instanceToken,
              revision: workspace.hostRevision)
    }

    private var relatedScopeExpired: Bool {
        guard let scope = relation.scope else { return false }
        return !scope.isCurrent(binding: auditServiceBinding, applied: workspace.review.auditQuery)
    }

    private var relatedScopeBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let scope = relation.scope {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    let service = scope.binding.service ?? L("本机服务")
                    Text(L("关联筛选 · 服务：\(service) · 主机：\(scope.host)"))
                        .fontWeight(.semibold)
                    Spacer()
                    Button(scope.binding == auditServiceBinding ? L("退出关联筛选并恢复查询") : L("退出关联筛选"),
                           action: exitRelatedQuery)
                        .buttonStyle(.borderless)
                        .disabled(!workspace.isPresentedService)
                        .accessibilityIdentifier("audit-related-exit")
                }
                if !relatedScopeExpired {
                    if let origin = scope.origin {
                        HStack(spacing: 5) {
                            Text(origin.kind == .approval ? L("原审批请求") : L("原后台任务"))
                            Text(origin.id).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled).help(origin.id)
                                .accessibilityIdentifier("audit-related-origin")
                            AgentReferenceButton(reference: origin, identifier: "audit-related-copy-origin")
                        }
                    }
                    let source = scope.source.map { L("来源：\($0)") } ?? L("未限定来源")
                    Text(L("\(source) · 这些条件可能匹配多条记录。"))
                        .foregroundStyle(.secondary)
                }
            }
            if let relatedNotice {
                Text(relatedNotice).foregroundStyle(.orange)
                    .accessibilityIdentifier("audit-related-notice")
            }
        }
        .font(.caption).padding(.horizontal, 10).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-related-scope")
    }

    private var pendingQuery: AuditQuery {
        var query = draft
        query.since = startEnabled ? start : nil
        query.until = endEnabled ? end : nil
        return query
    }

    private var hasUnsubmittedDraft: Bool {
        pendingQuery != workspace.review.auditQuery
    }

    private var emptyState: some View {
        let review = workspace.review
        let title: String
        let icon: String
        if relatedScopeExpired {
            title = L("关联筛选已失效")
            icon = "exclamationmark.triangle"
        } else if review.auditLoading {
            title = L("正在查询…")
            icon = "clock"
        } else if review.auditError != nil {
            title = L("审计查询失败")
            icon = "exclamationmark.triangle"
        } else if review.auditSampleQuery == nil {
            title = workspace.available ? L("尚未载入审计记录") : L("daemon 离线，暂无审计快照")
            icon = "doc.text.magnifyingglass"
        } else if !identifierFilter.isEmpty {
            title = L("当前样本和筛选条件下找不到此标识")
            icon = "doc.text.magnifyingglass"
        } else if review.audit.isEmpty {
            title = L("此时间范围和服务端条件下没有记录")
            icon = "doc.text.magnifyingglass"
        } else if relation.scope != nil, localFilters.isEmpty {
            title = L("当前样本中没有匹配的关联记录")
            icon = "doc.text.magnifyingglass"
        } else {
            title = L("没有符合本地筛选的记录")
            icon = "line.3.horizontal.decrease.circle"
        }
        return ContentUnavailableView(title, systemImage: icon)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("audit-result-state")
    }

    private func statusBar(shown: Int, matched: Int) -> some View {
        let review = workspace.review
        return HStack(spacing: 8) {
            if review.auditLoading {
                ProgressView().controlSize(.small)
                Text(L("正在查询…"))
            } else if let failure = review.auditError {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !workspace.available, review.auditSampleQuery != nil {
                Text(L("daemon 离线，显示上次查询结果"))
            }
            if review.auditSampleQuery != nil {
                Text(L("已载入 \(review.audit.count) / \(AuditQuery.limit) · 匹配 \(matched) · 显示 \(shown)"))
                if review.auditReachedLimit {
                    Text(L("已达样本上限，可能有更早的匹配项。"))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("audit-cap-note")
                }
            }
            Spacer(minLength: 4)
            if let time = review.auditTime { Text(time.formatted(date: .omitted, time: .standard)) }
        }
        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-status")
    }

    private var columnsMenu: some View {
        Menu {
            ForEach(AuditColumn.allCases) { column in
                Button {
                    columns.toggle(column)
                } label: {
                    if columns.visible.contains(column) {
                        Label(column.title, systemImage: "checkmark")
                    } else {
                        Text(column.title)
                    }
                }
                .accessibilityIdentifier("audit-column-\(column.rawValue)")
            }
            Divider()
            Button(L("恢复默认列")) { columns.restoreDefaults() }
                .disabled(columns.isDefault)
                .accessibilityIdentifier("audit-columns-reset")
        } label: {
            Label(L("列"), systemImage: "columns")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("audit-columns-menu")
    }

    private func actionsBar(rows: [AuditEntry], matches: [AuditEntry], width contentWidth: CGFloat) -> some View {
        let selected = AuditSelection.selectedRows(matches, resultFilter: "", ids: selection)
        let allSelected = AuditSelection.allSelected(rows, resultFilter: "", ids: selection)
        let hiddenCount = selected.count - rows.lazy.filter { selection.contains($0.id) }.count
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                columnsMenu
                Button(allSelected ? L("取消选择当前可见") : L("全选当前可见")) {
                    AuditSelection.toggleAll(&selection, rows: rows, resultFilter: "")
                    if selection.isEmpty {
                        detailID = nil
                    } else if selection.count == 1 {
                        detailID = selection.first
                    } else if let current = detailID, selection.contains(current) {
                        // Keep the single-record detail the user was reading.
                    } else {
                        detailID = rows.first(where: { selection.contains($0.id) })?.id
                    }
                }
                .disabled(rows.isEmpty)
                .accessibilityIdentifier("audit-select-all")
                Button(L("复制所选 JSON")) { copySelectedJSON(matches) }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("audit-copy-selected")
                exportMenu(rows: rows, matches: matches, selected: selected)
                if !exportOnly { AuditMaintenanceMenu(workspace: workspace) }
                if exporter.busy {
                    ProgressView().controlSize(.small)
                    Text(L("正在导出…")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audit-export-busy")
                }
                Spacer(minLength: 4)
                if !selected.isEmpty {
                    Button(L("清除全部选择")) { resetSelection() }
                        .accessibilityIdentifier("audit-clear-selection")
                }
                Text(L("已选 \(selected.count) 条"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-selection-summary")
            }
            .buttonStyle(.borderless).font(.caption)
            if hiddenCount > 0 {
                Text(L("另有 \(hiddenCount) 条已选记录未显示，复制或导出所选时也会包含。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-selection-hidden")
            }
            let query = workspace.review.auditSampleQuery ?? workspace.review.auditQuery
            Text(L("已应用的服务端条件：\(AuditAppliedScope.summary(query))"))
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("audit-applied-scope")
            if hasUnsubmittedDraft {
                Text(L("筛选草稿尚未提交：查询与导出只使用已应用条件。"))
                    .font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier("audit-draft-note")
            }
            if !localFilters.isEmpty {
                HStack {
                    Text(L("本地样本筛选：\(localFilters.summary)"))
                        .accessibilityIdentifier("audit-result-filter-note")
                    Button(L("清除本地筛选")) { localFilters = .init() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("audit-clear-local-filters")
                }
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("audit-local-scope")
            }
            identifierControls
            Text(exportSummary(matched: matches.count, shown: rows.count, selected: selected.count))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("audit-export-scope")
            if let folded = narrowFoldedNote(width: contentWidth) {
                Text(folded)
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-narrow-columns")
            }
            if workspace.auditMaintenance.busy {
                ProgressView(L("正在处理审计…")).controlSize(.small)
                    .accessibilityIdentifier("audit-maintenance-busy")
            }
            if let notice = workspace.auditMaintenance.notice {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(workspace.auditMaintenance.failed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("audit-maintenance-notice")
            }
            if let notice = exporter.notice {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(exporter.lastFailure == nil ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("audit-export-notice")
            }
            if let bulkNotice {
                Text(bulkNotice)
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("audit-bulk-notice")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var identifierControls: some View {
        HStack(spacing: 8) {
            Picker(L("标识类型"), selection: $identifierFilter.field) {
                ForEach(AuditIdentifierFilter.Field.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("audit-identifier-kind")
            TextField(L("在已载入样本中按完整标识定位"), text: $identifierFilter.text)
                .accessibilityIdentifier("audit-identifier-search")
            Button(L("清除标识定位")) { identifierFilter.text = "" }
                .buttonStyle(.borderless)
                .disabled(identifierFilter.isEmpty)
                .accessibilityIdentifier("audit-identifier-clear")
        }
        .font(.caption)
    }

    private func narrowFoldedNote(width contentWidth: CGFloat) -> String? {
        guard contentWidth > 0 else { return nil }
        let folded = columns.foldedByNarrowLayout(width: contentWidth)
        guard !folded.isEmpty else { return nil }
        return L("窄窗已自动收起列：\(folded.map(\.title).joined(separator: "、"))（列偏好未改变）")
    }

    private func exportSummary(matched: Int, shown: Int, selected: Int) -> String {
        let scopes = L("导出：全部匹配样本 \(matched) 条 · 表格已显示 \(shown) 条 · 所选 \(selected) 条。沿用审计写入时的脱敏。")
        return hasSampleFilters ? scopes + L("本地筛选生效，服务端导出已禁用。") : scopes
    }

    private var hasSampleFilters: Bool {
        !localFilters.isEmpty || !identifierFilter.isEmpty || relation.scope != nil
    }

    private var serverExportAllowed: Bool {
        AuditExportPolicy.serverAllowed(filters: localFilters, online: workspace.available,
                                        loaded: workspace.review.auditSampleQuery != nil)
            && !hasSampleFilters && !workspace.review.auditLoading && !exporter.busy
    }

    private func exportMenu(rows: [AuditEntry], matches: [AuditEntry], selected: [AuditEntry]) -> some View {
        Menu {
            Section(L("服务端重新查询已应用条件（上限 \(AuditQuery.limit) 条）")) {
                if hasSampleFilters {
                    Text(L("本地筛选生效，请导出匹配样本。"))
                }
                exportButtons(.server, rows: [], enabled: serverExportAllowed, id: "server")
            }
            Section(L("按本地筛选与表格排序导出")) {
                exportButtons(.localSample, rows: matches, id: "sample")
                exportButtons(.localVisible, rows: rows, id: "local")
                exportButtons(.localSelected, rows: selected, id: "selected")
            }
        } label: {
            Label(L("导出…"), systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("audit-export-menu")
    }

    private func exportButtons(_ scope: AuditExportScope, rows: [AuditEntry], enabled: Bool? = nil, id: String) -> some View {
        ForEach(AuditExportFormat.allCases) { format in
            let label = scope == .server ? scope.label : L("\(scope.label)（\(rows.count) 条）")
            Button(L("导出 \(label) · \(format.title)…")) {
                startExport(scope: scope, format: format, rows: rows)
            }
            .disabled(!(enabled ?? AuditExportPolicy.localAllowed(count: rows.count, busy: exporter.busy)))
            .accessibilityIdentifier("audit-export-\(id)-\(format.rawValue)")
        }
    }

    private func startExport(scope: AuditExportScope, format: AuditExportFormat, rows: [AuditEntry]) {
        guard !relatedScopeExpired, let query = workspace.review.auditSampleQuery,
              scope == .server ? serverExportAllowed : AuditExportPolicy.localAllowed(count: rows.count, busy: exporter.busy)
        else { return }
        let snapshot = AuditExportSnapshot(scope: scope, query: query, format: format,
                                           reachedLimit: workspace.review.auditReachedLimit)
        let workspaceRef = workspace
        var message = AuditExport.scopeLabel(scope, query: query)
        if scope != .server {
            message += L(" · \(rows.count) 条 · 服务端条件 \(AuditAppliedScope.summary(query))")
            if !localFilters.isEmpty { message += L(" · 本地筛选 \(localFilters.summary)") }
            if !identifierFilter.isEmpty {
                message += L(" · \(identifierFilter.field.title)：\(identifierFilter.text)")
            }
        }
        message += L(" · \(format.title) · 沿用审计写入时的脱敏。")
        if snapshot.reachedLimit { message += L("已达样本上限，可能有更早的匹配项。") }
        let save: @MainActor (String, AuditExportFormat) -> URL? = { suggested, fmt in
            let panel = NSSavePanel()
            panel.title = L("导出审计记录")
            panel.message = message
            panel.allowedContentTypes = [Self.utType(for: fmt)]
            panel.nameFieldStringValue = suggested
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            return panel.runModal() == .OK ? panel.url : nil
        }
        exporter.start(snapshot: snapshot, rows: rows, rawByID: workspace.review.auditRaw,
                       instanceToken: workspace.instanceToken,
                       currentInstance: { workspaceRef.instanceToken }, savePanel: save,
                       fetchServer: { query, fmt in try await workspaceRef.exportAudit(query, format: fmt) })
    }

    private static func utType(for format: AuditExportFormat) -> UTType {
        switch format {
        case .jsonl: return UTType(filenameExtension: "jsonl") ?? .json
        case .csv: return .commaSeparatedText
        }
    }

    private func copySelectedJSON(_ rows: [AuditEntry]) {
        let targets = AuditSelection.selectedRows(rows, resultFilter: "", ids: selection)
        guard let text = AuditSelection.copyJSON(rows: rows, resultFilter: "",
                                                 ids: selection,
                                                 rawByID: workspace.review.auditRaw) else {
            bulkNotice = L("没有可复制的所选记录。")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        bulkNotice = L("已复制所选 \(targets.count) 条记录（JSON，按显示顺序），未执行任何命令。")
    }

    private func selectionBinding(_ rows: [AuditEntry]) -> Binding<Set<String>> {
        let visibleIDs = Set(rows.map(\.id))
        return Binding(get: { selection.intersection(visibleIDs) },
                       set: { selection = selection.subtracting(visibleIDs).union($0.intersection(visibleIDs)) })
    }

    private func detailEntry(_ rows: [AuditEntry]) -> AuditEntry? {
        if let detailID, selection.contains(detailID),
           let entry = rows.first(where: { $0.id == detailID }) {
            return entry
        }
        return rows.first(where: { selection.contains($0.id) })
    }

    private func pruneSelection(_ rows: [AuditEntry]) {
        let pruned = AuditSelection.prune(selection, rows: rows, resultFilter: "")
        if pruned != selection { selection = pruned }
        if let detailID, !pruned.contains(detailID) {
            self.detailID = pruned.count == 1 ? pruned.first : nil
        }
    }

    private func columnHeader(_ columns: [AuditColumn], narrow: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(columns) { column in
                Button { sort.toggle(column) } label: {
                    HStack(spacing: 2) {
                        Text(column.title).lineLimit(1)
                        if sort.column == column {
                            Image(systemName: sort.ascending ? "chevron.up" : "chevron.down")
                        }
                    }
                    .frame(width: column.width(narrow: narrow), alignment: .leading)
                    .frame(maxWidth: column.prefersFlexibleWidth ? .infinity : nil, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(L("按\(column.title)排序"))
                .accessibilityValue(sort.column == column ? (sort.ascending ? L("升序") : L("降序")) : "")
                .accessibilityIdentifier("audit-sort-\(column.rawValue)")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(.quaternary.opacity(0.35))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-column-header")
    }

    private func auditRow(_ entry: AuditEntry, columns: [AuditColumn], narrow: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(columns) { column in
                columnCell(column, entry: entry)
                    .frame(width: column.width(narrow: narrow), alignment: .leading)
                    .frame(maxWidth: column.prefersFlexibleWidth ? .infinity : nil, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 3)
        .tag(entry.id)
        .accessibilityIdentifier("audit-entry-\(entry.id)")
    }

    @ViewBuilder private func columnCell(_ column: AuditColumn, entry: AuditEntry) -> some View {
        switch column {
        case .host:
            Text(entry.host).font(.caption.weight(.medium)).lineLimit(1)
        case .source:
            Text(entry.source ?? "—").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .time:
            Text(entry.auditDate?.formatted(date: .abbreviated, time: .shortened) ?? entry.ts)
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .command:
            Text(entry.command).font(.system(.callout, design: .monospaced)).lineLimit(2)
        case .decision:
            Text(entry.decision.map(ReviewLabels.decision) ?? "—")
                .font(.caption2).lineLimit(1)
        case .result:
            Text(ReviewLabels.outcome(entry.result)).font(.caption2).lineLimit(1)
        case .exitCode:
            Text(entry.executionExitCode.map(String.init) ?? "—")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .risk:
            Text(ReviewLabels.risk(entry.riskLevel))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .duration:
            Text("\(entry.durationMs.formatted()) ms")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .changeID:
            Text(entry.changeId ?? "—")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .reason:
            Text(entry.reason ?? "—")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        case .id:
            Text(entry.id)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .help(entry.id)
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField(L("搜索审计"), text: $draft.search).accessibilityIdentifier("audit-search")
                TextField(L("主机别名"), text: $draft.host).accessibilityIdentifier("audit-host")
                    .disabled(relation.scope != nil)
                TextField(L("来源"), text: $draft.agent).accessibilityIdentifier("audit-source")
                    .disabled(relation.scope != nil)
            }
            .onSubmit(query)
            HStack(spacing: 8) {
                Picker(L("决策"), selection: $draft.decision) {
                    Text(L("全部")).tag("")
                    ForEach(ReviewLabels.auditDecisions, id: \.self) { Text(ReviewLabels.decision($0)).tag($0) }
                }.accessibilityIdentifier("audit-decision-filter")
                Picker(L("结果"), selection: $localFilters.result) {
                    Text(L("全部")).tag("")
                    ForEach(ReviewLabels.auditResults, id: \.self) { Text(ReviewLabels.outcome($0)).tag($0) }
                }.accessibilityIdentifier("audit-result-filter")
                Picker(L("风险"), selection: $localFilters.risk) {
                    Text(L("全部")).tag("")
                    ForEach(AuditLocalFilters.riskLevels, id: \.self) { Text(ReviewLabels.risk($0)).tag($0) }
                }.accessibilityIdentifier("audit-risk-filter")
                Spacer(minLength: 3)
            }
            HStack(spacing: 8) {
                rangePicker(id: "audit-range")
                Button(startEnabled || endEnabled ? L("已设时间") : L("时间")) { dateMenu.toggle() }
                    .accessibilityIdentifier("audit-time-filter")
                    .popover(isPresented: $dateMenu) {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle(L("限定起始时间"), isOn: $startEnabled)
                            if startEnabled { DatePicker(L("起始时间"), selection: $start) }
                            Toggle(L("限定结束时间"), isOn: $endEnabled)
                            if endEnabled { DatePicker(L("结束时间"), selection: $end) }
                            Button(L("完成")) { dateMenu = false }
                        }.padding(16)
                    }
                Spacer(minLength: 3)
                Button(L("清除筛选")) { clearFilters() }
                    .accessibilityIdentifier("audit-clear-filters")
                Button(L("查询"), action: query).buttonStyle(.borderedProminent)
                    .disabled(!workspace.available || !pendingQuery.valid)
                    .accessibilityIdentifier("audit-query")
            }
            if !pendingQuery.valid {
                Text(L("起始时间须在结束时间之前，查询范围最长 30 天。"))
                    .font(.caption).foregroundStyle(.orange)
            }
        }.padding(10)
    }

    private func rangePicker(id: String) -> some View {
        Picker(L("审计范围"), selection: Binding<AuditStatistics.Range?>(get: {
            let current = workspace.review.auditQuery
            return current.hasCustomDates ? nil : current.range
        }, set: { range in
            guard !relatedScopeExpired, let range else { return }
            var requested = workspace.review.auditQuery
            requested.range = range
            requested.since = nil
            requested.until = nil
            // Keep unfinished text edits. Range applies immediately to the
            // current query, independently of the draft fields.
            draft.range = range
            startEnabled = false
            endEnabled = false
            submit(requested)
        })) {
            ForEach(AuditStatistics.Range.allCases) { Text($0.title).tag(Optional($0)) }
            if workspace.review.auditQuery.hasCustomDates {
                Text(L("自定义日期")).tag(nil as AuditStatistics.Range?)
            }
        }
        .pickerStyle(.segmented).labelsHidden().font(.caption).fixedSize()
        .disabled(!workspace.available)
        .accessibilityIdentifier(id)
    }

    private func setDraft(_ query: AuditQuery) {
        draft = query
        startEnabled = query.since != nil
        endEnabled = query.until != nil
        start = query.since ?? Date.now.addingTimeInterval(-AuditStatistics.Range.day.seconds)
        end = query.until ?? .now
    }

    private var querySnapshot: AuditRelatedQuery.Snapshot {
        .init(applied: workspace.review.auditQuery, draft: pendingQuery,
              filters: localFilters, identifier: identifierFilter)
    }

    @discardableResult
    private func applyPrefillIfNeeded() -> Bool {
        guard let prefill, relation.scope?.prefillID != prefill.id else { return false }
        guard workspace.isPresentedService, prefill.isCurrent(in: workspace), !prefill.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            consumePrefill()
            relatedNotice = L("无法应用关联筛选。请返回原记录重新打开。")
            return true
        }
        let query = relation.start(prefill, binding: auditServiceBinding, previous: querySnapshot)
        relatedNotice = nil
        localFilters = .init()
        identifierFilter = .init()
        setDraft(query)
        consumePrefill()
        submit(query)
        return true
    }

    private func exitRelatedQuery() {
        guard workspace.isPresentedService, let restoration = relation.exit(binding: auditServiceBinding) else { return }
        let restored: AuditRelatedQuery.Snapshot
        switch restoration {
        case .previous(let snapshot):
            restored = snapshot
            relatedNotice = nil
        case .expiredDates(let snapshot):
            restored = snapshot
            relatedNotice = L("此前的日期范围已失效，已用默认时间范围恢复其余条件。")
        case .expiredBinding:
            restored = .init()
            relatedNotice = L("服务已变化，已打开当前服务的默认审计查询。")
        }
        submit(restored.applied)
        setDraft(restored.draft)
        localFilters = restored.filters
        identifierFilter = restored.identifier
    }

    private func clearFilters() {
        guard !relatedScopeExpired else { return }
        localFilters = .init()
        identifierFilter = .init()
        setDraft(relation.scope?.pin(AuditQuery()) ?? AuditQuery())
        query()
    }

    private func resetSelection() {
        selection.removeAll()
        detailID = nil
        pendingInsertion = nil
        pendingQuickTerminal = nil
        copyNotice = nil
        bulkNotice = nil
    }

    private func sampleFiltersChanged() {
        display.reset()
        bulkNotice = nil
        pendingInsertion = nil
        pendingQuickTerminal = nil
        exporter.cancelPending(reason: .superseded)
    }

    private func query() {
        let requested = pendingQuery
        guard !relatedScopeExpired, requested.valid else { return }
        relatedNotice = nil
        draft = requested
        submit(requested)
    }

    private func submit(_ requested: AuditQuery) {
        localFilters.replaceServerScope(from: workspace.review.auditQuery, to: requested)
        resetSelection()
        display.reset()
        exporter.cancelPending(reason: .superseded)
        workspace.queryAudit(requested)
    }

    private var pageSizePicker: some View {
        Picker(L("每批显示"), selection: Binding(get: { display.size }, set: { display.setSize($0) })) {
            ForEach(AuditDisplay.sizes, id: \.self) { Text($0.formatted()).tag($0) }
        }
        .fixedSize().font(.caption)
        .accessibilityIdentifier("audit-page-size")
    }

    // MARK: - Statistics

    private var foldedCharts: some View {
        HStack(spacing: 8) {
            Button {
                chartsExpanded = true
            } label: {
                Label(L("统计图表"), systemImage: "chart.bar")
            }
            .buttonStyle(.borderless).font(.caption)
            .disabled(workspace.review.auditSampleQuery == nil)
            .accessibilityIdentifier("audit-charts-open")
            Spacer()
            pageSizePicker
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    private func statistics(_ sample: AuditQuery, rows: [AuditEntry]) -> some View {
        let review = workspace.review
        let stats = AuditStatistics.compute(rows: rows, range: sample.range, limit: AuditQuery.limit,
                                            now: sample.until ?? .now, since: sample.since, filters: localFilters,
                                            loadedCount: review.auditReceivedCount)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("统计")).font(.caption.weight(.semibold))
                rangePicker(id: "audit-chart-range")
                Spacer()
                pageSizePicker
                Button { chartsExpanded = false } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityIdentifier("audit-charts-close")
            }
            Text(stats.sampleNote)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("audit-chart-sample")
            if !localFilters.risk.isEmpty || localFilters.source != nil || localFilters.host != nil {
                Text(L("风险、来源和主机图表各自保留同类选项，趋势与列表应用全部本地筛选。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if stats.isEmpty || stats.matched == 0 {
                Text(stats.isEmpty ? L("没有可统计的记录。") : L("当前筛选没有匹配的趋势记录。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-chart-empty")
            }
            if !stats.isEmpty {
                if !stats.buckets.isEmpty { trendChart(stats) }
                HStack(alignment: .top, spacing: 12) {
                    sliceChart(L("风险等级"), stats.risks, selected: localFilters.risk,
                               label: ReviewLabels.risk, id: "audit-chart-risk") { risk in
                        localFilters.risk = localFilters.risk == risk ? "" : risk
                    }
                    sliceChart(L("请求来源"), stats.sources, selected: localFilters.source,
                               label: AuditLocalFilters.sourceLabel, id: "audit-chart-source") { source in
                        localFilters.source = localFilters.source == source ? nil : source
                    }
                }
                heatChart(stats)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.quinary)
    }

    /// A hand-drawn bar chart: no new dependency, and it scales to any width.
    private func trendChart(_ stats: AuditStatistics) -> some View {
        let peak = max(1, stats.buckets.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text(L("事件量趋势")).font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let width = geometry.size.width
                let slot = stats.buckets.isEmpty ? width : width / CGFloat(stats.buckets.count)
                HStack(alignment: .bottom, spacing: 1) {
                    ForEach(stats.buckets) { bucket in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(bucket.count == 0 ? Color.clear : Color.accentColor.opacity(0.75))
                            .frame(width: max(1, slot - 1),
                                   height: max(2, CGFloat(bucket.count) / CGFloat(peak) * 44))
                            .help(L("\(bucket.start.formatted(date: .abbreviated, time: .shortened)) · \(bucket.count) 条"))
                    }
                }
                .frame(width: width, height: 48, alignment: .bottomLeading)
            }
            .frame(height: 48)
        }
        .accessibilityIdentifier("audit-chart-trend")
    }

    private func sliceChart(_ title: String, _ slices: [AuditStatistics.Slice], selected: String?,
                            label: @escaping (String) -> String, id: String, select: @escaping (String) -> Void) -> some View {
        let peak = max(1, slices.first?.count ?? 1)
        let shown: [AuditStatistics.Slice]
        if let current = slices.dropFirst(5).first(where: { $0.label == selected }) {
            shown = Array(slices.prefix(4)) + [current]
        } else {
            shown = Array(slices.prefix(5))
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            if slices.isEmpty { Text(L("无")).font(.caption2).foregroundStyle(.tertiary) }
            ForEach(shown) { slice in
                let active = selected == slice.label
                Button { select(slice.label) } label: {
                    HStack(spacing: 4) {
                        Text(label(slice.label)).font(.caption2).frame(width: 72, alignment: .leading)
                            .lineLimit(1).truncationMode(.tail)
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.accentColor.opacity(active ? 1 : 0.6))
                                .frame(width: max(2, geometry.size.width * CGFloat(slice.count) / CGFloat(peak)),
                                       height: 9)
                        }
                        .frame(height: 9)
                        Text(slice.count.formatted()).font(.caption2).monospacedDigit()
                    }
                    .padding(2)
                    .background(active ? Color.accentColor.opacity(0.12) : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("\(id)-\(slice.label.isEmpty ? "unknown" : slice.label)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func heatChart(_ stats: AuditStatistics) -> some View {
        let peak = max(1, stats.heat.map(\.count).max() ?? 1)
        let byHost = Dictionary(grouping: stats.heat, by: \.host)
        return VStack(alignment: .leading, spacing: 2) {
            Text(L("主机 × 小时（本机时区）")).font(.caption2).foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 2) {
                        Color.clear.frame(width: 94, height: 12)
                        ForEach(0..<24, id: \.self) { hour in
                            Text(hour.isMultiple(of: 3) ? String(hour) : "")
                                .font(.system(size: 8)).foregroundStyle(.secondary)
                                .frame(width: 12)
                        }
                    }
                    ForEach(stats.hosts.prefix(8), id: \.self) { host in
                        let active = localFilters.host == host
                        let hours = Dictionary(uniqueKeysWithValues: (byHost[host] ?? []).map { ($0.hour, $0.count) })
                        HStack(spacing: 2) {
                            Button { toggleChartHost(host) } label: {
                                Text(host).font(.caption2).frame(width: 94, alignment: .leading)
                                    .lineLimit(1).truncationMode(.tail)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .accessibilityIdentifier("audit-chart-host-\(host)")
                            ForEach(0..<24, id: \.self) { hour in
                                let count = hours[hour, default: 0]
                                let label = L("\(host) \(hour):00 · \(count) 条")
                                Button { toggleChartHost(host) } label: {
                                    Rectangle()
                                        .fill(count == 0
                                              ? Color.secondary.opacity(0.10)
                                              : Color.accentColor.opacity(0.25 + 0.75 * Double(count) / Double(peak)))
                                        .frame(width: 12, height: 12)
                                }
                                .buttonStyle(.plain)
                                .help(label)
                                .accessibilityLabel(label)
                                .accessibilityIdentifier("audit-chart-host-\(host)-hour-\(hour)")
                            }
                        }
                        .background(active ? Color.accentColor.opacity(0.12) : Color.clear)
                    }
                }
            }
            .frame(maxHeight: 90)
        }
        .accessibilityIdentifier("audit-chart-heat")
    }

    private func toggleChartHost(_ host: String) {
        localFilters.host = localFilters.host == host ? nil : host
    }

    // MARK: - Detail actions

    /// Copy only. Copying never runs anything, and it never rewrites the command.
    private func copyCommand(_ entry: AuditEntry) {
        guard let text = AuditReplay.of(entry).copyText else {
            copyNotice = AuditReplay.of(entry).refusal
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copyNotice = L("已复制命令，未执行。")
    }

    /// Ask to insert this record's command into the terminal.
    ///
    /// The audit page cannot deliver anything itself: while it is showing, the
    /// terminal page is hidden (`tabs.displayed == false`), and the delivery
    /// guard that refuses hidden pages is the same guard that stops text landing
    /// in a pane nobody is looking at. Removing it to make this button work would
    /// trade one bug for a worse one. So the flow is:
    ///
    /// 1. refuse records that are not a replayable command;
    /// 2. show the exact text and the exact target, and wait for a confirmation;
    /// 3. freeze the pane's identity;
    /// 4. go back to the terminal page;
    /// 5. deliver through the existing snippet path, which re-checks
    ///    visibility, focus, connection and the input method, and never appends
    ///    a line terminator.
    private func insertIntoTerminal(_ entry: AuditEntry) {
        pendingQuickTerminal = nil
        let replay = AuditReplay.of(entry)
        guard let text = replay.insertableText else {
            copyNotice = replay.refusal
            return
        }
        guard let session = workspace.terminal, session.isAttached else {
            copyNotice = L("没有可用的终端。请先打开一个终端再插入。")
            return
        }
        pendingInsertion = AuditInsertion(paneId: session.id, paneTitle: session.title,
                                         host: session.host, command: text,
                                         entryId: entry.id)
    }

    /// The confirmation for a pending insertion. It names the command and the
    /// target in full, because "insert into the terminal" is not enough to know
    /// which shell receives it.
    private func insertionConfirm(_ insertion: AuditInsertion) -> some View {
        let replay = pendingReplay
        return VStack(alignment: .leading, spacing: 6) {
            Text(L("把这条命令插入终端？")).font(.callout.weight(.semibold))
            Text(L("目标  \(insertion.paneTitle)（\(insertion.host)）"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("audit-insert-target")
            Text(insertion.command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("audit-insert-command")
            if replay?.needsPreview == true {
                Text(L("命令包含 \(replay?.lineBreaks ?? 0) 处换行：插入后每一行都会留在远端输入行，由你自己按回车执行。本次不会自动回车。"))
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("插入后不会自动回车；确认目标无误再按回车执行。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Spacer()
                // Cancel is the default: escape does nothing at all.
                Button(L("取消")) { pendingInsertion = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("audit-insert-cancel")
                Button(L("切回终端并插入")) {
                    let frozen = insertion
                    pendingInsertion = nil
                    deliver(frozen)
                }
                .accessibilityIdentifier("audit-insert-confirm")
            }
        }
        .padding(10)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        // Keep the panel identifier from replacing the target, command and
        // button identifiers in SwiftUI's flattened accessibility tree.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-insert-confirm-panel")
    }

    private var pendingReplay: AuditReplay? {
        guard let insertion = pendingInsertion,
              let entry = workspace.review.audit.first(where: { $0.id == insertion.entryId })
        else { return nil }
        return AuditReplay.of(entry)
    }

    /// Deliver a frozen insertion after switching back to the terminal.
    ///
    /// The confirmed target is frozen into an `AuditInsertionPlan` **before** the
    /// page switch, and every later step compares against that plan. This is the
    /// fix for the retest's second finding: the old code waited a fixed 80 ms and
    /// then called `Workspace.insertSnippet`, which builds its plan from
    /// `tabs.current` — so a user who selected another pane in the meantime had
    /// the already-confirmed insertion re-bound to that pane.
    ///
    /// The wait is bounded and cancellable rather than a sleep: it polls the real
    /// conditions (page shown, pane attached, pane focused, no IME composition)
    /// and gives up with a reason. Nothing is ever delivered to a pane other than
    /// the frozen one.
    private func deliver(_ insertion: AuditInsertion) {
        guard let session = workspace.tabs.sessions.first(where: { $0.id == insertion.paneId }),
              !session.isClosed else {
            copyNotice = L("原来的目标窗格已关闭。已取消插入，没有发送任何内容。")
            return
        }
        guard session.host == insertion.host else {
            copyNotice = L("目标窗格已改为连接「\(session.host)」，与记录中的「\(insertion.host)」不一致。已取消插入。")
            return
        }
        // Freeze first: pane identity, daemon terminal id, instance, and the exact
        // text are captured now and are what the delivery will be judged against.
        let plan = workspace.beginAuditInsertion(pane: session, command: insertion.command,
                                                 entryId: insertion.entryId)
        // Selecting the frozen pane is not a rebind: it is the target the user
        // confirmed. If it is gone from the tab tree the check above caught it.
        workspace.selectTerminal(session)
        goToTerminal?()
        // A bounded, cancellable wait for the *real* conditions. Not a longer
        // sleep: the loop stops as soon as the target is ready, and it aborts with
        // the reason when the target can no longer be the confirmed one.
        Task { @MainActor in
            let ready = await waitForFrozenTarget(plan)
            guard let ready else { return }
            if ready != .ready {
                workspace.cancelAuditInsertion()
                copyNotice = L("插入未完成：\(ready.message)")
                return
            }
            let outcome = workspace.deliverAuditInsertion(plan)
            switch outcome {
            case .inserted:
                copyNotice = L("已插入到「\(insertion.paneTitle)」的输入行，未回车。")
            case .cancelled:
                copyNotice = L("命令包含换行，已停在片段确认框；确认后仍不会自动回车。")
            default:
                copyNotice = L("插入未完成：\(outcome.message)")
            }
        }
    }

    /// The result of waiting for a frozen target to become deliverable.
    enum WaitResult: Equatable {
        case ready
        case invalid(AuditInsertionPlan.Invalidity)

        var message: String {
            switch self {
            case .ready: ""
            case .invalid(let reason): reason.message
            }
        }
    }

    /// Poll until the frozen target is deliverable, or until it cannot be.
    ///
    /// The budget is deliberately short (about 1.5 s) and the poll interval is
    /// short too: the point is to react to the real state, not to outlast a race.
    /// Returns nil when the task was cancelled (the view went away).
    private func waitForFrozenTarget(_ plan: AuditInsertionPlan) async -> WaitResult? {
        let deadline = ContinuousClock.now + .milliseconds(1_500)
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return nil }
            if let invalid = workspace.auditInsertionInvalidity(plan,
                                                               generation: plan.generation) {
                // "Not ready yet" and "no longer valid" are different: a pane that
                // has not attached yet may still attach, but a pane that is gone
                // or superseded never becomes valid again.
                switch invalid {
                case .pageHidden, .notConnected, .notFocused, .composing:
                    break
                default:
                    return .invalid(invalid)
                }
            } else {
                return .ready
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        // Out of budget: report whatever is still wrong rather than sending blind.
        if let invalid = workspace.auditInsertionInvalidity(plan,
                                                           generation: plan.generation) {
            return .invalid(invalid)
        }
        return .ready
    }

    /// Prefill the execution workbench. This never runs: the draft lands in the
    /// window's command field and the user still has to submit it.
    ///
    /// The target is mapped from the record's own host, never inherited from
    /// whatever the workbench happened to have selected. A record whose host
    /// cannot be mapped asks the user to choose.
    ///
    /// The **typed** target is passed through, not its `hostName`: `SingleTarget`
    /// spells `local` as `hostName == nil`, so going through the string form turned
    /// a definite "run this on this machine" into "no target specified" and let the
    /// workbench keep the unrelated SSH host. The mapping's unmapped case is passed
    /// too, so "host was deleted" and "this is a named local environment" stay
    /// distinguishable all the way to the confirmation.
    /// Not private: the button and the regression test must call the *same*
    /// method. An earlier round tested `model.launchPreselect` instead and passed
    /// while this path was broken, so the entry point is deliberately reachable.
    func openInExecution(_ entry: AuditEntry) {
        guard let text = AuditReplay.of(entry).insertableText else {
            copyNotice = AuditReplay.of(entry).refusal
            return
        }
        // The environment catalog is read **before** the mapping so a named
        // environment is only preselected when the daemon still has it. A stale
        // or invalid one refuses with its reason and leaves the draft alone,
        // instead of quietly aiming the command at `local`.
        let environments = workspace.execution.model?.localEnvironments ?? .unavailable
        let mapping = AuditTargetMapping.of(host: entry.host, hosts: workspace.hosts,
                                           environments: environments)
        workspace.execution.launch(target: mapping.target, unmapped: mapping.reason,
                                   refusal: mapping.refusal, command: text)
        if let refusal = mapping.refusal {
            copyNotice = refusal
        } else if mapping.target == .local {
            copyNotice = L("已预填到执行窗口，目标为本机（local），未执行。")
        } else if case .namedEnvironment(let id) = mapping.target {
            copyNotice = L("已预填到执行窗口，目标为本机环境「\(id)」，未执行。")
        } else {
            copyNotice = L("已预填到执行窗口，目标「\(entry.host)」，未执行。")
        }
    }

    private func quickTerminalConfirm(_ plan: QuickTerminalPlan) -> some View {
        let current = workspace.isCurrentAuditQuickTerminal(plan)
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("核对快捷终端预填")).font(.headline)
            Text((plan.service ?? L("本地服务")) + " / " + plan.route.host.name + " · " + plan.route.host.address)
                .accessibilityIdentifier("audit-quick-terminal-target")
            ScrollView {
                Text(plan.command).font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("audit-quick-terminal-command")
            }
            .frame(maxHeight: 90)
            Text(current ? L("确认后打开终端并预填此命令。") : L("服务或目标已变化，请重新选择。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("取消")) { pendingQuickTerminal = nil }
                    .accessibilityIdentifier("audit-quick-terminal-cancel")
                Button(L("确认并预填")) {
                    guard workspace.isCurrentAuditQuickTerminal(plan) else { return }
                    pendingQuickTerminal = nil
                    workspace.openQuickTerminal(host: plan.route.host.name, command: plan.command)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!current)
                .accessibilityIdentifier("audit-quick-terminal-confirm")
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("audit-quick-terminal-confirm-panel")
    }

    private func detail(_ entry: AuditEntry) -> some View {
        let replay = AuditReplay.of(entry)
        let service = workspace.remoteServiceName
        let serviceLabel = service ?? L("本机服务")
        let source = AuditLocalFilters.sourceLabel(AuditLocalFilters.sourceKey(entry))
        let host = entry.host.isEmpty ? L("目标未记录") : entry.host
        let decision = entry.decision.map(ReviewLabels.decision) ?? L("决策未记录")
        let result = ReviewLabels.outcome(entry.result)
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(L("记录 ID：\(entry.id)")).font(.system(.caption, design: .monospaced))
                    AgentReferenceButton(reference: .audit(entry, service: service), identifier: "audit-copy-reference")
                    Spacer(minLength: 0)
                }
                Text(L("服务：\(serviceLabel) · 来源：\(source) · 目标：\(host)"))
                    .accessibilityIdentifier("audit-detail-origin")
                Text(entry.terminalOpen ? L("打开终端 · \(result)") : L("决策：\(decision) · 执行结果：\(result)"))
                    .accessibilityIdentifier("audit-detail-outcome")
                Text(entry.command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                // The rewrite and the request are two different commands. Both
                // are shown, labelled, so neither is mistaken for the other.
                if let original = entry.originalCommand {
                    Text(L("原始命令（请求时）  \(original)"))
                        .accessibilityIdentifier("audit-original-command")
                }
                if entry.decision == "approved_rewritten" {
                    Text(L("命令栏显示批准后的改写文本。「原始命令」是请求时的文本。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audit-rewritten-note")
                }
                if let reason = entry.reason { Text(L("原因  \(reason)")) }
                if let change = entry.changeId {
                    Text(entry.terminalOpen ? L("终端会话 ID  \(change)") : L("变更编号  \(change)"))
                }
                if let decidedBy = entry.decidedBy { Text(L("决策来源  \(decidedBy)")) }
                if entry.riskUnclassified == true { Text(L("当前命令语言未经过风险分类")) }
                HStack {
                    Text(ReviewLabels.risk(entry.riskLevel))
                    if let code = entry.executionExitCode { Text(L("退出码 \(code)")) }
                    Text(L("\(entry.durationMs.formatted()) 毫秒"))
                }.foregroundStyle(.secondary)
                Divider()
                HStack(spacing: 8) {
                    // Copy never executes; insert goes through the snippet path
                    // with its preview and paste protections; prefill only
                    // drafts. None of the three calls an exec route.
                    Button(L("复制命令")) { copyCommand(entry) }
                        .accessibilityIdentifier("audit-copy-command")
                        .disabled(replay.copyText == nil)
                    Button(L("插入终端…")) { insertIntoTerminal(entry) }
                        .disabled(!replay.isReplayable)
                        .help(replay.refusal ?? L("切回终端，按冻结的窗格插入，不自动回车"))
                        .accessibilityIdentifier("audit-insert-terminal")
                    Button(L("在执行窗口打开…")) { openInExecution(entry) }
                        .disabled(!replay.isReplayable)
                        .accessibilityIdentifier("audit-open-execution")
                    Spacer()
                }
                .buttonStyle(.borderless).font(.caption)
                Button(L("在快捷终端预填…")) {
                    pendingInsertion = nil
                    pendingQuickTerminal = workspace.prepareAuditQuickTerminal(entry)
                }
                .buttonStyle(.link)
                .disabled(workspace.prepareAuditQuickTerminal(entry) == nil)
                .help(replay.refusal ?? workspace.quickTerminalHelp(host: entry.host))
                .accessibilityIdentifier("audit-quick-terminal")
                if let refusal = replay.refusal {
                    Text(refusal).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("audit-replay-refusal")
                }
                if let copyNotice {
                    Text(copyNotice).font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("audit-action-notice")
                }
                if entry.terminalInput {
                    // A PTY write is delivery, not execution: the audit record
                    // cannot tell whether the remote shell ran anything.
                    Text(entry.result == "terminal_input"
                         ? L("这条记录只表示输入已送入终端，不代表远端命令执行成功。")
                         : L("这条终端输入记录未提供远端命令的执行结果。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audit-terminal-only")
                }
            }
            .font(.caption).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .frame(idealHeight: 115, maxHeight: 150)
        .accessibilityIdentifier("audit-detail")
    }
}
