import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AuditView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    /// A host/source pair an approval asked to look up. Applied once, then
    /// cleared, so returning to the page later keeps the user's own filters.
    var prefill: AuditPrefill?
    var consumePrefill: () -> Void = {}
    /// Leaves the audit page for the terminal, optionally on a specific pane.
    /// Owned by the window: the page cannot un-hide itself, and removing the
    /// visibility guard instead would deliver text into a pane nobody is looking
    /// at.
    var goToTerminal: (() -> Void)?
    @State private var draft = AuditQuery()
    @State private var result = ""
    @State private var startEnabled = false
    @State private var endEnabled = false
    @State private var start = Calendar.current.date(byAdding: .day, value: -1, to: .now) ?? .now
    @State private var end = Date.now
    @State private var dateMenu = false
    /// Multi-selection is keyed by record ID, never by row index.
    @State private var selection = Set<String>()
    @State private var detailID: String?
    @State private var appliedPrefill: UUID?
    /// Charts are collapsed by default so the list keeps the space it had.
    @State private var chartsExpanded = false
    @State private var chartRange = AuditStatistics.Range.day
    @State private var copyNotice: String?
    @State private var bulkNotice: String?
    @State private var columns = AuditColumns()
    @State private var exporter = AuditExportController()
    /// The insertion the user has confirmed and which is waiting for the terminal
    /// page to be on screen. Frozen: the pane, its identity and the exact text.
    @State private var pendingInsertion: AuditInsertion?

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
        let rows = AuditSelection.visibleRows(review.audit, resultFilter: result)
        let narrow = AuditColumns.isNarrow(width: contentWidth > 0 ? contentWidth : nil)
        let renderedColumns = columns.rendered(width: contentWidth > 0 ? contentWidth : nil)
        return VStack(alignment: .leading, spacing: 0) {
            filters
            Divider()
            actionsBar(rows: rows, width: contentWidth)
            Divider()
            statusBar(rows: rows)
            if chartsExpanded { statistics(rows) } else { foldedCharts }
            if rows.isEmpty, !review.auditLoading {
                ContentUnavailableView(L("没有符合条件的记录"), systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if renderedColumns.isEmpty {
                ContentUnavailableView(L("没有可见列。可在「列」中启用或恢复默认。"),
                                       systemImage: "columns")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columnHeader(renderedColumns, narrow: narrow)
                List(rows, selection: $selection) { entry in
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
                        detailID = rows.first(where: { added.contains($0.id) })?.id
                            ?? rows.first(where: { new.contains($0.id) })?.id
                    }
                }
                .onChange(of: rows.map(\.id)) { _, _ in pruneSelection(rows) }
                if let entry = detailEntry(rows) {
                    Divider()
                    if let insertion = pendingInsertion {
                        insertionConfirm(insertion)
                    }
                    detail(entry)
                }
            }
        }
        .background(.background)
        .onAppear {
            applyPrefillIfNeeded()
            draft = review.auditQuery
            startEnabled = draft.since != nil
            endEnabled = draft.until != nil
            if let since = draft.since { start = since }
            if let until = draft.until { end = until }
            workspace.queryAudit(draft)
        }
        .onChange(of: workspace.instanceToken) { _, _ in
            exporter.cancelPending(reason: .daemonChanged)
            workspace.auditMaintenance.cancel()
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
            exporter.cancelPending(reason: .superseded)
        }
        .onDisappear {
            exporter.cancelPending(reason: .cancelled)
            workspace.auditMaintenance.cancel()
        }
    }

    // MARK: - Status, selection and export

    private var pendingQuery: AuditQuery {
        var query = draft
        query.since = startEnabled ? start : nil
        query.until = endEnabled ? end : nil
        return query
    }

    private var hasUnsubmittedDraft: Bool {
        pendingQuery != workspace.review.auditQuery
    }

    private func statusBar(rows: [AuditEntry]) -> some View {
        let review = workspace.review
        return HStack(spacing: 8) {
            if review.auditLoading {
                ProgressView().controlSize(.small)
                Text(L("正在查询…"))
            } else if let failure = review.auditError {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !workspace.available {
                Text(L("daemon 离线，显示上次查询结果"))
            } else {
                Text(L("本次查询最多返回 \(AuditQuery.limit) 条 · 已载入 \(review.audit.count) 条 · 显示 \(rows.count) 条"))
                if review.audit.count >= AuditQuery.limit {
                    Text(L("已达上限：更早记录未载入，本页不是全量。"))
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

    private func actionsBar(rows: [AuditEntry], width contentWidth: CGFloat) -> some View {
        let selectedCount = AuditSelection.selectedRows(rows, resultFilter: result, ids: selection).count
        let allSelected = AuditSelection.allSelected(rows, resultFilter: result, ids: selection)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                columnsMenu
                Button(allSelected ? L("取消全选") : L("全选当前可见")) {
                    AuditSelection.toggleAll(&selection, rows: rows, resultFilter: result)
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
                Button(L("复制所选 JSON")) { copySelectedJSON(rows) }
                    .disabled(selectedCount == 0)
                    .accessibilityIdentifier("audit-copy-selected")
                exportMenu(rows: rows)
                AuditMaintenanceMenu(workspace: workspace)
                if exporter.busy {
                    ProgressView().controlSize(.small)
                    Text(L("正在导出…")).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audit-export-busy")
                }
                Spacer(minLength: 4)
                Text(L("已选 \(selectedCount) / 可见 \(rows.count) 条（按记录 ID）"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-selection-summary")
            }
            .buttonStyle(.borderless).font(.caption)
            Text(L("已应用的服务端条件：\(AuditAppliedScope.summary(workspace.review.auditQuery))"))
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("audit-applied-scope")
            if hasUnsubmittedDraft {
                Text(L("筛选草稿尚未提交：查询与导出只使用已应用条件。"))
                    .font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier("audit-draft-note")
            }
            if !result.isEmpty {
                Text(L("本地结果筛选：\(ReviewLabels.outcome(result))（仅作用于已载入记录，不是服务端条件）"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-result-filter-note")
            }
            Text(exportScopeLine(rows: rows))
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

    private func narrowFoldedNote(width contentWidth: CGFloat) -> String? {
        guard contentWidth > 0 else { return nil }
        let folded = columns.foldedByNarrowLayout(width: contentWidth)
        guard !folded.isEmpty else { return nil }
        return L("窄窗已自动收起列：\(folded.map(\.title).joined(separator: "、"))（列偏好未改变）")
    }

    private func exportScopeLine(rows: [AuditEntry]) -> String {
        if !result.isEmpty {
            return L("导出范围：本地当前可见项 \(rows.count) 条（本地结果筛选「\(ReviewLabels.outcome(result))」生效；daemon 导出无法表达该条件，已禁用）；格式 JSONL / CSV。")
        }
        if !workspace.available || workspace.review.auditTime == nil {
            return L("导出范围：本地当前可见项 \(rows.count) 条（daemon 离线或尚无查询结果）；格式 JSONL / CSV。")
        }
        let summary = AuditAppliedScope.summary(workspace.review.auditQuery)
        return L("导出范围：服务端条件「\(summary)」最多 \(AuditQuery.limit) 条（沿用 daemon 权限与脱敏），或本地当前可见项 \(rows.count) 条；格式 JSONL / CSV。")
    }

    private func exportMenu(rows: [AuditEntry]) -> some View {
        let serverEnabled = AuditExportPolicy.serverAllowed(
            resultFilter: result, online: workspace.available,
            loaded: workspace.review.auditTime != nil) && !exporter.busy
        let localEnabled = AuditExportPolicy.localVisibleAllowed(
            visibleCount: rows.count, busy: exporter.busy)
        return Menu {
            Section(L("已应用筛选（由 daemon 生成，最多 \(AuditQuery.limit) 条）")) {
                ForEach(AuditExportFormat.allCases) { format in
                    Button(L("导出已应用筛选 · \(format.title)（最多 \(AuditQuery.limit) 条）…")) {
                        startExport(scope: .server, format: format, rows: rows)
                    }
                    .disabled(!serverEnabled)
                    .accessibilityIdentifier("audit-export-server-\(format.rawValue)")
                }
            }
            Section(L("当前可见项（本地导出，\(rows.count) 条；含本地结果筛选）")) {
                ForEach(AuditExportFormat.allCases) { format in
                    Button(L("导出当前可见项 · \(format.title)（\(rows.count) 条，本地）…")) {
                        startExport(scope: .localVisible, format: format, rows: rows)
                    }
                    .disabled(!localEnabled)
                    .accessibilityIdentifier("audit-export-local-\(format.rawValue)")
                }
            }
        } label: {
            Label(L("导出…"), systemImage: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("audit-export-menu")
    }

    private func startExport(scope: AuditExportScope, format: AuditExportFormat, rows: [AuditEntry]) {
        guard !exporter.busy else { return }
        if scope == .server, !AuditExportPolicy.serverAllowed(
            resultFilter: result, online: workspace.available,
            loaded: workspace.review.auditTime != nil) { return }
        if scope == .localVisible, !AuditExportPolicy.localVisibleAllowed(
            visibleCount: rows.count, busy: exporter.busy) { return }
        let snapshot = AuditExportSnapshot(scope: scope, query: workspace.review.auditQuery,
                                           resultFilter: result, format: format)
        let frozenRows = rows
        let workspaceRef = workspace
        let message: String
        if scope == .server {
            message = L("服务端导出：\(AuditAppliedScope.summary(workspace.review.auditQuery))；最多 \(AuditExport.limit) 条；\(format.title)；沿用 daemon 权限与脱敏。")
        } else {
            message = L("本地导出：当前可见 \(rows.count) 条；\(format.title)。")
        }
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
        exporter.start(
            snapshot: snapshot,
            rows: scope == .localVisible ? frozenRows : [],
            rawByID: workspace.review.auditRaw,
            instanceToken: workspace.instanceToken,
            currentInstance: { workspaceRef.instanceToken },
            savePanel: save,
            fetchServer: { query, fmt in
                try await workspaceRef.exportAudit(query, format: fmt)
            }
        )
    }

    private static func utType(for format: AuditExportFormat) -> UTType {
        switch format {
        case .jsonl: return UTType(filenameExtension: "jsonl") ?? .json
        case .csv: return .commaSeparatedText
        }
    }

    private func copySelectedJSON(_ rows: [AuditEntry]) {
        let targets = AuditSelection.selectedRows(rows, resultFilter: result, ids: selection)
        guard let text = AuditSelection.copyJSON(rows: rows, resultFilter: result,
                                                 ids: selection,
                                                 rawByID: workspace.review.auditRaw) else {
            bulkNotice = L("没有可复制的所选记录。")
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        bulkNotice = L("已复制所选 \(targets.count) 条记录（JSON，按显示顺序），未执行任何命令。")
    }

    private func detailEntry(_ rows: [AuditEntry]) -> AuditEntry? {
        if let detailID, selection.contains(detailID),
           let entry = rows.first(where: { $0.id == detailID }) {
            return entry
        }
        return rows.first(where: { selection.contains($0.id) })
    }

    private func pruneSelection(_ rows: [AuditEntry]) {
        let pruned = AuditSelection.prune(selection, rows: rows, resultFilter: result)
        if pruned != selection { selection = pruned }
        if let detailID, !pruned.contains(detailID) {
            self.detailID = pruned.count == 1 ? pruned.first : nil
        }
    }

    private func columnHeader(_ columns: [AuditColumn], narrow: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(columns) { column in
                Text(column.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: column.width(narrow: narrow), alignment: .leading)
                    .frame(maxWidth: column.prefersFlexibleWidth ? .infinity : nil, alignment: .leading)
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
            Text(APITime.date(entry.ts)?.formatted(date: .omitted, time: .standard) ?? entry.ts)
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
                TextField(L("来源"), text: $draft.agent).accessibilityIdentifier("audit-source")
            }
            .onSubmit(query)
            HStack(spacing: 8) {
                Picker(L("决策"), selection: $draft.decision) {
                    Text(L("全部")).tag("")
                    ForEach(ReviewLabels.auditDecisions, id: \.self) { Text(ReviewLabels.decision($0)).tag($0) }
                }.accessibilityIdentifier("audit-decision-filter")
                Picker(L("结果"), selection: $result) {
                    Text(L("全部")).tag("")
                    ForEach(ReviewLabels.auditResults, id: \.self) { Text(ReviewLabels.outcome($0)).tag($0) }
                }.accessibilityIdentifier("audit-result-filter")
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
                Button(L("查询"), action: query).buttonStyle(.borderedProminent)
                    .disabled(!workspace.available || !validDates)
                    .accessibilityIdentifier("audit-query")
            }
            if !validDates { Text(L("起始时间须早于结束时间。")).font(.caption).foregroundStyle(.orange) }
        }.padding(10)
    }

    private var validDates: Bool { !startEnabled || !endEnabled || start <= end }

    private func applyPrefillIfNeeded() {
        guard let prefill, appliedPrefill != prefill.id else { return }
        appliedPrefill = prefill.id
        draft.host = prefill.host
        draft.agent = prefill.source ?? ""
        consumePrefill()
        query()
    }

    private func query() {
        draft.since = startEnabled ? start : nil
        draft.until = endEnabled ? end : nil
        selection.removeAll()
        detailID = nil
        bulkNotice = nil
        workspace.queryAudit(draft)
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
            .accessibilityIdentifier("audit-charts-open")
            Spacer()
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
    }

    /// Charts aggregate the rows the list is showing — the same snapshot, so the
    /// two can never disagree about what was counted.
    private func statistics(_ rows: [AuditEntry]) -> some View {
        let stats = AuditStatistics.compute(rows: rows, range: chartRange, limit: AuditQuery.limit)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(L("统计")).font(.caption.weight(.semibold))
                Picker("", selection: $chartRange) {
                    ForEach(AuditStatistics.Range.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().font(.caption).frame(maxWidth: 220)
                .accessibilityIdentifier("audit-chart-range")
                Spacer()
                Button { chartsExpanded = false } label: {
                    Image(systemName: "chevron.up")
                }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityIdentifier("audit-charts-close")
            }
            // The sample statement is part of the chart area, not a tooltip: a
            // 50-row slice must never read as a 30-day total.
            Text(stats.sampleNote)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("audit-chart-sample")
            if stats.isEmpty {
                Text(L("没有可统计的记录。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-chart-empty")
            } else {
                trendChart(stats)
                HStack(alignment: .top, spacing: 12) {
                    sliceChart(L("风险等级"), stats.risks, id: "audit-chart-risk")
                    sliceChart(L("请求来源"), stats.sources, id: "audit-chart-source")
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
                            .fill(Color.accentColor.opacity(0.75))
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

    private func sliceChart(_ title: String, _ slices: [AuditStatistics.Slice], id: String) -> some View {
        let peak = max(1, slices.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            if slices.isEmpty {
                Text(L("无")).font(.caption2).foregroundStyle(.tertiary)
            } else {
                ForEach(slices.prefix(5)) { slice in
                    HStack(spacing: 4) {
                        Text(slice.label).font(.caption2).frame(width: 56, alignment: .leading)
                            .lineLimit(1).truncationMode(.tail)
                        GeometryReader { geometry in
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Color.accentColor.opacity(0.65))
                                .frame(width: max(2, geometry.size.width * CGFloat(slice.count) / CGFloat(peak)),
                                       height: 9)
                        }
                        .frame(height: 9)
                        Text(slice.count.formatted()).font(.caption2).monospacedDigit()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier(id)
    }

    /// Host × hour-of-day. Rows are hosts, columns are the 24 hours, so a
    /// multi-host sample stays readable by scrolling.
    private func heatChart(_ stats: AuditStatistics) -> some View {
        let peak = max(1, stats.heat.map(\.count).max() ?? 1)
        return VStack(alignment: .leading, spacing: 2) {
            Text(L("主机 × 小时（本机时区）")).font(.caption2).foregroundStyle(.secondary)
            ScrollView([.horizontal]) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(stats.hosts, id: \.self) { host in
                        HStack(spacing: 1) {
                            Text(host).font(.caption2).frame(width: 62, alignment: .leading)
                                .lineLimit(1).truncationMode(.tail)
                            ForEach(0..<24, id: \.self) { hour in
                                let count = stats.heat.first {
                                    $0.host == host && $0.hour == hour
                                }?.count ?? 0
                                Rectangle()
                                    .fill(count == 0
                                          ? Color.secondary.opacity(0.10)
                                          : Color.accentColor.opacity(0.25 + 0.75 * Double(count) / Double(peak)))
                                    .frame(width: 9, height: 9)
                                    .help(L("\(host) \(hour):00 · \(count) 条"))
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 90)
        }
        .accessibilityIdentifier("audit-chart-heat")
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
        let replay = AuditReplay.of(entry)
        guard let text = replay.insertableText else {
            copyNotice = replay.refusal
            return
        }
        guard let session = workspace.terminal, !session.isClosed else {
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

    private func detail(_ entry: AuditEntry) -> some View {
        let replay = AuditReplay.of(entry)
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                // The rewrite and the request are two different commands. Both
                // are shown, labelled, so neither is mistaken for the other.
                if let original = entry.originalCommand {
                    Text(L("原始命令（请求时）  \(original)"))
                        .accessibilityIdentifier("audit-original-command")
                }
                if entry.decision == "approved_rewritten" {
                    Text(L("这条记录执行的是改写后的命令，上方「原始命令」是当时请求的文本。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audit-rewritten-note")
                }
                if let reason = entry.reason { Text(L("原因  \(reason)")) }
                if let change = entry.changeId { Text(L("变更编号  \(change)")) }
                if let decidedBy = entry.decidedBy { Text(L("决策来源  \(decidedBy)")) }
                if entry.riskUnclassified == true { Text(L("当前命令语言未经过风险分类")) }
                HStack {
                    Text(ReviewLabels.risk(entry.riskLevel))
                    if let code = entry.executionExitCode { Text(L("退出码 \(code)")) }
                    if entry.terminalInput { Text(L("仅记录终端输入交付")) }
                    Text(L("\(entry.durationMs.formatted()) 毫秒"))
                }.foregroundStyle(.secondary)
                Text(entry.id).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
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
                    Text(L("这条记录只表示输入已送入终端，不代表远端命令执行成功。"))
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
