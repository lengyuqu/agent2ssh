import SwiftUI

struct ApprovalRewriteEditor: View {
    let workspace: Workspace
    let plan: ApprovalRewritePlan
    let close: () -> Void
    @State private var draft: String
    @State private var submitting = false
    @State private var failure: String?

    init(workspace: Workspace, plan: ApprovalRewritePlan, close: @escaping () -> Void) {
        self.workspace = workspace
        self.plan = plan
        self.close = close
        _draft = State(initialValue: plan.request.command)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let refusal = workspace.approvalRewriteRefusal(plan, now: timeline.date)
            let id = plan.request.id
            let feedback = submitting ? L("正在等待服务确认…") :
                [refusal, failure == refusal ? nil : failure].compactMap { $0 }.joined(separator: "\n")
            VStack(alignment: .leading, spacing: 10) {
                Text(L("改写审批命令")).font(.headline)
                Text(L("来源服务：\(plan.serviceName ?? L("本机")) · 目标：\(plan.request.host)"))
                    .font(.callout)
                    .accessibilityIdentifier("approval-rewrite-target")
                Text(L("请求原文")).font(.caption.weight(.semibold))
                ScrollView {
                    Text(plan.request.command)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("approval-rewrite-original")
                }
                .frame(maxHeight: 110)
                Text(L("改写内容")).font(.caption.weight(.semibold))
                CommandTextEditor(text: $draft, identifier: "approval-rewrite-command")
                    .frame(height: 110)
                    .disabled(submitting)
                Text(L("服务会重新检查改写内容的风险，并将批准的命令交给原请求执行。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.callout)
                        .foregroundStyle(submitting ? Color.secondary : Color.orange)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("approval-rewrite-feedback")
                }
                HStack {
                    Button(L("取消"), role: .cancel, action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(submitting)
                        .accessibilityIdentifier("approval-rewrite-cancel")
                    if workspace.uncertainApprovals.contains(id) {
                        Button(L("结果待确认 · 重新核对")) {
                            failure = nil
                            workspace.recheckApproval(id)
                        }
                        .disabled(!workspace.canRecheckApprovalRewrite(plan))
                        .accessibilityIdentifier("approval-rewrite-recheck")
                    }
                    Spacer()
                    Button(L("批准改写命令")) { submit() }
                        .buttonStyle(.borderedProminent)
                        .disabled(submitting || refusal != nil || plan.replacement(draft) == nil)
                        .accessibilityIdentifier("approval-rewrite-submit")
                }
            }
        }
        .padding(18)
        .frame(width: 540)
        .interactiveDismissDisabled(submitting)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-rewrite-editor")
    }

    private func submit() {
        guard !submitting else { return }
        let text = draft
        submitting = true
        failure = nil
        Task {
            defer { submitting = false }
            do {
                try await workspace.submitApprovalRewrite(plan, draft: text)
                close()
            } catch let error as DaemonError where error.kind == .resultUnknown {
                failure = L("改写结果待确认。请核对该服务的审批记录和审计。")
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
