import SwiftUI

/// Settings → 通知: daemon webhook configuration, synthetic test and delivery
/// status (F57 / M04).
///
/// The saved secret is never displayed: the editor starts blank, leaving it
/// blank keeps the stored secret, typing replaces it and an explicit toggle
/// clears it. `webhook.test` and `webhook.status` are
/// negotiated independently, so an older daemon can still edit its saved
/// configuration. The local settings window puts system notifications above
/// the daemon's outbound webhook. The remote service panel uses just the webhook.
struct NotificationWebhookSettingsView: View {
    @Bindable var workspace: Workspace
    var includesSystemNotifications = false
    private var store: RulesStore { workspace.rules }
    private var webhookOnline: Bool { !includesSystemNotifications || workspace.available }

    var body: some View {
        SettingsScrollReader {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if includesSystemNotifications {
                        SystemNotificationSettings(workspace: workspace)
                            .settingsAnchor(.systemNotifications)
                    }
                    GroupBox {
                        webhookContent
                    } label: {
                        Text("Webhook")
                    }
                    .settingsAnchor(.webhook)
                }
                .padding(14)
            }
        }
        .background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadWebhook()
        }
        .onChange(of: webhookOnline) { _, online in
            if online { Task { await store.loadWebhook() } }
        }
        .sheet(item: Binding(
            get: { () -> RulesConfirmation? in
                guard let plan = store.pendingConfirmation, case .webhookTest = plan.action else { return nil }
                return plan
            },
            set: { if $0 == nil, case .webhookTest = store.pendingConfirmation?.action {
                store.cancelConfirmation()
            } }
        )) { plan in
            VStack(alignment: .leading, spacing: 16) {
                Text(plan.title).font(.headline)
                Text(workspace.settingsConfirmation(plan.message)).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { store.cancelConfirmation() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("webhook-test-cancel")
                    Button(plan.confirmTitle) { store.confirmWebhookTest(plan) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("webhook-test-confirm")
                }
            }
            .padding(22)
            .frame(width: 440)
        }
    }

    @ViewBuilder private var webhookContent: some View {
        if !webhookOnline {
            unavailable(L("daemon 未连接。"), identifier: "webhook-failed")
        } else {
            switch store.webhookStatus {
            case .unknown:
                ProgressView(L("正在读取 Webhook 配置…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("webhook-loading")
            case .unsupported:
                unavailable(store.webhookStatus.message(subject: L("Webhook 配置")) ?? L("当前 daemon 不支持 Webhook。"),
                            identifier: "webhook-unsupported")
            case .unauthorized:
                unavailable(store.webhookStatus.message(subject: L("Webhook 配置")) ?? L("当前令牌无权使用 Webhook。"),
                            identifier: "webhook-unauthorized")
            case .offline, .failed:
                VStack(spacing: 8) {
                    unavailable(store.webhookError ?? L("无法读取 Webhook 配置。"), identifier: "webhook-failed")
                    Button(L("重试")) { Task { await store.loadWebhook(force: true) } }
                        .accessibilityIdentifier("webhook-retry")
                }
            case .ready:
                ready
            }
        }
    }

    private func unavailable(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .accessibilityIdentifier(identifier)
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Webhook 在审批请求、执行结束、执行被阻止、异常或诊断错误时向指定 URL 发送通知；设置密钥后 daemon 会附带 HMAC 签名。已保存的密钥不会回显：留空保持不变，填写则替换。测试只向已保存目标发送一次合成通知，不会自动重试。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LabeledContent("Webhook URL") {
                TextField("https://example.com/webhook", text: Binding(
                    get: { store.webhookURL }, set: { store.setWebhookURL($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webhook-url")
            }
            LabeledContent(L("签名密钥")) {
                SecureField(store.webhookSecretConfigured ? L("已保存，留空保留") : L("可选"), text: Binding(
                    get: { store.webhookSecretInput }, set: { store.setWebhookSecretInput($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webhook-secret")
            }
            Text(store.webhookSecretConfigured
                 ? L("已保存密钥（不会回显）。留空保持不变；填写则替换。")
                 : L("尚未设置签名密钥。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("webhook-secret-state")
            if store.webhookSecretConfigured {
                Toggle(L("保存后清除已保存的密钥"), isOn: Binding(
                    get: { store.webhookClearSecret }, set: { store.setWebhookClearSecret($0) }))
                    .font(.caption)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webhook-clear-secret")
            }
            Text(L("事件类型")).font(.callout.weight(.medium))
            ForEach(store.webhookEventChoices, id: \.self) { id in
                let known = WebhookConfig.knownEvents.first(where: { $0.id == id })
                Toggle(isOn: Binding(
                    get: { store.webhookEvents.contains(id) },
                    set: { store.setWebhookEvent(id, enabled: $0) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(known?.title ?? id).font(.callout)
                        Text(known?.detail ?? L("daemon 事件 \(id)（已保存，保留）"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .disabled(store.busy != nil)
                .accessibilityIdentifier("webhook-event-\(id)")
            }
            if store.webhookEvents.isEmpty {
                Text(L("未选择任何事件时，Webhook 不会发送通知。"))
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("webhook-no-events")
            }
            if let revision = store.webhook?.revision {
                Text(L("配置修订：\(WebhookPresentation.revisionPrefix(revision))（与 daemon 实例修订分开；保存后变更，旧测试与状态不会覆盖新配置）"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webhook-revision")
            }
            if store.webhookDirty {
                Label(L("草稿已修改但尚未保存：测试只使用已保存的目标，请先保存配置。"), systemImage: "pencil.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webhook-dirty")
            }
            capabilityNote
            if let error = store.webhookError {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webhook-error")
            }
            if let notice = store.webhookNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("webhook-notice")
            }
            HStack(spacing: 8) {
                Button(L("保存 Webhook 配置")) { Task { await store.saveWebhook() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("webhook-save")
                Button {
                    store.beginWebhookTest()
                } label: {
                    Label(L("发送测试投递…"), systemImage: "paperplane")
                }
                .disabled(!store.webhookTestCapable || store.busy != nil)
                .help(L("向已保存的目标发送一次标识为测试的合成通知（webhook_test），发送前需确认配置修订"))
                .accessibilityIdentifier("webhook-test")
                Button {
                    Task { await store.loadWebhook(force: true) }
                } label: {
                    Label(L("刷新"), systemImage: "arrow.clockwise")
                }
                .disabled(store.busy != nil || store.webhookLoading)
                .accessibilityIdentifier("webhook-refresh")
                if store.busy == .webhookSave || store.busy == .webhookTest || store.webhookLoading {
                    ProgressView().controlSize(.small)
                        .accessibilityIdentifier("webhook-busy")
                }
            }
            resultSurface(
                title: L("本次测试结果"),
                presentation: WebhookPresentation.describeTest(
                    record: store.webhookTestRecord,
                    configured: !(store.webhook?.url ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    notice: store.webhookTestNotice),
                identifier: "webhook-test-result")
            resultSurface(
                title: L("最近一次业务投递"),
                presentation: WebhookPresentation.describeBusiness(
                    status: store.webhookStatusView, config: store.webhook,
                    notice: store.webhookStatusNotice),
                identifier: "webhook-business-result")
        }
    }

    @ViewBuilder
    private var capabilityNote: some View {
        if !store.webhookTestCapable || !store.webhookStatusCapable {
            VStack(alignment: .leading, spacing: 2) {
                if !store.webhookTestCapable {
                    Text(L("当前 daemon 未声明 webhook.test（旧版本）：无法发送测试投递；配置保存仍可用。"))
                }
                if !store.webhookStatusCapable {
                    Text(L("当前 daemon 未声明 webhook.status（旧版本）：无法读取最近业务投递；配置保存仍可用。"))
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("webhook-capability")
        }
    }

    private func resultSurface(title: String,
                               presentation: (text: String, tone: WebhookResultTone),
                               identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.medium))
            Text(presentation.text)
                .accessibilityIdentifier(identifier)
                .font(.caption2)
                .foregroundStyle(toneColor(presentation.tone))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
    }

    private func toneColor(_ tone: WebhookResultTone) -> Color {
        switch tone {
        case .success: .green
        case .error: .red
        case .unknown: .orange
        case .muted: .secondary
        case .neutral: .primary
        }
    }
}

private struct SystemNotificationSettings: View {
    let workspace: Workspace
    @State private var notificationsOn = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L("用 macOS 通知提示新的审批与异常"), isOn: $notificationsOn)
                    .accessibilityIdentifier("settings-notifications-toggle")
                    .onChange(of: notificationsOn) { _, on in
                        guard on != workspace.notifier.enabled else { return }
                        Task {
                            await workspace.notifier.setEnabled(on)
                            notificationsOn = workspace.notifier.enabled
                        }
                    }
                    .onAppear { notificationsOn = workspace.notifier.enabled }
                if let reason = workspace.notifier.refusalReason {
                    Text(reason)
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-notifications-refusal")
                } else {
                    Text(L("通知正文不含命令或凭据。点按通知打开对应页面；审批快捷操作需要解锁，并在应用窗口中核对和确认。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !workspace.notifier.isAttached {
                    Text(L("当前会话没有可用的通知中心，无法投递系统通知；窗口内的待办与异常提示不受影响。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings-notifications-unavailable")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(L("系统通知"))
        }
    }
}
