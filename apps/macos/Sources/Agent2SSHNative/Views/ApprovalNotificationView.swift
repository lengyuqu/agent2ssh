import SwiftUI

struct ApprovalNotificationBanner: View {
    let request: Approval
    let shortcutsAvailable: Bool
    var busy: Bool
    let open: (ApprovalNotificationDecision?) -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "bell.badge")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Button {
                open(nil)
            } label: {
                Text(L("待审批 · \(request.host)"))
                    .lineLimit(1)
            }
            .accessibilityIdentifier("approval-notification-open")
            if shortcutsAvailable {
                Button(L("批准")) { open(.approve) }
                    .disabled(busy)
                    .accessibilityIdentifier("approval-notification-approve")
                Button(L("拒绝"), role: .destructive) { open(.reject) }
                    .disabled(busy)
                    .accessibilityIdentifier("approval-notification-reject")
            }
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .accessibilityLabel(L("关闭审批通知"))
            }
            .accessibilityIdentifier("approval-notification-dismiss")
        }
        .buttonStyle(.borderless)
        .padding(9)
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
    var serviceName: String? = nil
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(plan.decision.reviewTitle).font(.headline)
            if let serviceName {
                Text(L("远程服务 · \(serviceName)"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-workflow-decision-service")
            } else {
                LabeledContent(L("来源服务"), value: L("本机"))
            }
            Text(L("请核对请求内容，再提交决定。"))
            ApprovalReviewDetails(request: plan.request, commandID: "approval-notification-command")
            HStack {
                Spacer()
                Button(L("取消"), role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval-notification-cancel")
                Button(plan.decision.approve ? L("确认批准") : L("确认拒绝"),
                       role: plan.decision.approve ? nil : .destructive, action: confirm)
                    .accessibilityIdentifier("approval-notification-confirm")
            }
        }
        .padding(20)
        .frame(minWidth: 390, idealWidth: 470)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("approval-notification-review")
    }
}

struct ApprovalReviewDetails: View {
    let request: Approval
    let commandID: String

    var body: some View {
        LabeledContent(L("主机"), value: request.host)
        if let address = request.context?.hostAddress {
            LabeledContent(L("地址"), value: address)
        }
        if let source = request.context?.source {
            LabeledContent(L("来源"), value: source)
        }
        LabeledContent(L("风险"), value: ReviewLabels.risk(request.riskLevel))
        if let policy = request.context?.riskDetails?.matchedPolicy {
            Text(L("策略  \(policy)"))
        }
        if request.context?.riskDetails?.riskUnclassified == true {
            Text(L("当前命令语言未经过风险分类"))
                .foregroundStyle(.orange)
        }
        if let expiry = request.expiresAt {
            LabeledContent(L("有效期"), value: expiry.formatted(date: .abbreviated, time: .standard))
        }
        if let reason = request.context?.reason {
            LabeledContent(L("原因"), value: reason)
        }
        if let changeId = request.context?.changeId {
            LabeledContent(L("变更编号"), value: changeId)
        }
        LabeledContent(L("请求 ID"), value: request.id)
        Text(L("命令")).font(.caption)
        ScrollView([.vertical, .horizontal]) {
            Text(request.command)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .accessibilityIdentifier(commandID)
        }
        .frame(minHeight: 48, idealHeight: 100, maxHeight: 180)
    }
}
