import SwiftUI

enum ApprovalReviewTime: Equatable {
    case remaining(Int)
    case elapsed
    case unavailable

    init(request: Approval, now: Date) {
        guard let expiry = request.expiresAt else {
            self = .unavailable
            return
        }
        let seconds = ceil(expiry.timeIntervalSince(now))
        if seconds <= 0 {
            self = .elapsed
        } else {
            self = .remaining(seconds < Double(Int.max) ? Int(seconds) : Int.max)
        }
    }

    var title: String {
        switch self {
        case .remaining(let seconds): L("剩余 \(seconds.formatted()) 秒")
        case .elapsed: L("本地倒计时已结束")
        case .unavailable: L("有效期未知")
        }
    }
}

struct ApprovalNotificationBanner: View {
    let request: Approval
    let shortcutsAvailable: Bool
    var busy: Bool
    let open: (ApprovalNotificationDecision?) -> Void
    let dismiss: () -> Void
    var serviceName: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "bell.badge")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Button {
                    open(nil)
                } label: {
                    Text(L("待审批 · \(request.host)"))
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .help(L("待审批 · \(request.host)"))
                .accessibilityIdentifier("approval-notification-open")
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .accessibilityLabel(L("关闭审批通知"))
                }
                .accessibilityIdentifier("approval-notification-dismiss")
            }
            VStack(alignment: .leading, spacing: 2) {
                let origin = L("来源服务：\(serviceName ?? L("本机")) · 来源工具：\(request.context?.source ?? L("未记录"))")
                Text(origin)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(origin)
                let requestLabel = L("请求 ID \(request.id)")
                Text(requestLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(requestLabel)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(ApprovalReviewTime(request: request, now: context.date).title)
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if shortcutsAvailable {
                HStack(spacing: 10) {
                    Button(ApprovalNotificationDecision.approve.reviewTitle) { open(.approve) }
                        .accessibilityIdentifier("approval-notification-approve")
                    Button(ApprovalNotificationDecision.reject.reviewTitle, role: .destructive) { open(.reject) }
                        .accessibilityIdentifier("approval-notification-reject")
                }
                .disabled(busy)
            }
        }
        .buttonStyle(.borderless)
        .padding(9)
        .frame(maxWidth: 325, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-notification-banner")
    }
}

struct ApprovalNotificationConfirmation: View {
    let plan: ApprovalNotificationPlan
    let confirm: () -> Void
    let cancel: () -> Void

    // Keep the existing initializer for callers that already pass the alias.
    // The displayed and copied service comes from the frozen review plan.
    init(plan: ApprovalNotificationPlan, serviceName _: String? = nil,
         confirm: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.plan = plan
        self.confirm = confirm
        self.cancel = cancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(plan.automatic ? L("确认执行高风险命令？") : plan.decision.reviewTitle).font(.headline)
                Spacer()
                AgentReferenceButton(reference: .approval(plan.request, service: plan.serviceName),
                                     identifier: "approval-notification-copy-reference")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let serviceName = plan.serviceName {
                        Text(L("远程服务 · \(serviceName)"))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("remote-workflow-decision-service")
                    } else {
                        LabeledContent(L("来源服务"), value: L("本机"))
                    }
                    if plan.request.riskLevel == "blocked" && plan.decision.approve {
                        Label(L("极高风险。执行可能导致连接中断、服务停止或数据丢失。请核对目标和完整命令。"),
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(plan.decision.approve ? L("批准后，原请求可按现有执行规则继续处理。")
                         : L("拒绝后，原请求将因未获批准而被拦截。"))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    ApprovalReviewDetails(request: plan.request, commandID: "approval-notification-command")
                }
            }
            .frame(minHeight: 220, idealHeight: 350, maxHeight: 435)
            HStack {
                Spacer()
                Button(plan.automatic ? L("拒绝执行") : L("取消"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval-notification-cancel")
                Button(plan.decision.approve ? L("确认批准") : L("确认拒绝"),
                       role: plan.decision.approve && plan.request.riskLevel != "blocked" ? nil : .destructive, action: confirm)
                    .accessibilityIdentifier("approval-notification-confirm")
            }
        }
        .padding(20)
        .frame(minWidth: 320, idealWidth: 450)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-notification-review")
    }
}

struct ApprovalReviewDetails: View {
    let request: Approval
    let commandID: String

    var body: some View {
        field(L("请求 ID"), value: request.id)
        field(L("主机"), value: request.host)
        if let address = request.context?.hostAddress {
            field(L("地址"), value: address)
        }
        field(L("来源工具"), value: request.context?.source ?? L("未记录"))
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let time = ApprovalReviewTime(request: request, now: context.date)
            let expiration = request.expiresAt?.formatted(date: .abbreviated, time: .standard)
            LabeledContent(L("有效期")) {
                Text(time.title).monospacedDigit()
                    .foregroundStyle(time == .elapsed ? Color.orange : .secondary)
                    .help(expiration ?? time.title)
                    .accessibilityHint(expiration ?? "")
                    .accessibilityIdentifier("approval-review-expiration")
            }
        }
        field(L("风险"), value: request.riskLevel == "blocked" ? L("极高风险，需明确批准") : ReviewLabels.risk(request.riskLevel))
        if let policy = request.context?.riskDetails?.matchedPolicy {
            Text(L("策略  \(policy)"))
        }
        if request.context?.riskDetails?.riskUnclassified == true {
            Text(L("当前命令语言未经过风险分类"))
                .foregroundStyle(.orange)
        }
        if let reason = request.context?.reason {
            field(L("原因"), value: reason)
        }
        if let changeId = request.context?.changeId {
            field(L("变更编号"), value: changeId)
        }
        Text(L("原始命令")).font(.caption)
        ScrollView([.vertical, .horizontal]) {
            Text(request.command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .accessibilityIdentifier(commandID)
        }
        .frame(minHeight: 48, idealHeight: 100, maxHeight: 180)
    }

    private func field(_ title: String, value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}
