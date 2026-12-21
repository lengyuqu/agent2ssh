import SwiftUI

/// Settings → 通知: daemon webhook configuration (PM22 C).
///
/// The saved secret is never displayed: the editor starts blank, leaving it
/// blank keeps the stored secret (sent back internally because `PUT
/// /webhook/config` replaces the whole file), typing replaces it and an
/// explicit toggle clears it. The macOS in-app notification switch remains on
/// the 诊断 page; this page is the daemon's outbound webhook.
struct NotificationWebhookSettingsView: View {
    @Bindable var workspace: Workspace
    private var store: RulesStore { workspace.rules }

    var body: some View {
        Group {
            switch store.webhookStatus {
            case .unknown:
                ProgressView(L("正在读取 Webhook 配置…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
.background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadWebhook()
        }
    }

    private func unavailable(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier(identifier)
    }

    private var ready: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(L("Webhook 在审批请求、执行结束或异常时向指定 URL 发送通知；设置密钥后 daemon 会附带 HMAC 签名。已保存的密钥不会回显：留空保持不变，填写则替换。"))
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
                            Text(known?.detail ?? L("daemon 事件 \(id)")).font(.caption2).foregroundStyle(.secondary)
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
                if store.webhookDirty {
                    Label(L("有未保存的修改"), systemImage: "pencil.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("webhook-dirty")
                }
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
                        Task { await store.loadWebhook(force: true) }
                    } label: {
                        Label(L("刷新"), systemImage: "arrow.clockwise")
                    }
                    .disabled(store.busy != nil || store.webhookLoading)
                    .accessibilityIdentifier("webhook-refresh")
                    if store.busy == .webhookSave || store.webhookLoading {
                        ProgressView().controlSize(.small)
                            .accessibilityIdentifier("webhook-busy")
                    }
                }
                Text(L("macOS 系统通知开关位于「诊断」页；这里配置的是 daemon 发往外部 URL 的 Webhook。"))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
        }
    }
}
