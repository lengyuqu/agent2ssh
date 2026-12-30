import SwiftUI

struct PrivilegeTaskCard: View {
    let row: PrivilegeDesktopTask
    let scope: PrivilegeDesktopScope
    let model: PrivilegeDesktopModel
    let adapter: any PrivilegeTaskAdapter
    let stillCurrent: @MainActor () -> Bool

    private var savedAdapter: (any SavedPrivilegeTaskAdapter)? { adapter as? any SavedPrivilegeTaskAdapter }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let approval = row.pendingApproval(in: scope) {
                Label(L("等待审批"), systemImage: "checkmark.shield").font(.headline)
                planDetails(approval.preview.plan)
                LabeledContent(L("风险"), value: ReviewLabels.risk(approval.preview.effectiveRisk))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    PrivilegeApprovalControls(approval: approval, now: context.date,
                                              feedback: model.feedback(for: approval),
                                              isCurrent: model.isCurrent && stillCurrent()) { decision in
                        Task {
                            await model.decide(approval, decision: decision, in: scope, adapter: adapter,
                                               stillCurrent: stillCurrent)
                        }
                    }
                }
                .id(approval.planID)
            } else if let prompt = row.pendingPrompt(in: scope) {
                Label(prompt.title, systemImage: "lock.shield").font(.headline)
                planDetails(prompt.plan)
                if let approval = row.task.approval {
                    Text(approval == .userApproved ? L("已批准 · 等待身份验证") : L("完全放行 · 已跳过审批"))
                        .foregroundStyle(.secondary)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    PrivilegePromptControls(prompt: prompt, credentialState: row.savedCredential,
                                            deadline: row.deadline(for: prompt), now: context.date,
                                            feedback: model.feedback(for: prompt),
                                            isCurrent: model.isCurrent && stillCurrent(),
                                            savedChoice: savedAdapter == nil ? nil : row.offerSavedPassword(for: prompt)) { value, save, overwrite in
                        Task {
                            await model.answer(value, save: save, confirmedReplacement: overwrite,
                                               for: prompt, in: scope, adapter: adapter, stillCurrent: stillCurrent)
                        }
                    } useSaved: {
                        guard let savedAdapter else { return }
                        Task {
                            await model.useSavedPassword(for: prompt, in: scope, adapter: savedAdapter,
                                                         stillCurrent: stillCurrent)
                        }
                    } cancel: {
                        Task {
                            await model.cancel(prompt, in: scope, adapter: adapter, stillCurrent: stillCurrent)
                        }
                    }
                }
                .id(prompt.binding)
            } else {
                Label(row.task.statusLabel, systemImage: "list.bullet.rectangle").font(.headline)
                if let plan = row.prompt?.plan ?? row.approval?.preview.plan { planDetails(plan) }
                if let result = row.task.result {
                    LabeledContent(L("退出码"), value: String(result.exitCode))
                }
                if let detail = row.task.errorLabel {
                    Text(detail).foregroundStyle(.secondary)
                }
            }
            Text(L("任务 \(row.id)"))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .accessibilityIdentifier("privilege-task-id")
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(NativeAppColors.card, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(model.locatedTask == row.id ? NativeAppColors.accent : NativeAppColors.line)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("privilege-task-" + row.id)
    }

    private func planDetails(_ plan: PrivilegeOperationPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(L("主机"), value: plan.host)
            LabeledContent(L("登录用户"), value: plan.loginAccount)
            if let target = plan.identity.targetAccount, let method = plan.identity.method {
                LabeledContent(L("目标账户"), value: "\(target) · \(method.rawValue)")
            }
            LabeledContent(L("来源"), value: plan.source)
            if let reason = plan.reason { LabeledContent(L("原因"), value: reason) }
            if let change = plan.changeID { LabeledContent(L("变更编号"), value: change) }
            if let impact = plan.sideEffect { LabeledContent(L("影响"), value: impact) }
            Text(plan.command)
                .font(.caption.monospaced())
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityLabel(L("操作 \(plan.command)"))
        }
    }
}

private struct PrivilegeApprovalControls: View {
    let approval: DesktopPrivilegeApproval
    let now: Date
    let feedback: PrivilegeDesktopModel.Feedback?
    let isCurrent: Bool
    let decide: (ApprovalNotificationDecision) -> Void
    @State private var decision: ApprovalNotificationDecision?

    private var canDecide: Bool { isCurrent && now < approval.expiresAt && feedback == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PrivilegeDeadline(end: approval.expiresAt, now: now)
            if let feedback { Text(feedback.label).foregroundStyle(.secondary) }
            if canDecide {
                HStack {
                    Button(L("拒绝"), role: .destructive) { decision = .reject }
                        .accessibilityIdentifier("privilege-approval-reject")
                    Spacer()
                    Button(L("批准")) { decision = .approve }
                        .accessibilityIdentifier("privilege-approval-approve")
                }
            }
        }
        .confirmationDialog(L("确认审批决定？"), isPresented: Binding(
            get: { decision != nil }, set: { if !$0 { decision = nil } }
        ), presenting: decision) { frozen in
            Button(frozen == .approve ? L("批准") : L("拒绝"), role: frozen == .reject ? .destructive : nil) {
                decision = nil
                if canDecide { decide(frozen) }
            }
            Button(L("返回"), role: .cancel) {}
        } message: { _ in
            Text(approval.preview.plan.host + " · " + approval.preview.plan.command)
        }
        .onChange(of: canDecide) { _, allowed in if !allowed { decision = nil } }
    }
}

private struct PrivilegePromptControls: View {
    let prompt: DesktopPrivilegePrompt
    let credentialState: PrivilegeCredentialState?
    let deadline: Date
    let now: Date
    let feedback: PrivilegeDesktopModel.Feedback?
    let isCurrent: Bool
    let savedChoice: DesktopPrivilegePrompt.SaveTarget?
    let submit: (String, Bool, Bool) -> Void
    let useSaved: () -> Void
    let cancel: () -> Void
    @State private var value = ""
    @State private var save = false
    @State private var confirmingReplacement = false

    private var canAnswer: Bool { isCurrent && now < deadline && feedback == nil }
    private var saveTarget: DesktopPrivilegePrompt.SaveTarget? {
        prompt.offeredSaveTarget(credentialState: credentialState)
    }
    private var needsReplacementConfirmation: Bool { credentialState != .notConfigured }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            PrivilegeDeadline(end: deadline, now: now)
            if let feedback {
                Text(feedback.label).foregroundStyle(.secondary)
                    .accessibilityIdentifier("privilege-answer-state")
            }
            if canAnswer {
                if let savedChoice {
                    Button(savedChoice.useLabel) {
                        clear()
                        useSaved()
                    }
                    .accessibilityIdentifier("privilege-use-saved-password")
                }
                SecureField(prompt.inputTitle, text: $value)
                    .accessibilityIdentifier("privilege-answer")
                if let saveTarget {
                    Toggle(saveTarget.writeLabel, isOn: $save)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("privilege-save-answer")
                    if save && needsReplacementConfirmation {
                        Label(credentialState == .configured ? L("已有保存值。继续后，将在验证成功时替换。")
                              : L("验证成功后会替换已有的密码（如有）。"), systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack {
                    Button(L("取消任务"), role: .destructive) {
                        clear()
                        cancel()
                    }
                    .accessibilityIdentifier("privilege-cancel-task")
                    Spacer()
                    Button(L("验证并继续")) {
                        if save && saveTarget != nil && needsReplacementConfirmation {
                            confirmingReplacement = true
                        } else {
                            send(confirmedReplacement: false)
                        }
                    }
                    .disabled(value.isEmpty)
                    .accessibilityIdentifier("privilege-submit-answer")
                }
            }
        }
        .confirmationDialog(credentialState == .configured ? L("替换此主机已保存的密码？") : L("允许替换此主机的密码？"),
                            isPresented: $confirmingReplacement) {
            Button(L("验证并在成功后替换")) { send(confirmedReplacement: true) }
            Button(L("返回"), role: .cancel) {}
        } message: {
            Text(saveTarget?.writeLabel ?? "")
        }
        .onChange(of: canAnswer) { _, allowed in if !allowed { clear() } }
        .onChange(of: credentialState) { _, _ in
            save = false
            confirmingReplacement = false
        }
        .onDisappear { clear() }
    }

    private func send(confirmedReplacement: Bool) {
        guard canAnswer, !value.isEmpty else { return }
        let answer = value
        let shouldSave = save && saveTarget != nil
        clear()
        submit(answer, shouldSave, confirmedReplacement)
    }

    private func clear() {
        value = ""
        save = false
        confirmingReplacement = false
    }
}

private struct PrivilegeDeadline: View {
    let end: Date
    let now: Date

    var body: some View {
        if end <= now {
            Text(L("已到截止时间，等待任务更新。")).foregroundStyle(.orange)
        } else {
            let seconds = Int(ceil(end.timeIntervalSince(now)))
            let time = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            Text(L("剩余 \(time)"))
                .monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

private extension DesktopPrivilegePrompt {
    var title: String {
        if challenge == .oneTimeCode { return L("需要一次性验证码") }
        if plan.identity.method == .sudo { return L("需要 sudo 身份验证") }
        if plan.identity.method == .su, let target = plan.identity.targetAccount {
            return L("需要 \(target) 的 su 密码")
        }
        return L("需要登录账户密码")
    }

    var inputTitle: String {
        if challenge == .oneTimeCode { return L("一次性验证码") }
        if plan.identity.method == .su { return L("目标账户密码") }
        if saveTarget == .loginPassword || plan.identity.mode == .login { return L("登录账户密码") }
        return L("密码")
    }
}

extension PrivilegeTask {
    var statusLabel: String {
        if outcomeUnknown || commandStarted == .unknown || status == .unknown { return L("远端结果未知") }
        switch status {
        case .queued: return L("排队中")
        case .waitingApproval: return L("等待审批")
        case .running:
            switch phase {
            case .connecting: return L("正在连接")
            case .authenticating: return L("正在验证身份")
            case .waitingUser: return L("等待身份验证")
            case .executing: return L("业务命令正在执行")
            case nil: return L("运行中")
            }
        case .cancelling: return L("正在取消")
        case .succeeded: return L("执行完成")
        case .failed: return L("执行失败")
        case .rejected: return L("已拒绝")
        case .timedOut: return L("已超时")
        case .cancelled: return L("已取消")
        case .unknown: return L("远端结果未知")
        }
    }

    var errorLabel: String? {
        if outcomeUnknown || commandStarted == .unknown || status == .unknown {
            return L("无法确认业务命令是否执行。请查询原任务。")
        }
        return switch errorCode {
        case "approval_rejected": L("用户已拒绝审批。")
        case "approval_expired": L("审批已过期。")
        case "auth_expired": L("身份验证已过期。")
        case "authentication_failed": L("远端身份验证失败。")
        case "ssh_auth_failed": L("SSH 登录失败。")
        case "plan_changed": L("操作计划已变化。")
        case "unsupported_operation": L("该服务不支持此操作。")
        case "policy_denied": L("执行策略已拒绝此操作。")
        case "gate_paused": L("执行已暂停。")
        case "rate_limited": L("请求超过执行限额。")
        case "command_blocked": L("命令已被阻止。")
        case "operation_cancelled": L("任务已取消。")
        case nil: nil
        case let code?: code
        }
    }
}
