import SwiftUI

struct ApprovalPanel: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    /// Opens the audit page pre-filtered to the request's host and source. The
    /// approval does not claim a result; this is how the user goes to look.
    var openAudit: ((String, String?) -> Void)? = nil
    @State private var resolvedExpanded = false
    @State private var gateMenu = false
    @State private var gateReason = ""
    /// Display-only filter. It never changes the pending count the badge shows,
    /// and a batch acts only on what it lets through.
    @State private var filter = ApprovalFilter()
    @State private var filtering = false
    @State private var batchPlan: ApprovalBatchPlan?
    @State private var batch = ApprovalBatchModel()

    /// What the filter lets through. The badge keeps using
    /// `workspace.approvals.count`, so a filter can never make the window claim
    /// there are fewer pending requests than there are.
    private var filtered: [Approval] {
        filter.isEmpty ? workspace.approvals : workspace.approvals.filter(filter.matches)
    }

    private var risks: [String] {
        Array(Set(workspace.approvals.map(\.riskLevel))).sorted()
    }

    private var sources: [String] {
        Array(Set(workspace.approvals.compactMap { $0.context?.source })).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Label("待审批", systemImage: "checkmark.shield").font(.headline)
                // The badge is always the *total*: filtering must not be able
                // to make the window understate what is waiting.
                Text(workspace.approvals.count.formatted()).monospacedDigit()
                    .accessibilityLabel("待审批数量")
                    .accessibilityIdentifier("approval-count")
                if !filter.isEmpty {
                    Text("匹配 \(filtered.count)")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityIdentifier("approval-match-count")
                }
                Spacer()
                Button {
                    filtering.toggle()
                } label: {
                    Image(systemName: filter.isEmpty ? "line.3.horizontal.decrease.circle"
                                                     : "line.3.horizontal.decrease.circle.fill")
                }
                .buttonStyle(.borderless)
                .help(filter.isEmpty ? "筛选审批" : "筛选生效中：\(filter.summary)")
                .accessibilityIdentifier("approval-filter-toggle")
                RegionFoldButton(region: .review, shown: true) {
                    layout.set(.review, shown: false)
                }
            }.padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
            if layout.shown(.gate) { gateBar } else { foldedGateBar }
            Divider()
            if filtering { filterBar }
            if let plan = batchPlan {
                batchConfirm(plan)
            } else if !batch.outcomes.isEmpty, let report = batch.report {
                batchResult(report)
            }
            if let snapshot = workspace.review.approvalTime, !workspace.eventStreamOnline {
                Label("快照 \(snapshot.formatted(date: .omitted, time: .standard))", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .accessibilityIdentifier("approval-snapshot")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if workspace.approvals.isEmpty {
                        Text(workspace.review.approvalTime == nil ? "正在等待审批列表…" : "没有待审批的请求")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(filtered) { request in
                        card(request, status: "pending")
                    }
                    if !workspace.approvals.isEmpty && filtered.isEmpty {
                        Text("没有匹配的待审批请求。清除筛选可看到全部 \(workspace.approvals.count) 项。")
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("approval-no-match")
                    }
                    if !workspace.review.resolved.isEmpty {
                        DisclosureGroup("最近处理", isExpanded: $resolvedExpanded) {
                            ForEach(workspace.review.resolved.prefix(25)) { request in
                                card(request, status: workspace.review.status(of: request))
                                    .padding(.top, 7)
                            }
                        }.accessibilityIdentifier("resolved-approvals")
                    }
                }.padding(11)
            }
            // A container: applied to a plain scroll view the id propagates to
            // every card and control inside it.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approvals")
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - Filter

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("搜索主机或命令", text: $filter.search)
                    .textFieldStyle(.roundedBorder).font(.caption)
                    .accessibilityIdentifier("approval-search")
                if !filter.isEmpty {
                    Button("清除") { filter = ApprovalFilter() }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("approval-filter-clear")
                }
            }
            HStack(spacing: 6) {
                Picker("", selection: $filter.host) {
                    Text("全部主机").tag("")
                    ForEach(Array(Set(workspace.approvals.map(\.host))).sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-host")
                Picker("", selection: $filter.risk) {
                    Text("全部风险").tag("")
                    ForEach(risks, id: \.self) { Text(ReviewLabels.risk($0)).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-risk")
                Picker("", selection: $filter.source) {
                    Text("全部来源").tag("")
                    ForEach(sources, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().font(.caption)
                .accessibilityIdentifier("approval-filter-source")
            }
            HStack(spacing: 6) {
                // Refusal only: there is no batch-approve path anywhere in this
                // view, and no default action that approves.
                Button("拒绝筛选结果（\(filtered.count)）…") {
                    batchPlan = batch.plan(filtered: filtered,
                                           revision: workspace.hostRevision ?? UUID())
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(filtered.isEmpty || workspace.hostRevision == nil || batch.running)
                .accessibilityIdentifier("approval-batch-reject")
                Spacer()
                Text("匹配 \(filtered.count) / 全部待办 \(workspace.approvals.count)")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("approval-filter-summary")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.quinary)
    }

    /// The confirmation freezes the ids. Nothing outside the plan is touched,
    /// and a request that arrives while this is open is not in it.
    private func batchConfirm(_ plan: ApprovalBatchPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("拒绝 \(plan.count) 项审批？").font(.caption.weight(.semibold))
            Text("主机：\(plan.hosts.joined(separator: "、"))")
                .font(.caption2).foregroundStyle(.secondary)
            Text("将逐个提交拒绝，每项最多一次。筛选之外和之后新到的请求不受影响。")
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Spacer()
                // Cancel is the default action: the escape key and the
                // highlighted button both do nothing.
                Button("取消") { batchPlan = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval-batch-cancel")
                Button("拒绝 \(plan.count) 项", role: .destructive) {
                    let frozen = plan
                    batchPlan = nil
                    Task { await runBatch(frozen) }
                }
                .accessibilityIdentifier("approval-batch-confirm")
            }
        }
        .padding(10)
        .background(.orange.opacity(0.12))
    }

    @ViewBuilder private func batchResult(_ report: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(report).font(.caption).textSelection(.enabled)
                .accessibilityIdentifier("approval-batch-report")
            ForEach(batch.outcomes, id: \.id) { outcome in
                batchRow(outcome)
            }
            Button("清除结果") { batch.reset() }
                .buttonStyle(.link).font(.caption2)
                .accessibilityIdentifier("approval-batch-dismiss")
        }
        .padding(10)
        .background(.quinary)
    }

    private func batchRow(_ outcome: ApprovalBatchOutcome) -> some View {
        HStack(spacing: 4) {
            Text(outcome.host).font(.caption2)
            Text(batchText(outcome.result)).font(.caption2)
                .foregroundStyle(outcome.result.isRejected ? Color.secondary : Color.orange)
        }
        .accessibilityIdentifier("approval-batch-outcome-\(outcome.id)")
    }

    private func batchText(_ result: ApprovalBatchOutcome.Result) -> String {
        switch result {
        case .rejected: "已拒绝"
        case .alreadyDecided(let status): "他端已处理（\(ReviewLabels.decision(status))）"
        case .expired: "已过期"
        case .noLongerPending: "已不在待办"
        case .failed(let message): "失败：\(message)"
        case .unknown(let message): "结果待确认：\(message)"
        case .notAttempted(let reason): "未执行：\(reason)"
        }
    }

    /// Run one frozen plan. The snapshot is re-read before **each** id, so a
    /// request decided elsewhere in the meantime is skipped rather than
    /// double-decided.
    private func runBatch(_ plan: ApprovalBatchPlan) async {
        await batch.run(plan) {
            await workspace.approvalSnapshot()
        } reject: { id in
            await workspace.rejectApproval(id)
        }
    }

    /// Execution control lives in the approval sidebar, not the top bar: it is
    /// one decision about the shared service, kept separate from per-request
    /// approvals so a pause is never mistaken for a rejection.
    private var gateBar: some View {
        let gate = workspace.gate
        let paused = gate?.paused == true
        return HStack(spacing: 6) {
            Label(paused ? "执行已暂停" : "允许执行",
                  systemImage: paused ? "pause.circle.fill" : "play.circle")
                .font(.caption.weight(.medium))
                .foregroundStyle(paused ? .orange : .secondary)
                .accessibilityIdentifier("gate-status")
            Spacer(minLength: 0)
            Button(paused ? "恢复" : "暂停") {
                gateReason = ""
                gateMenu.toggle()
            }
            .buttonStyle(.borderless).font(.caption)
            .disabled(!workspace.available || gate == nil || workspace.gateChanging)
            .accessibilityIdentifier("gate-control")
            .popover(isPresented: $gateMenu, arrowEdge: .bottom) { gatePopover(paused: paused) }
            RegionFoldButton(region: .gate, shown: true) { layout.set(.gate, shown: false) }
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    /// Folded, the gate still reports its state; only the control is folded in.
    private var foldedGateBar: some View {
        let paused = workspace.gate?.paused == true
        return HStack(spacing: 6) {
            Label(paused ? "执行已暂停" : "允许执行",
                  systemImage: paused ? "pause.fill" : "play.fill")
                .font(.caption2)
                .foregroundStyle(paused ? .orange : .secondary)
                .accessibilityIdentifier("gate-status")
            Spacer(minLength: 0)
            RegionFoldButton(region: .gate, shown: false) { layout.set(.gate, shown: true) }
        }
        .padding(.horizontal, 12).padding(.bottom, 4)
    }

    private func gatePopover(paused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(paused ? "执行已暂停" : "允许执行",
                  systemImage: paused ? "pause.circle" : "play.circle")
                .font(.headline)
            Text(paused ? "恢复后，新的请求将继续遵循当前执行策略。"
                 : "暂停将阻止受执行开关管控的新请求。")
                .font(.callout).foregroundStyle(.secondary)
            if let reason = workspace.gate?.reason { Text(reason).textSelection(.enabled) }
            TextField("原因（可选）", text: $gateReason)
                .accessibilityIdentifier("gate-reason")
            HStack {
                Spacer()
                Button(paused ? "恢复执行" : "暂停执行") {
                    let reason = gateReason.trimmingCharacters(in: .whitespacesAndNewlines)
                    workspace.setGate(paused: !paused, reason: reason.isEmpty ? nil : reason)
                    gateMenu = false
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(paused ? "gate-resume" : "gate-pause")
            }
        }
        .padding(15).frame(width: 295)
    }

    private func card(_ request: Approval, status: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(request.host).font(.subheadline.weight(.semibold))
                Spacer(minLength: 5)
                Text(ReviewLabels.risk(request.riskLevel)).font(.caption)
                    .foregroundStyle(request.riskLevel == "high" ? .orange : .secondary)
            }
            if let context = request.context {
                let info = [context.source, context.hostAddress].compactMap { $0 }.joined(separator: " · ")
                if !info.isEmpty { Text(info).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            Text(request.command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("approval-command")
            if let rewritten = request.rewrittenCommand {
                Text("批准改写为 \(rewritten)").textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 3) {
                if let reason = request.context?.reason { Text("原因  \(reason)") }
                if let change = request.context?.changeId { Text("变更编号  \(change)") }
                if let policy = request.context?.riskDetails?.matchedPolicy { Text("策略  \(policy)") }
                if request.context?.riskDetails?.riskUnclassified == true { Text("当前命令语言未经过风险分类") }
            }.font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if status == "pending" {
                decisionButtons(request)
            } else {
                // Decision, delivery and execution result are three separate
                // facts. An approval only ever settles the first one.
                VStack(alignment: .leading, spacing: 4) {
                    Text(ReviewLabels.decision(status)).font(.caption.weight(.medium))
                        .accessibilityIdentifier("approval-decision")
                    if status == "approved" || status == "approved_rewritten" {
                        Text("已提交决定 · 等待执行结果")
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("approval-awaiting-result")
                    } else if status == "rejected" {
                        Text("已拒绝 · 未执行")
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityIdentifier("approval-not-executed")
                    }
                    if let openAudit {
                        Button("在审计中查看来源、目标与时段") {
                            openAudit(request.host, request.context?.source)
                        }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("approval-open-audit")
                    }
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    private func decisionButtons(_ request: Approval) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let remaining = request.expiresAt.map { max(0, Int(ceil($0.timeIntervalSince(timeline.date)))) }
            let busy = workspace.decisions.contains(request.id) || workspace.checkingApprovals.contains(request.id)
            let uncertain = workspace.uncertainApprovals.contains(request.id)
            Text(remaining.map { $0 > 0 ? "剩余 \($0) 秒" : "本地倒计时已结束，等待确认" } ?? "有效期未知")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .onChange(of: remaining == 0, initial: true) {
                    if remaining == 0 { workspace.refreshApprovals() }
                }
            if uncertain {
                Button("结果待确认 · 重新核对") { workspace.recheckApproval(request.id) }
                    .disabled(!workspace.available || busy)
                    .accessibilityIdentifier("recheck-approval")
            }
            HStack {
                Button("拒绝", role: .destructive) { workspace.respond(to: request.id, approve: false) }
                    .accessibilityIdentifier("reject")
                Spacer()
                Button("批准") { workspace.respond(to: request.id, approve: true) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("approve")
            }
            .disabled(!workspace.available || busy || uncertain || (remaining ?? 0) <= 0)
            if busy { Text("正在等待服务确认…").font(.caption).foregroundStyle(.secondary) }
        }
    }
}
