import AppKit
import SwiftUI

struct CredentialsView: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    private var store: CredentialStore { workspace.credentials }
    private var available: Bool { workspace.available }
    @State private var editor: Editor?

    private enum Editor: Identifiable, Equatable {
        case unlock(UnlockIntent)
        case changePassword
        case answer(AuthenticationPrompt)

        var id: String {
            switch self {
            case let .unlock(intent): intent.id
            case .changePassword: "change-password"
            case let .answer(prompt): prompt.id
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !available {
                    Label(L("等待本地 daemon"), systemImage: "circle.dotted")
                } else if !store.supported {
                    Label(L("当前 daemon 版本未声明凭据解锁能力。"), systemImage: "info.circle")
                    Text(L("可通过现有桌面版或 CLI 管理凭据。"))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    if layout.shown(.creds) { quickBar }
                    credentials
                    Divider()
                    prompts
                }
                if workspace.canCachePassphrase {
                    Divider()
                    PassphraseCacheView(workspace: workspace, revision: workspace.hostRevision)
                        .id(workspace.hostRevision)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
        }
        .sheet(item: activeEditor) { item in
            switch item {
            case let .unlock(intent):
                SecretEntrySheet(
                    title: intent.title, detail: nil, fieldLabel: L("主密码"),
                    confirmation: intent == .initialize, submitLabel: intent.title
                ) { store.unlock(intent, password: $0) }
            case .changePassword:
                SecretEntrySheet(
                    title: L("更改主密码"),
                    detail: L("共享 daemon 和已打开的 SSH 会话会继续运行。请重新加载其他客户端，并保留恢复旧备份需要的原主密码。"),
                    fieldLabel: L("新主密码"), confirmation: true, submitLabel: L("更改主密码")
                ) { store.changePassword($0) }
            case let .answer(prompt):
                SecretEntrySheet(
                    title: L("回答 SSH 提示"), detail: prompt.promptText, fieldLabel: L("一次性应答"),
                    confirmation: false, submitLabel: L("发送应答")
                ) { store.answer(prompt.nonce, value: $0) }
            }
        }
        .onChange(of: store.revision) { _, _ in editor = nil }
        .onChange(of: store.pending) { _, current in
            if case let .answer(prompt) = editor, !current.contains(prompt) {
                editor = nil
            }
        }
    }

    private var activeEditor: Binding<Editor?> {
        Binding(get: {
            guard available, store.supported else { return nil }
            switch editor {
            case let .unlock(intent): return store.status?.intent == intent ? editor : nil
            case .changePassword: return store.canChangePassword && store.status?.canRotate == true ? editor : nil
            case let .answer(prompt):
                return !store.promptReadFailed && store.pending.contains(prompt)
                    && store.answerStates[prompt.nonce] == nil ? editor : nil
            case nil: return nil
            }
        }, set: { editor = $0 })
    }

    /// The quick-jump row. Folding it hides only the shortcuts: the credential
    /// state, the pending-challenge count and the answer entry stay, and no
    /// fold ever unlocks, submits or moves focus into another request.
    private var quickBar: some View {
        HStack(spacing: 8) {
            Label(L("凭据"), systemImage: "lock.shield").font(.headline)
            if !store.pending.isEmpty {
                Text(L("\(store.pending.count) 个待应答提示"))
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("creds-pending-count")
            }
            Spacer()
            RegionFoldButton(region: .creds, shown: true) { layout.set(.creds, shown: false) }
        }
        .accessibilityIdentifier("creds-toolbar")
    }

    private var credentials: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label(store.status?.label ?? L("凭据状态未确认"),
                      systemImage: store.status?.ready == true ? "key" : "lock")
                    .font(.headline)
                    .accessibilityIdentifier("credential-status")
                Spacer()
                Button(L("刷新凭据"), systemImage: "arrow.clockwise") { store.refresh() }
                    .disabled(store.checkingStatus || store.unlocking)
                    .accessibilityIdentifier("credential-refresh")
            }
            if store.unlocking {
                ProgressView(L("正在处理主密码…")).controlSize(.small)
            } else if let intent = store.status?.intent {
                Button(intent.title) { editor = .unlock(intent) }
                    .accessibilityIdentifier("credential-open")
            } else if store.canChangePassword, store.status?.canRotate == true {
                Button(L("更改主密码…")) { editor = .changePassword }
                    .accessibilityIdentifier("credential-change-password")
            }
            if let message = store.unlockMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("credential-message")
            }
        }
    }

    private var prompts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("SSH 认证提示")).font(.headline)
            if store.promptReadFailed {
                Text(L("暂时无法读取提示，正在重新查询。"))
                    .foregroundStyle(.secondary)
            } else if store.pending.isEmpty {
                Text(L("没有等待应答的 SSH 提示。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("prompts-empty")
            } else {
                Text(L("请核对提示内容并手动选择。提示未关联主机，无法辨认来源时请等待该次认证结束。"))
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(store.pending) { prompt in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(prompt.promptText).fixedSize(horizontal: false, vertical: true)
                            Text(prompt.shortID).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 5)
                        Button(store.answerStates[prompt.nonce]?.label ?? L("回答")) { editor = .answer(prompt) }
                            .disabled(store.answerStates[prompt.nonce] != nil)
                            .accessibilityIdentifier("prompt-answer-\(prompt.shortID)")
                    }
                }
            }
            if let message = store.promptMessage {
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("prompt-message")
            }
        }
    }
}

private struct PassphraseCacheView: View {
    let workspace: Workspace
    let revision: UUID?
    @State private var rememberHost: Host?
    @State private var confirmingClear = false
    @State private var busy = false
    @State private var message: String?

    private var host: Host? {
        workspace.hosts.first { $0.name == workspace.selected && $0.canUsePath }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L("临时私钥口令")).font(.headline)
            Text(L("供共享 daemon 的新 SSH 认证使用，重启即清空。主机表单中的持久口令单独保存。"))
                .font(.callout).foregroundStyle(.secondary)
            Text(host.map { L("主机：\($0.name)") } ?? L("从左侧选中主机后可管理其临时口令。"))
                .accessibilityIdentifier("cache-selected-host")
            HStack {
                if let host {
                    Button(L("记忆口令…")) { rememberHost = host }
                        .accessibilityIdentifier("cache-remember")
                    Button(L("清除这台")) { change(.forget(host: host.name), success: L("已清除「\(host.name)」的临时口令。")) }
                        .accessibilityIdentifier("cache-forget")
                }
                Button(L("清空临时口令…")) { confirmingClear = true }
                    .accessibilityIdentifier("cache-clear")
            }
            .disabled(busy)
            if let message { Text(message).font(.callout).accessibilityIdentifier("cache-message") }
        }
        .sheet(item: $rememberHost) { host in
            SecretEntrySheet(
                title: L("为「\(host.name)」记忆口令"), detail: L("请填写其 SSH 私钥的口令。"),
                fieldLabel: L("私钥口令"), confirmation: false, submitLabel: L("记忆口令")
            ) { change(.remember(host: host.name, value: $0), success: L("已记忆「\(host.name)」的临时口令，可尝试新建连接。")) }
        }
        .alert(L("清空共享 daemon 的临时口令？"), isPresented: $confirmingClear) {
            Button(L("取消"), role: .cancel) {}
            Button(L("清空"), role: .destructive) {
                change(.clear, success: L("已清空 daemon 的临时口令。"))
            }
            .accessibilityIdentifier("cache-confirm-clear")
        } message: {
            Text(L("这会清除所有主机的临时私钥口令，影响使用同一 daemon 的客户端。已有连接继续使用，主机表单中保存的口令仍可用于新的认证。"))
        }
    }

    private func change(_ request: Workspace.PassphraseChange, success: String) {
        guard revision == workspace.hostRevision else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                try await workspace.changePassphrase(request, revision: revision)
                guard workspace.hostRevision == revision else { return }
                message = success
            } catch {
                guard workspace.hostRevision == revision else { return }
                if let error = error as? DaemonError, error.kind == .resultUnknown {
                    message = L("结果待确认。缓存中的口令无法查询，可用新连接核对实际认证。")
                } else {
                    message = error.localizedDescription
                }
            }
        }
    }
}

@MainActor
struct SecretEntrySheet: View {
    let title: String
    let detail: String?
    let fieldLabel: String
    let confirmation: Bool
    let submitLabel: String
    let submit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var primary = NSSecureTextField()
    @State private var repeated = NSSecureTextField()
    @State private var validation: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let detail { Text(detail).fixedSize(horizontal: false, vertical: true) }
            SecureEntry(field: primary, label: fieldLabel, identifier: "secret-primary")
            if confirmation {
                SecureEntry(field: repeated, label: L("再次输入主密码"), identifier: "secret-confirmation")
            }
            if let validation { Text(validation).foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                Button(L("取消")) {
                    clearFields()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("secret-cancel")
                Button(submitLabel) { submitEntry() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("secret-submit")
            }
        }
        .padding(18)
        .frame(width: 360)
        .onDisappear { clearFields() }
    }

    private func submitEntry() {
        let answer = primary.currentEditor()?.string ?? primary.stringValue
        let check = confirmation ? (repeated.currentEditor()?.string ?? repeated.stringValue) : answer
        clearFields()
        guard !answer.isEmpty else {
            validation = L("请输入\(fieldLabel)。")
            return
        }
        guard answer == check else {
            validation = L("两次输入的主密码不一致。")
            return
        }
        dismiss()
        submit(answer)
    }

    private func clearFields() {
        for field in [primary, repeated] {
            field.abortEditing()
            field.stringValue = ""
        }
    }
}

@MainActor
private struct SecureEntry: NSViewRepresentable {
    let field: NSSecureTextField
    let label: String
    let identifier: String

    func makeNSView(context: Context) -> NSSecureTextField {
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.setAccessibilityIdentifier(identifier)
        return field
    }
    func updateNSView(_ nsView: NSSecureTextField, context: Context) {}
}
