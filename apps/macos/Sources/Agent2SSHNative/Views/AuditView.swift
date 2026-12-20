import SwiftUI

struct AuditView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    /// A host/source pair an approval asked to look up. Applied once, then
    /// cleared, so returning to the page later keeps the user's own filters.
    var prefill: AuditPrefill?
    var consumePrefill: () -> Void = {}
    @State private var draft = AuditQuery()
    @State private var result = ""
    @State private var startEnabled = false
    @State private var endEnabled = false
    @State private var start = Calendar.current.date(byAdding: .day, value: -1, to: .now) ?? .now
    @State private var end = Date.now
    @State private var dateMenu = false
    @State private var selected: String?
    @State private var appliedPrefill: UUID?
    /// Charts are collapsed by default so the list keeps the space it had.
    @State private var chartsExpanded = false
    @State private var chartRange = AuditStatistics.Range.day
    @State private var copyNotice: String?

    var body: some View {
        let review = workspace.review
        let rows = review.audit.filter { result.isEmpty || $0.result == result }
        VStack(alignment: .leading, spacing: 0) {
            if layout.shown(.audit) { filters } else { filterSummary }
            Divider()
            HStack {
                if review.auditLoading {
                    ProgressView().controlSize(.small)
                    Text("正在查询…")
                } else if let failure = review.auditError {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if !workspace.available {
                    Text("daemon 离线，显示上次查询结果")
                } else {
                    Text("本次查询最多返回 \(AuditQuery.limit) 条 · 显示 \(rows.count) 条")
                }
                Spacer(minLength: 4)
                if let time = review.auditTime { Text(time.formatted(date: .omitted, time: .standard)) }
            }
            .font(.caption).foregroundStyle(.secondary).padding(9)
            .accessibilityIdentifier("audit-status")
            if chartsExpanded { statistics(rows) } else { foldedCharts }
            if rows.isEmpty, !review.auditLoading {
                ContentUnavailableView("没有符合条件的记录", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(rows, selection: $selected) { entry in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(entry.host).fontWeight(.medium)
                            if let source = entry.source { Text(source).foregroundStyle(.secondary) }
                            Spacer(minLength: 5)
                            if let date = APITime.date(entry.ts) {
                                Text(date.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
                            }
                        }.font(.caption)
                        Text(entry.command).font(.system(.callout, design: .monospaced)).lineLimit(2)
                        HStack(spacing: 10) {
                            if let decision = entry.decision { Text(ReviewLabels.decision(decision)) }
                            Text(ReviewLabels.outcome(entry.result))
                            if let exit = entry.executionExitCode { Text("退出码 \(exit)") }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 3)
                    .tag(entry.id)
                    .accessibilityIdentifier("audit-entry")
                }
                .listStyle(.inset).accessibilityIdentifier("audit-list")
                if let entry = rows.first(where: { $0.id == selected }) {
                    Divider()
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
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("搜索审计", text: $draft.search).accessibilityIdentifier("audit-search")
                TextField("主机别名", text: $draft.host).accessibilityIdentifier("audit-host")
                TextField("来源", text: $draft.agent).accessibilityIdentifier("audit-source")
            }
            .onSubmit(query)
            HStack(spacing: 8) {
                Picker("决策", selection: $draft.decision) {
                    Text("全部").tag("")
                    ForEach(ReviewLabels.auditDecisions, id: \.self) { Text(ReviewLabels.decision($0)).tag($0) }
                }.accessibilityIdentifier("audit-decision-filter")
                Picker("结果", selection: $result) {
                    Text("全部").tag("")
                    ForEach(ReviewLabels.auditResults, id: \.self) { Text(ReviewLabels.outcome($0)).tag($0) }
                }.accessibilityIdentifier("audit-result-filter")
                Button(startEnabled || endEnabled ? "已设时间" : "时间") { dateMenu.toggle() }
                    .accessibilityIdentifier("audit-time-filter")
                    .popover(isPresented: $dateMenu) {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle("限定起始时间", isOn: $startEnabled)
                            if startEnabled { DatePicker("起始时间", selection: $start) }
                            Toggle("限定结束时间", isOn: $endEnabled)
                            if endEnabled { DatePicker("结束时间", selection: $end) }
                            Button("完成") { dateMenu = false }
                        }.padding(16)
                    }
                Spacer(minLength: 3)
                Button("查询", action: query).buttonStyle(.borderedProminent)
                    .disabled(!workspace.available || !validDates)
                    .accessibilityIdentifier("audit-query")
                RegionFoldButton(region: .audit, shown: true) { layout.set(.audit, shown: false) }
            }
            if !validDates { Text("起始时间须早于结束时间。").font(.caption).foregroundStyle(.orange) }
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

    /// Folding the filter bar keeps the effective conditions visible and the
    /// result set exactly as it was — it must never widen the query silently.
    private var filterSummary: some View {
        let applied = workspace.review.auditQuery
        var parts: [String] = []
        if !applied.host.isEmpty { parts.append("主机 \(applied.host)") }
        if !applied.agent.isEmpty { parts.append("来源 \(applied.agent)") }
        if !applied.search.isEmpty { parts.append("文字 \(applied.search)") }
        if !applied.decision.isEmpty { parts.append(ReviewLabels.decision(applied.decision)) }
        if !result.isEmpty { parts.append(ReviewLabels.outcome(result)) }
        if applied.since != nil || applied.until != nil { parts.append("已限时间") }
        return HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease.circle").font(.caption)
            Text(parts.isEmpty ? "全部记录" : parts.joined(separator: " · "))
                .font(.caption).lineLimit(1).truncationMode(.tail)
                .foregroundStyle(parts.isEmpty ? .secondary : .primary)
            Spacer(minLength: 0)
            RegionFoldButton(region: .audit, shown: false) { layout.set(.audit, shown: true) }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .help(parts.isEmpty ? "当前筛选：全部记录" : "生效条件：" + parts.joined(separator: "、"))
        .accessibilityIdentifier("audit-filter-summary")
    }

    private func query() {
        draft.since = startEnabled ? start : nil
        draft.until = endEnabled ? end : nil
        selected = nil
        workspace.queryAudit(draft)
    }

    // MARK: - Statistics

    private var foldedCharts: some View {
        HStack(spacing: 8) {
            Button {
                chartsExpanded = true
            } label: {
                Label("统计图表", systemImage: "chart.bar")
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
                Text("统计").font(.caption.weight(.semibold))
                Picker("", selection: $chartRange) {
                    ForEach(AuditStatistics.Range.allCases) { Text($0.rawValue).tag($0) }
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
                Text("没有可统计的记录。")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audit-chart-empty")
            } else {
                trendChart(stats)
                HStack(alignment: .top, spacing: 12) {
                    sliceChart("风险等级", stats.risks, id: "audit-chart-risk")
                    sliceChart("请求来源", stats.sources, id: "audit-chart-source")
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
            Text("事件量趋势").font(.caption2).foregroundStyle(.secondary)
            GeometryReader { geometry in
                let width = geometry.size.width
                let slot = stats.buckets.isEmpty ? width : width / CGFloat(stats.buckets.count)
                HStack(alignment: .bottom, spacing: 1) {
                    ForEach(stats.buckets) { bucket in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.accentColor.opacity(0.75))
                            .frame(width: max(1, slot - 1),
                                   height: max(2, CGFloat(bucket.count) / CGFloat(peak) * 44))
                            .help("\(bucket.start.formatted(date: .abbreviated, time: .shortened)) · \(bucket.count) 条")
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
                Text("无").font(.caption2).foregroundStyle(.tertiary)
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
            Text("主机 × 小时（本机时区）").font(.caption2).foregroundStyle(.secondary)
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
                                    .help("\(host) \(hour):00 · \(count) 条")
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

    /// Copy only. Copying never runs anything.
    private func copyCommand(_ entry: AuditEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.command, forType: .string)
        copyNotice = "已复制命令，未执行。"
    }

    /// Insert into the terminal through the existing snippet path, which owns
    /// the preview, focus, input-method and paste-refusal rules. No newline is
    /// appended, so nothing runs until the user presses Return.
    private func insertIntoTerminal(_ entry: AuditEntry) {
        guard let session = workspace.terminal, !session.isClosed else {
            copyNotice = "没有可用的终端。请先打开一个终端再插入。"
            return
        }
        // A multi-line command cannot be inserted safely: it would send submit
        // sequences the user never confirmed, so only a single line goes
        // through. Anything else is left to copy or prefill.
        let lineBreaks = entry.command.filter { $0 == "\n" || $0 == "\r" }.count
        switch session.insertSnippet(.init(text: entry.command,
                                          needsPreview: lineBreaks > 0,
                                          lineBreaks: lineBreaks),
                                     pageDisplayed: workspace.tabs.displayed) {
        case .inserted:
            copyNotice = "已插入到「\(session.title)」的输入行，未回车。"
        case .cancelled:
            copyNotice = "已取消插入，未发送任何字节。"
        default:
            copyNotice = "插入未完成（\(session.isClosed ? "终端已关闭" : "需要终端聚焦且已连接")）。"
        }
    }

    /// Prefill the execution workbench. This never runs: the draft lands in the
    /// window's command field and the user still has to submit it.
    private func openInExecution(_ entry: AuditEntry) {
        workspace.execution.launch(host: entry.host, command: entry.command)
        copyNotice = "已预填到执行窗口，未执行。"
    }

    private func detail(_ entry: AuditEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(entry.command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                if let original = entry.originalCommand { Text("原始命令  \(original)") }
                if let reason = entry.reason { Text("原因  \(reason)") }
                if let change = entry.changeId { Text("变更编号  \(change)") }
                if let decidedBy = entry.decidedBy { Text("决策来源  \(decidedBy)") }
                if entry.riskUnclassified == true { Text("当前命令语言未经过风险分类") }
                HStack {
                    Text(ReviewLabels.risk(entry.riskLevel))
                    if let code = entry.executionExitCode { Text("退出码 \(code)") }
                    if entry.terminalInput { Text("仅记录终端输入交付") }
                    Text("\(entry.durationMs.formatted()) 毫秒")
                }.foregroundStyle(.secondary)
                Text(entry.id).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                Divider()
                HStack(spacing: 8) {
                    // Copy never executes; insert goes through the snippet path
                    // with its preview and paste protections; prefill only
                    // drafts. None of the three calls an exec route.
                    Button("复制命令") { copyCommand(entry) }
                        .accessibilityIdentifier("audit-copy-command")
                    Button("插入终端…") { insertIntoTerminal(entry) }
                        .accessibilityIdentifier("audit-insert-terminal")
                    Button("在执行窗口打开…") { openInExecution(entry) }
                        .accessibilityIdentifier("audit-open-execution")
                    Spacer()
                }
                .buttonStyle(.borderless).font(.caption)
                if let copyNotice {
                    Text(copyNotice).font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("audit-action-notice")
                }
                if entry.terminalInput {
                    // A PTY write is delivery, not execution: the audit record
                    // cannot tell whether the remote shell ran anything.
                    Text("这条记录只表示输入已送入终端，不代表远端命令执行成功。")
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
