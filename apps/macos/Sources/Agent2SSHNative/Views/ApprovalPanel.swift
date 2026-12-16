import SwiftUI

struct ApprovalPanel: View {
    let workspace: Workspace
    @State private var resolvedExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("待审批", systemImage: "checkmark.shield").font(.headline)
                Spacer()
                Text(workspace.approvals.count.formatted()).monospacedDigit()
                    .accessibilityLabel("待审批数量")
                    .accessibilityIdentifier("approval-count")
            }.padding(12)
            Divider()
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
                    ForEach(workspace.approvals) { request in
                        card(request, status: "pending")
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
            }.accessibilityIdentifier("approvals")
        }
        .frame(maxHeight: .infinity)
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
                Text(ReviewLabels.decision(status)).font(.caption.weight(.medium))
                    .accessibilityIdentifier("approval-decision")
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
