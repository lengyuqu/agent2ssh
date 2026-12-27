import SwiftUI

/// Settings → 终端: terminal highlight rules (PM22 D).
///
/// Rules are stored by the daemon and applied only in the client's rendering
/// layer (cell background tinting). The VT output bytes and the selection/copy
/// text are never changed. Regex and colour mistakes are reported before any
/// request; the daemon itself deliberately leaves regex syntax to the client.
struct TerminalRulesSettingsView: View {
    @Bindable var workspace: Workspace
    private var store: RulesStore { workspace.rules }

    var body: some View {
        Group {
            switch store.highlightStatus {
            case .unknown:
                ProgressView(L("正在读取终端高亮规则…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("highlight-loading")
            case .unsupported:
                unavailable(store.highlightStatus.message(subject: L("终端高亮规则")) ?? L("当前 daemon 不支持终端高亮规则。"),
                            identifier: "highlight-unsupported")
            case .unauthorized:
                unavailable(store.highlightStatus.message(subject: L("终端高亮规则")) ?? L("当前令牌无权使用终端高亮规则。"),
                            identifier: "highlight-unauthorized")
            case .offline, .failed:
                VStack(spacing: 8) {
                    unavailable(store.highlightError ?? L("无法读取终端高亮规则。"), identifier: "highlight-failed")
                    Button(L("重试")) { Task { await store.loadHighlightRules(force: true) } }
                        .accessibilityIdentifier("highlight-retry")
                }
            case .ready:
                ready
            }
        }
.background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadHighlightRules()
        }
        .confirmationDialog(
            store.pendingConfirmation?.title ?? L("确认操作？"),
            isPresented: Binding(
                get: {
                    guard let action = store.pendingConfirmation?.action else { return false }
                    switch action {
                    case .deleteHighlight, .resetHighlight: return true
                    default: return false
                    }
                },
                set: { if !$0 { store.cancelConfirmation() } }),
            presenting: store.pendingConfirmation
        ) { plan in
            Button(plan.confirmTitle, role: plan.isDestructive ? .destructive : nil) {
                Task { await store.confirmPending() }
            }
            .accessibilityIdentifier("highlight-confirm")
            Button(L("取消"), role: .cancel) { store.cancelConfirmation() }
                .accessibilityIdentifier("highlight-cancel")
        } message: { plan in
            Text(workspace.settingsConfirmation(plan.message))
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
            VStack(alignment: .leading, spacing: 10) {
                Text(L("高亮规则只改变客户端终端的显示：匹配到的文本以规则颜色着色，不修改远端原始输出、审计内容或复制到剪贴板的文本。规则修改会立即保存到 daemon 并更新现有终端视图。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button(L("新增规则")) { store.beginAddHighlightRule() }
                        .disabled(store.busy != nil || store.highlightEditor != nil)
                        .accessibilityIdentifier("highlight-add")
                    Button(L("恢复默认规则…")) { store.beginResetHighlightRules() }
                        .disabled(store.busy != nil || store.highlightEditor != nil)
                        .accessibilityIdentifier("highlight-reset")
                    Button {
                        Task { await store.loadHighlightRules(force: true) }
                    } label: {
                        Label(L("刷新"), systemImage: "arrow.clockwise")
                    }
                    .disabled(store.busy != nil || store.highlightLoading)
                    .accessibilityIdentifier("highlight-refresh")
                    if store.highlightLoading || store.busy != nil {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                if let error = store.highlightError {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("highlight-error")
                }
                if let notice = store.highlightNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("highlight-notice")
                }
                if let draft = store.highlightEditor {
                    editor(draft)
                }
                if store.highlightRules.isEmpty && store.highlightEditor == nil {
                    Text(L("没有高亮规则。可新增规则或恢复默认规则集。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("highlight-empty")
                }
                ForEach(store.highlightRules) { rule in
                    row(rule)
                }
            }
            .padding(14)
        }
    }

    private func editor(_ draft: HighlightEditorDraft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(draft.isNew ? L("新增高亮规则") : L("编辑高亮规则")).font(.callout.weight(.semibold))
            TextField(L("关键词或正则表达式"), text: Binding(
                get: { store.highlightEditor?.keyword ?? "" },
                set: { store.setHighlightDraft(keyword: $0) }))
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(store.busy != nil)
                .accessibilityIdentifier("highlight-editor-keyword")
            TextField(L("规则名称（最多 100 字符）"), text: Binding(
                get: { store.highlightEditor?.name ?? "" },
                set: { store.setHighlightDraft(name: $0) }))
                .textFieldStyle(.roundedBorder)
                .disabled(store.busy != nil)
                .accessibilityIdentifier("highlight-editor-name")
            HStack(spacing: 8) {
                TextField("#RRGGBB", text: Binding(
                    get: { store.highlightEditor?.color ?? "" },
                    set: { store.setHighlightDraft(color: $0) }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 120)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-editor-color")
                if let color = HighlightColor(hex: draft.color) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(red: color.red, green: color.green, blue: color.blue))
                        .frame(width: 32, height: 20)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.4)))
                    Text(L("预览")).font(.caption2).foregroundStyle(.secondary)
                } else if !draft.color.isEmpty {
                    Text(L("颜色必须是 #RRGGBB 格式")).font(.caption2).foregroundStyle(.orange)
                        .accessibilityIdentifier("highlight-color-invalid")
                }
                Spacer()
            }
            HStack(spacing: 12) {
                Toggle(L("启用"), isOn: Binding(
                    get: { store.highlightEditor?.enabled ?? true },
                    set: { store.setHighlightDraft(enabled: $0) }))
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-editor-enabled")
                Toggle(L("按正则匹配"), isOn: Binding(
                    get: { store.highlightEditor?.isRegex ?? true },
                    set: { store.setHighlightDraft(isRegex: $0) }))
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-editor-regex")
                Toggle(L("区分大小写"), isOn: Binding(
                    get: { store.highlightEditor?.isCaseSensitive ?? false },
                    set: { store.setHighlightDraft(isCaseSensitive: $0) }))
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-editor-case")
            }
            .toggleStyle(.checkbox).font(.caption)
            if let error = store.highlightEditorError {
                Text(error).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("highlight-editor-error")
            }
            HStack(spacing: 8) {
                Button(L("保存规则")) { Task { await store.saveHighlightEditor() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-save")
                Button(L("取消")) { store.cancelHighlightEditor() }
                    .disabled(store.busy != nil)
                    .accessibilityIdentifier("highlight-editor-cancel")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("highlight-editor")
    }

    private func row(_ rule: HighlightRule) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Toggle("", isOn: Binding(
                get: { rule.enabled },
                set: { _ in Task { await store.toggleHighlightRule(rule) } }))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .disabled(store.busy != nil || store.highlightEditor != nil)
                .help(rule.enabled ? L("停用规则") : L("启用规则"))
                .accessibilityIdentifier("highlight-toggle-\(rule.keyword)")
            RoundedRectangle(cornerRadius: 4)
                .fill(color(for: rule.color))
                .frame(width: 18, height: 18)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.3)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.name).font(.callout.weight(.medium))
                    if !rule.enabled {
                        Text(L("已停用")).font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                    if rule.isCaseSensitive {
                        Text(L("区分大小写")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text(L("模式：\(rule.keyword) · 颜色：\(rule.color)"))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button(L("编辑")) { store.beginEditHighlightRule(rule) }
                .disabled(store.busy != nil || store.highlightEditor != nil)
                .accessibilityIdentifier("highlight-edit")
            Button(L("删除…"), role: .destructive) { store.beginDeleteHighlightRule(rule) }
                .disabled(store.busy != nil || store.highlightEditor != nil)
                .accessibilityIdentifier("highlight-delete")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("highlight-rule-\(rule.keyword)")
    }

    private func color(for hex: String) -> Color {
        if let color = HighlightColor(hex: hex) {
            return Color(red: color.red, green: color.green, blue: color.blue)
        }
        return Color.secondary
    }
}
