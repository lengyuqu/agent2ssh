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

                ApprovalDraftActions(workspace: workspace, request: plan.request, plan: plan, draft: draft)
                    .disabled(submitting || refusal != nil)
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


/// Copy writes the redacted command. Prefill carries the editable command and
/// its target to the execution window of the issuing service.
struct ApprovalDraftActions: View {
    let workspace: Workspace
    let request: Approval
    var plan: ApprovalRewritePlan? = nil
    var draft: String? = nil

    @State private var sourceID = UUID()
    @State private var task: Task<Void, Never>?
    @State private var feedback: String?

    private enum Action {
        case copy, prefill, copyAndPrefill
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(L("复制命令")) { start(.copy) }
                    .accessibilityIdentifier(plan == nil ? "approval-copy-command" : "approval-rewrite-copy-command")
                Button(L("预填到执行窗口…")) { start(.prefill) }
                    .accessibilityIdentifier(plan == nil ? "approval-prefill-execution" : "approval-rewrite-prefill-execution")
            }
            if plan == nil, request.context?.rewritable != true {
                Button(L("复制并预填到执行窗口…")) { start(.copyAndPrefill) }
                    .accessibilityIdentifier("approval-copy-and-prefill")
            }
            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval-copy-feedback")
            }
        }
        .disabled(!workspace.available || task != nil)
        .onDisappear {
            task?.cancel()
            workspace.clipboard.cancel(sourceId: sourceID)
        }
    }

    private func start(_ action: Action) {
        guard task == nil else { return }
        let window = NSApp.keyWindow
        let sourceIsOpen = { window?.isVisible == true }
        feedback = nil
        task = Task {
            defer { task = nil }
            if action != .prefill {
                let result = await workspace.copyApprovalCommand(request, draft: draft, plan: plan,
                                                                 sourceID: sourceID, sourceIsOpen: sourceIsOpen)
                guard !Task.isCancelled, sourceIsOpen() else { return }
                switch result {
                case .copied: feedback = L("已复制脱敏后的命令")
                case .failed(let message):
                    feedback = message
                    return
                case .superseded:
                    return
                }
            }
            guard action != .copy else { return }
            let opened = await workspace.openApprovalInExecution(request, draft: draft, plan: plan,
                                                                 sourceIsOpen: sourceIsOpen)
            guard !Task.isCancelled, sourceIsOpen(), !opened else { return }
            feedback = L("当前服务无法定位审批的执行目标。")
        }
    }
}
