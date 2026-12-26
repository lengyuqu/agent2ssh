import SwiftUI

struct RemoteRegistryManagementView: View {
    let registry: RemoteRegistryStore
    let onChange: () -> Void

    var body: some View {
        GroupBox(L("远程服务配置")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button(L("刷新配置")) { Task { await registry.refresh() } }
                        .disabled(registry.busy)
                        .accessibilityIdentifier("remote-registry-refresh")
                    Button(L("新增远程服务…")) { registry.prepare(.add) }
                        .disabled(!registry.canEdit)
                        .accessibilityIdentifier("remote-registry-add")
                    if registry.busy { ProgressView().controlSize(.small) }
                }
                if let snapshot = registry.snapshot {
                    if snapshot.entries.isEmpty {
                        Text(L("remotes.toml 中没有配置远程服务。"))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("remote-registry-empty")
                    }
                    ForEach(snapshot.entries) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.alias)
                                    .accessibilityIdentifier("remote-registry-entry-\(entry.alias)")
                                Text(L("\(entry.origin ?? "—") · \(entry.credential.label)"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L("编辑…")) { registry.prepare(.edit, entry: entry) }
                                .disabled(!registry.canEdit)
                                .accessibilityIdentifier("remote-registry-edit-\(entry.alias)")
                            Button(L("删除…")) { registry.prepare(.delete, entry: entry) }
                                .disabled(!registry.canEdit)
                                .accessibilityIdentifier("remote-registry-delete-\(entry.alias)")
                        }
                    }
                } else if !registry.busy {
                    Text(L("刷新配置可读取本地 remotes.toml 并编辑远程服务。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let issue = registry.issue {
                    Text(issue.message).font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("remote-registry-error")
                }
                if let notice = registry.notice {
                    Text(notice).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-registry-notice")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(item: Binding(get: { registry.plan }, set: { if $0 == nil { registry.cancel() } })) { plan in
            RemoteRegistryEditor(plan: plan, registry: registry, onChange: onChange)
        }
    }
}

private struct RemoteRegistryEditor: View {
    let plan: RemoteRegistryStore.Plan
    let registry: RemoteRegistryStore
    let onChange: () -> Void
    @State private var alias: String
    @State private var url = ""
    @State private var mode: RemoteRegistryEdit.Credential.Mode
    @State private var token = ""
    @State private var variable = ""

    init(plan: RemoteRegistryStore.Plan, registry: RemoteRegistryStore, onChange: @escaping () -> Void) {
        self.plan = plan
        self.registry = registry
        self.onChange = onChange
        _alias = State(initialValue: plan.entry?.alias ?? "")
        _mode = State(initialValue: plan.operation == .add ? .environment : .keep)
    }

    private var title: String {
        switch plan.operation {
        case .add: L("新增远程服务")
        case .edit: L("编辑远程服务")
        case .delete: L("删除远程服务配置")
        }
    }

    private var canSubmit: Bool {
        guard !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if plan.operation == .delete { return true }
        if plan.operation == .add && url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        switch mode {
        case .keep: return true
        case .token: return !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .environment: return !variable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline).accessibilityIdentifier("remote-registry-editor")
            if plan.operation == .delete {
                Text(L("将从 remotes.toml 移除 \(alias)。远程服务继续运行。"))
            } else {
                TextField(L("服务别名"), text: $alias)
                    .accessibilityIdentifier("remote-registry-alias")
                TextField(plan.operation == .add ? L("服务 URL") : L("替换服务 URL（留空保留）"), text: $url)
                    .accessibilityIdentifier("remote-registry-url")
                if let origin = plan.entry?.origin {
                    Text(L("当前地址：\(origin)")).font(.caption).foregroundStyle(.secondary)
                }
                Picker(L("访问凭据"), selection: $mode) {
                    if plan.operation == .edit { Text(L("保留现有凭据")).tag(RemoteRegistryEdit.Credential.Mode.keep) }
                    Text(L("环境变量引用")).tag(RemoteRegistryEdit.Credential.Mode.environment)
                    Text(L("改用直接令牌")).tag(RemoteRegistryEdit.Credential.Mode.token)
                }
                .accessibilityIdentifier("remote-registry-credential-mode")
                switch mode {
                case .environment:
                    TextField(L("环境变量名称"), text: $variable)
                        .accessibilityIdentifier("remote-registry-token-env")
                case .token:
                    SecureField(L("新访问令牌"), text: $token)
                        .accessibilityIdentifier("remote-registry-token")
                    Text(L("改用直接令牌将移除已有的环境变量引用。"))
                        .font(.caption).foregroundStyle(.secondary)
                case .keep:
                    EmptyView()
                }
            }
            HStack {
                Spacer()
                Button(L("取消"), role: .cancel) { registry.cancel() }
                    .accessibilityIdentifier("remote-registry-cancel")
                Button(plan.operation == .delete ? L("确认删除") : L("保存"),
                       role: plan.operation == .delete ? .destructive : nil) {
                    let credential = RemoteRegistryEdit.Credential(
                        mode: mode,
                        token: mode == .token ? token : nil,
                        variable: mode == .environment ? variable.trimmingCharacters(in: .whitespacesAndNewlines) : nil
                    )
                    let enteredURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                    let intendedAlias = alias == plan.entry?.alias
                        ? alias : alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    registry.submit(plan.id,
                                    alias: intendedAlias,
                                    url: enteredURL.isEmpty ? nil : enteredURL,
                                    credential: plan.operation == .delete ? nil : credential,
                                    invalidating: onChange)
                    token = ""
                }
                .disabled(!canSubmit)
                .accessibilityIdentifier("remote-registry-confirm")
            }
        }
        .padding(20)
        .frame(minWidth: 480)
        .onChange(of: mode) { _, mode in
            if mode != .token { token = "" }
        }
    }
}
