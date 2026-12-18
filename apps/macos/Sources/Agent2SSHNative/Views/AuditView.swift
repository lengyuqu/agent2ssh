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
            }
            .font(.caption).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .frame(idealHeight: 115, maxHeight: 150)
        .accessibilityIdentifier("audit-detail")
    }
}
