import SwiftUI

/// Settings → 安全: audit/log redaction rules and the clipboard redaction
/// explanation (PM22 B + E).
///
/// Audit redaction rules (`/redact/rules`) are a different rule set from the
/// clipboard rules behind `POST /redact/clipboard` (`copy_redact_rules.json`);
/// this view never substitutes one for the other.
struct SecuritySettingsView: View {
    @Bindable var workspace: Workspace
    private var store: RulesStore { workspace.rules }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                redactionSection
                if workspace.remoteServiceName == nil {
                    Divider()
                    clipboardSection
                }
            }
            .padding(14)
        }
        .background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadRedactRules()
        }
        .confirmationDialog(
            store.pendingConfirmation?.title ?? L("确认操作？"),
            isPresented: Binding(
                get: {
                    guard let action = store.pendingConfirmation?.action else { return false }
                    switch action {
                    case .deleteRedact, .resetRedact: return true
                    default: return false
                    }
                },
                set: { if !$0 { store.cancelConfirmation() } }),
            presenting: store.pendingConfirmation
        ) { plan in
            Button(plan.confirmTitle, role: plan.isDestructive ? .destructive : nil) {
                Task { await store.confirmPending() }
            }
            .accessibilityIdentifier("security-redact-confirm")
            Button(L("取消"), role: .cancel) { store.cancelConfirmation() }
                .accessibilityIdentifier("security-redact-cancel")
        } message: { plan in
            Text(workspace.settingsConfirmation(plan.message))
        }
    }

    @ViewBuilder private var redactionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("审计与日志脱敏规则")).font(.headline)
                Spacer()
            }
            Text(L("这些规则在 daemon 写入审计记录、日志、Webhook 通知与剧本结果前替换敏感内容。规则的模式为正则表达式并作为规则标识；替换文本按字面使用（不展开捕获组），留空表示删除匹配内容。保存后 daemon 返回完整规则列表作为回读。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            switch store.redactStatus {
            case .unknown:
                ProgressView().controlSize(.small)
            case .unsupported, .unauthorized, .offline, .failed:
                HStack(spacing: 8) {
                    Label(store.redactError ?? store.redactStatus.message(subject: L("脱敏规则")) ?? L("无法读取脱敏规则。"),
                          systemImage: "info.circle")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("重试")) { Task { await store.loadRedactRules(force: true) } }
                        .font(.caption)
                        .accessibilityIdentifier("security-redact-retry")
                }
                .accessibilityIdentifier("security-redact-unavailable")
            case .ready:
                redactionReady
            }
        }
    }

    @ViewBuilder private var redactionReady: some View {
        HStack(spacing: 8) {
            Button(L("新增规则")) { store.beginAddRedactRule() }
                .disabled(store.busy != nil || store.redactEditor != nil)
                .accessibilityIdentifier("security-redact-add")
            Button(L("恢复默认规则…")) { store.beginResetRedactRules() }
                .disabled(store.busy != nil || store.redactEditor != nil)
                .accessibilityIdentifier("security-redact-reset")
            Button {
                Task { await store.loadRedactRules(force: true) }
            } label: {
                Label(L("刷新"), systemImage: "arrow.clockwise")
            }
            .disabled(store.busy != nil || store.redactLoading)
            .accessibilityIdentifier("security-redact-refresh")
            if store.redactLoading || store.busy != nil {
                ProgressView().controlSize(.small)
            }
            Spacer()
        }
        Notice(message: store.redactNotice, error: false, identifier: "security-redact-notice")
        Notice(message: store.redactError, error: true, identifier: "security-redact-error")
        if store.redactRules.isEmpty {
            Label(L("脱敏规则集为空：审计、日志、Webhook 与剧本结果不会隐藏任何敏感信息。"), systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("security-redact-empty-warning")
        }
        if let draft = store.redactEditor {
            redactEditor(draft)
        }
        ForEach(store.redactRules) { rule in
            redactRow(rule)
        }
        if store.redactRules.isEmpty && store.redactEditor == nil {
            Text(L("当前没有脱敏规则。可新增规则或恢复默认规则集。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("security-redact-empty")
        }
    }

    private func redactEditor(_ draft: RedactEditorDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(draft.isNew ? L("新增脱敏规则") : L("编辑脱敏规则"))
                .font(.callout.weight(.semibold))
            TextField(L("模式（正则表达式，同时作为规则标识）"), text: Binding(
                get: { store.redactEditor?.pattern ?? "" },
                set: { store.setRedactDraft(pattern: $0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(store.busy != nil)
                .accessibilityIdentifier("security-redact-editor-pattern")
            TextField(L("替换为（字面文本，可留空）"), text: Binding(
                get: { store.redactEditor?.replacement ?? "" },
                set: { store.setRedactDraft(replacement: $0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(store.busy != nil)
                .accessibilityIdentifier("security-redact-editor-replacement")
            if !draft.isNew {
                Text(L("修改模式将重命名该规则；原规则会被替换。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let error = store.redactEditorError {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("security-redact-editor-error")
            }
            HStack(spacing: 8) {
                Button(L("保存规则")) { Task { await store.saveRedactEditor() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("security-redact-save")
                Button(L("取消")) { store.cancelRedactEditor() }
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("security-redact-editor-cancel")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("security-redact-editor")
    }

    private func redactRow(_ rule: RedactRuleInfo) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(rule.pattern)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(2)
                if rule.isBuiltin {
                    Text(L("内置")).font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                Button(L("编辑")) { store.beginEditRedactRule(rule) }
                    .disabled(store.busy != nil || store.redactEditor != nil)
                    .accessibilityIdentifier("security-redact-edit")
                Button(L("删除…"), role: .destructive) { store.beginDeleteRedactRule(rule) }
                    .disabled(store.busy != nil || store.redactEditor != nil)
                    .accessibilityIdentifier("security-redact-delete")
            }
            Text(L("替换为：\(rule.replacement.isEmpty ? L("（删除匹配内容）") : rule.replacement)"))
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("security-redact-rule-\(rule.pattern)")
    }

    @ViewBuilder private var clipboardSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("终端复制脱敏")).font(.headline)
            if store.supportsClipboardRedaction {
                Text(L("终端选区复制会先发送到 daemon 的复制脱敏接口（POST /redact/clipboard），使用独立的复制脱敏规则文件 copy_redact_rules.json（与上面的审计脱敏规则是两套规则）。只有脱敏成功后才写入系统剪贴板。\n\n接口失败、规则损坏、daemon 不可用或所选文本超过 1 MiB 时，不会把原文写入剪贴板，原有剪贴板内容保持不变，并在底栏提示原因。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("security-clipboard-state")
            } else {
                Label(L("当前 daemon 不支持复制脱敏（redact.clipboard）。终端复制将被拒绝，不会把选中的原文写入剪贴板；终端显示、输入与其他功能不受影响。请更新 daemon。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("security-clipboard-unsupported")
            }
        }
    }
}

private struct Notice: View {
    let message: String?
    let error: Bool
    let identifier: String

    var body: some View {
        if let message, !message.isEmpty {
            Text(message)
                .font(.caption)
                .foregroundStyle(error ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }
}
