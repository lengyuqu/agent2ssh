import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum HostAction: Identifiable {
    case create, edit(Host), delete(Host), importConfig, importNetcatty, fingerprint(Host)
    case context(Host, HostContextAPI, HostContextTab)

    var id: String {
        switch self {
        case .create: "create"
        case let .edit(host): "edit-\(host.name)"
        case let .context(host, api, tab): "context-\(api.scope.workspace)-\(host.name)-\(tab.rawValue)"
        case let .delete(host): "delete-\(host.name)"
        case .importConfig: "import"
        case .importNetcatty: "import-netcatty"
        case let .fingerprint(host): "fingerprint-\(host.name)"
        }
    }
}

struct HostEditor: View {
    let workspace: Workspace
    let revision: UUID?
    private let instance: UUID
    private let onSaved: () -> Void
    private let loadChoices: @MainActor (UUID?) async throws -> ([HostGroup], [HostProxy])
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HostDraft
    @State private var groups: [HostGroup] = []
    @State private var proxies: [HostProxy] = []
    @State private var writeState = HostEditorWriteState.editable
    @State private var notice: String?
    @State private var confirmingDiscard = false
    @State private var discardRequested = false
    @State private var current: Host?
    @State private var showConflict = false
    @State private var hostContextTab: HostContextTab?
    @State private var advanced = false
    @State private var choosingKey = false
    @State private var choosingManagedKey = false
    @State private var managedKeys: [ManagedKey] = []
    @State private var unlock: UnlockIntent?
    @State private var confirmed = false
    @State private var privilegeState: HostPrivilegeState?
    @State private var privilegeLoadFailed = false
    @State private var privilegeRead = UUID()
    @State private var loadedPrivilegeRead: PrivilegeRead?
    @State private var overwriteConfirmed = false
    @State private var openedPrivilegeScope: PrivilegeDesktopScope?
    @State private var stalePrivilegeBinding = false

    private struct PrivilegeRead: Hashable {
        let scope: PrivilegeDesktopScope?
        let ticket: UUID
        let host: String?
        let adapter: ObjectIdentifier?
    }

    private var editorPrivilegeScope: PrivilegeDesktopScope? {
        guard let scope = workspace.privilegeHostScope,
              scope.workspace == instance, scope.revision == revision else { return nil }
        return scope
    }

    private var privilegeReadKey: PrivilegeRead {
        .init(scope: editorPrivilegeScope, ticket: privilegeRead, host: draft.original?.name,
              adapter: workspace.privilegeHostAdapter.map(ObjectIdentifier.init))
    }

    private var privilegeWriteReady: Bool {
        guard editorPrivilegeScope == openedPrivilegeScope else { return false }
        guard editorPrivilegeScope != nil else { return draft.suPasswordChange == .keep }
        guard draft.original == nil || loadedPrivilegeRead == privilegeReadKey else { return false }
        return draft.privilegeWrite(for: privilegeState) != nil && (!mustConfirmSuReplacement || overwriteConfirmed)
    }

    private var mustConfirmSuReplacement: Bool {
        draft.suPasswordChange == .replace && privilegeState.map { $0.suPassword != .notConfigured } == true
    }

    private var keepingSuForPriorTarget: Bool {
        guard let original = draft.original, let privilegeState, privilegeState.suPassword != .notConfigured,
              draft.suPasswordChange == .keep else { return false }
        let target = draft.write.host.profile
        return original.host != target.host || original.user != target.user
            || (original.port ?? 22) != (target.port ?? 22)
    }

    init(workspace: Workspace, original: Host?, onSaved: @escaping () -> Void = {}) {
        self.init(workspace: workspace, original: original,
                  loadChoices: { try await workspace.hostChoices(revision: $0) }, onSaved: onSaved)
    }

    init(workspace: Workspace, original: Host?,
         loadChoices: @escaping @MainActor (UUID?) async throws -> ([HostGroup], [HostProxy]),
         onSaved: @escaping () -> Void = {}) {
        self.workspace = workspace
        self.onSaved = onSaved
        self.loadChoices = loadChoices
        revision = workspace.hostRevision
        instance = workspace.instanceToken
        _openedPrivilegeScope = State(initialValue: workspace.privilegeHostScope)
        _draft = State(initialValue: HostDraft(original))
    }

    private var keyContext: ManagedKeyServiceContext? {
        guard let context = ManagedKeyServiceContext(workspace),
              context.revision == revision, context.instance == instance else { return nil }
        return context
    }

    private var selectedManagedKey: ManagedKey? {
        let remote = workspace.remoteServiceName != nil
        let path = draft.profile.keyPath
        return managedKeys.first { $0.matchesConfiguredPath(path, remote: remote) }
            ?? managedKeys.first { $0.matchesDraftPath(path, original: draft.original, remote: remote) }
    }

    private var switchingTarget: Bool {
        draft.original.map { draft.write.host.profile.changesConnection(from: $0) } ?? false
    }

    private var references: [String] {
        draft.original.map { workspace.hostReferences($0.name) } ?? []
    }

    private var retained: Bool {
        guard let original = draft.original else { return false }
        return workspace.connections.contains { $0.host == original.name && ($0.connected || $0.reconnecting) }
            || workspace.connectionRequests.contains(original.name)
    }

    private var namingBlocked: Bool {
        draft.original.map { $0.name != draft.profile.name } == true && !references.isEmpty
    }

    private var closeAction: HostEditorWriteState.CloseAction {
        writeState.closeAction(for: draft)
    }

    private var canSave: Bool {
        draft.valid && writeState.allowsSave && !confirmingDiscard
            && !stalePrivilegeBinding && workspace.canWriteHosts
            && workspace.hostRevision == revision && workspace.instanceToken == instance
            && privilegeWriteReady
            && !showConflict && !namingBlocked && !(retained && (switchingTarget || draft.credentialsChanged))
            && (!switchingTarget || confirmed)
    }

    private var portError: String? {
        switch draft.portValue {
        case .empty, .valid: nil
        case .invalidCharacters: L("端口只能包含数字（0–9）。请输入 1–65535。")
        case .outOfRange: L("端口需在 1–65535 之间。")
        }
    }

    var body: some View {
        let portGuidance = portError ?? L("留空使用默认端口 22，或输入 1–65535。")
        VStack(alignment: .leading, spacing: 0) {
            Text(draft.original == nil ? L("新增主机") : L("编辑主机")).font(.title2.bold())
                .padding([.top, .horizontal], 18)
            if draft.original != nil, let scope = workspace.hostContextScope,
               scope.workspace == instance, scope.revision == revision {
                HStack {
                    ForEach(HostContextTab.allCases.filter(scope.supports)) { tab in
                        Button(tab.title) { hostContextTab = tab }
                    }
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 18).padding(.top, 7)
            }
            Form {
                if let service = workspace.remoteServiceName {
                    Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
                }
                Section(L("连接")) {
                    TextField(L("别名"), text: $draft.profile.name).accessibilityIdentifier("editor-name")
                    TextField(L("地址"), text: $draft.profile.host).accessibilityIdentifier("editor-address")
                    TextField(L("用户名"), text: optional(\.user)).accessibilityIdentifier("editor-user")
                    TextField(L("端口（默认 22）"), text: $draft.port)
                        .help(portGuidance)
                        .accessibilityHint(portGuidance)
                        .accessibilityIdentifier("editor-port")
                    if let portError {
                        Text(portError).font(.caption).foregroundStyle(.red)
                            .accessibilityIdentifier("editor-port-error")
                    }
                    HStack {
                        TextField(workspace.remoteServiceName == nil ? L("私钥路径") : L("远程服务上的私钥路径"),
                                  text: optional(\.keyPath)).accessibilityIdentifier("editor-key")
                        if workspace.remoteServiceName == nil {
                            Button(L("引用文件…")) { choosingKey = true }.accessibilityIdentifier("editor-pick-key")
                        }
                    }
                    Text(L("优先尝试此密钥，其次尝试 SSH Agent 和默认密钥。"))
                        .font(.caption).foregroundStyle(.secondary)
                    if keyContext != nil {
                        HStack {
                            if let managedKey = selectedManagedKey {
                                Label(managedKey.name, systemImage: "key").font(.caption)
                                    .accessibilityIdentifier("editor-selected-key")
                            }
                            Spacer()
                            Button(L("选用受管密钥…")) { choosingManagedKey = true }
                                .accessibilityIdentifier("editor-managed-keys")
                        }
                    }
                    Picker(L("分组"), selection: $draft.profile.group) {
                        if groups.isEmpty { Text(L("默认分组")).tag(Optional("default")) }
                        forExisting(draft.profile.group, in: groups.map(\.id))
                        ForEach(groups) { group in
                            Text(group.id == "default" ? L("默认分组") : group.name).tag(Optional(group.id))
                        }
                    }.accessibilityIdentifier("editor-group")
                }
                if workspace.canEditCredentials {
                    Section(L("认证")) {
                        credential(L("登录账户密码"), key: "password",
                                   change: $draft.passwordChange, value: $draft.password)
                        Text(L("密钥未能登录时用于 SSH 登录。"))
                            .font(.caption).foregroundStyle(.secondary)
                        credential(L("私钥口令"), key: "passphrase",
                                   change: $draft.passphraseChange, value: $draft.passphrase)
                        Text(L("用于解锁私钥。")).font(.caption).foregroundStyle(.secondary)
                        suCredential
                        if workspace.remoteServiceName != nil {
                            Text(L("凭据只写入所选服务。若凭据库已锁定，请先在服务设备上解锁。"))
                                .font(.caption).foregroundStyle(.secondary)
                        } else if workspace.credentials.status?.ready != true {
                            if let status = workspace.credentials.status, status.keyMissing == true {
                                Text(status.label).foregroundStyle(.secondary)
                            } else if let intent = workspace.credentials.status?.intent {
                                Button(intent.title) { unlock = intent }.accessibilityIdentifier("editor-unlock")
                            }
                            if let message = workspace.credentials.unlockMessage {
                                Text(message).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                DisclosureGroup(L("高级设置"), isExpanded: $advanced) {
                    Picker(L("跳板主机"), selection: $draft.profile.jumpHost) {
                        Text(L("无")).tag(String?.none)
                        forExisting(draft.profile.jumpHost, in: workspace.hosts.map(\.name))
                        ForEach(workspace.hosts.filter { $0.name != draft.profile.name }) { host in
                            Text(host.name).tag(Optional(host.name))
                        }
                    }.accessibilityIdentifier("editor-jump")
                    Picker(L("代理"), selection: $draft.profile.proxyId) {
                        Text(L("直连")).tag(String?.none)
                        forExisting(draft.profile.proxyId, in: proxies.map(\.id))
                        ForEach(proxies) { proxy in
                            Text("\(proxy.name) · \(proxy.protocolName) · \(proxy.host):\(proxy.port)").tag(Optional(proxy.id))
                        }
                    }.accessibilityIdentifier("editor-proxy")
                    TextField(L("环境"), text: optional(\.env)).accessibilityIdentifier("editor-env")
                    TextField(L("角色"), text: optional(\.role)).accessibilityIdentifier("editor-role")
                    TextField(L("负责人"), text: optional(\.owner)).accessibilityIdentifier("editor-owner")
                    TextField(L("标签（每行一个）"), text: tags, axis: .vertical).accessibilityIdentifier("editor-tags")
                    TextField(L("初始化命令"), text: optional(\.initCommand), axis: .vertical)
                        .accessibilityIdentifier("editor-init-command")
                    Picker(L("风险覆盖"), selection: $draft.profile.riskOverride) {
                        Text(L("按规则评估")).tag(String?.none)
                        ForEach(["low", "medium", "high", "blocked"], id: \.self) { risk in
                            Text(risk).tag(Optional(risk))
                        }
                    }.accessibilityIdentifier("editor-risk")
                    Toggle(L("允许自动化访问"), isOn: Binding(
                        get: { draft.profile.aiAllowed != false },
                        set: { draft.profile.aiAllowed = $0 }
                    )).accessibilityIdentifier("editor-ai")
                }.accessibilityIdentifier("editor-advanced")
                if let original = draft.original {
                    if !references.isEmpty {
                        Label(L("作为跳板被 \(references.joined(separator: L("、"))) 引用。改名前须先修改这些主机的跳板设置。"), systemImage: "arrow.triangle.branch")
                    }
                    ActiveSessionsNote(workspace: workspace, host: original)
                    if retained {
                        Text(L("正在保持 \(original.name) 的连接。改名、改连接参数或改凭据前，请先取消编辑并断开保持连接。"))
                            .foregroundStyle(.secondary)
                    }
                }
                if switchingTarget && !namingBlocked && !retained {
                    Toggle(L("确认从 \(draft.original?.address ?? "") 改为 \(draft.write.host.profile.address)"), isOn: $confirmed)
                        .accessibilityIdentifier("editor-confirm-target")
                }
                if showConflict, let original = draft.original {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("此主机在编辑期间已变化。")).font(.headline)
                        LabeledContent(L("打开时"), value: comparison(original))
                        LabeledContent(L("当前"), value: current.map(comparison) ?? L("别名已删除或改名"))
                        LabeledContent(L("草稿"), value: comparison(draft.write.host.profile))
                        if let current {
                            Button(L("放弃草稿并载入当前配置")) {
                                draft = HostDraft(current)
                                privilegeState = nil
                                privilegeRead = UUID()
                                showConflict = false
                                notice = nil
                            }.accessibilityIdentifier("editor-reload")
                        }
                    }.accessibilityIdentifier("editor-conflict")
                }
            }.formStyle(.grouped).disabled(!writeState.allowsSave)
            if let notice { HostOperationMessage(text: notice).padding(.horizontal, 18) }
            HStack {
                if writeState == .saving { ProgressView().controlSize(.small) }
                Spacer()
                Button(writeState == .resultUnknown ? L("完成") : L("取消"), role: .cancel) { requestClose() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(writeState == .saving)
                    .accessibilityIdentifier("editor-cancel")
                Button(L("保存")) { save() }.keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .help(portError ?? "")
                    .accessibilityHint(portError ?? "")
                    .accessibilityIdentifier("editor-save")
            }.padding(18)
        }
        .frame(width: 615, height: 660)
        .interactiveDismissDisabled(confirmingDiscard || closeAction != .close)
        .background(HostEditorCloseHook(onClose: requestClose))
        .sheet(isPresented: $confirmingDiscard, onDismiss: {
            if discardRequested { dismiss() }
        }) {
            VStack(alignment: .leading, spacing: 20) {
                Text(L("放弃主机草稿？")).font(.headline)
                HStack {
                    Button(L("放弃"), role: .destructive) {
                        discardRequested = true
                        confirmingDiscard = false
                    }
                    .accessibilityIdentifier("host-editor-discard")
                    Spacer()
                    Button(L("继续编辑")) { confirmingDiscard = false }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("host-editor-continue")
                }
            }
            .padding(24).frame(width: 340)
            .onExitCommand { confirmingDiscard = false }
        }
        .sheet(item: $hostContextTab) { tab in
            if let original = draft.original, let scope = workspace.hostContextScope,
               scope.workspace == instance, scope.revision == revision,
               let api = workspace.hostContextAPI(for: scope) {
                HostContextSheet(workspace: workspace, host: original, api: api, tab: tab)
            }
        }
        .task {
            do { (groups, proxies) = try await loadChoices(revision) }
            catch { notice = error.localizedDescription }
        }
        .task(id: keyContext) {
            await refreshManagedKeys()
        }
        .task(id: privilegeReadKey) { await readPrivilegeState() }
        .onChange(of: draft.passwordChange) { _, mode in
            if mode != .replace { draft.password = "" }
        }
        .onChange(of: draft.passphraseChange) { _, mode in
            if mode != .replace { draft.passphrase = "" }
        }
        .onChange(of: draft.suPasswordChange) { _, mode in
            if mode != .replace { draft.suPassword = "" }
            overwriteConfirmed = false
        }
        .onChange(of: workspace.instanceToken) { _, _ in draft.clearSecretInputs() }
        .onChange(of: editorPrivilegeScope) { old, new in
            if old != nil && old != new { draft.clearSecretInputs() }
        }
        .onChange(of: draft.profile) { _, _ in confirmed = false }
        .onChange(of: draft.port) { _, _ in confirmed = false }
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result { draft.profile.keyPath = url.path }
        }
        .fileDialogDefaultDirectory(DaemonSettings.sshDirectory)
        .sheet(isPresented: $choosingManagedKey) {
            ManagedKeysView(workspace: workspace) { key in
                guard keyContext != nil else { return }
                managedKeys.removeAll { $0.id == key.id }
                managedKeys.append(key)
                draft.profile.keyPath = key.privatePath
            }
            .frame(width: 555, height: 415)
        }
        .sheet(item: $unlock) { intent in
            SecretEntrySheet(title: intent.title, detail: nil, fieldLabel: L("主密码"),
                             confirmation: intent == .initialize, submitLabel: intent.title) {
                workspace.credentials.unlock(intent, password: $0)
            }
        }
    }

    @ViewBuilder private var suCredential: some View {
        if editorPrivilegeScope != openedPrivilegeScope {
            Text(L("验证服务已变化，请重新打开主机编辑。"))
                .foregroundStyle(.secondary)
        } else if editorPrivilegeScope != nil {
            if let status = draft.original == nil ? PrivilegeCredentialState.notConfigured
                : loadedPrivilegeRead == privilegeReadKey ? privilegeState?.suPassword : nil {
                LabeledContent(L("su 密码状态"), value: status.label)
                    .accessibilityIdentifier("editor-su-password-status")
                if status == .unavailable {
                    Button(L("重新读取 su 密码状态")) { privilegeRead = UUID() }
                        .accessibilityIdentifier("editor-su-password-refresh")
                }
                credential(L("su 密码"), key: "su-password",
                           change: $draft.suPasswordChange, value: $draft.suPassword)
                if mustConfirmSuReplacement {
                    Toggle(L("确认替换此主机已保存的 su 密码。"), isOn: $overwriteConfirmed)
                        .accessibilityIdentifier("editor-su-password-replace-confirmation")
                }
                if keepingSuForPriorTarget {
                    Text(L("保留会沿用原连接的 su 凭据绑定。请为新连接替换或清除该密码。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(L("仅保存此主机的 su 密码。当前服务不支持自动验证。"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if privilegeLoadFailed {
                Button(L("重新读取 su 密码状态")) { privilegeRead = UUID() }
                    .accessibilityIdentifier("editor-su-password-refresh")
            } else {
                ProgressView(L("正在读取 su 密码状态…")).controlSize(.small)
            }
        }
    }

    private func readPrivilegeState() async {
        guard !Task.isCancelled else { return }
        let request = privilegeReadKey
        privilegeLoadFailed = false
        privilegeState = nil
        loadedPrivilegeRead = nil
        overwriteConfirmed = false
        guard let scope = request.scope, let adapter = workspace.privilegeHostAdapter else {
            draft.suPassword = ""
            return
        }
        guard let original = draft.original else { return }
        do {
            let state = try await adapter.state(for: original, in: scope)
            guard !Task.isCancelled, privilegeReadKey == request, workspace.privilegeHostAdapter === adapter else {
                return
            }
            guard draft.acceptsPrivilegeState(state) else {
                privilegeLoadFailed = true
                return
            }
            privilegeState = state
            loadedPrivilegeRead = request
        } catch {
            guard !Task.isCancelled, privilegeReadKey == request else { return }
            privilegeLoadFailed = true
        }
    }

    private func refreshManagedKeys() async {
        guard let context = keyContext else {
            managedKeys = []
            return
        }
        let keys = try? await workspace.managedKeys(revision: context.revision)
        guard !Task.isCancelled, keyContext == context else { return }
        managedKeys = keys ?? []
    }

    private func comparison(_ host: Host) -> String {
        let values = [
            host.name, host.address, host.keyPath, host.group, host.jumpHost, host.proxyId,
            host.riskOverride, host.tags?.joined(separator: L("、")), host.env, host.role, host.owner,
            host.initCommand, host.aiAllowed == false ? L("仅人工操作") : nil
        ]
        return values.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var tags: Binding<String> {
        Binding(get: { (draft.profile.tags ?? []).joined(separator: "\n") },
                set: { draft.profile.tags = $0.components(separatedBy: .newlines).filter { !$0.isEmpty } })
    }

    private func optional(_ path: WritableKeyPath<Host, String?>) -> Binding<String> {
        Binding(get: { draft.profile[keyPath: path] ?? "" },
                set: { draft.profile[keyPath: path] = $0.isEmpty ? nil : $0 })
    }

    @ViewBuilder private func forExisting(_ selection: String?, in options: [String]) -> some View {
        if let selection, !options.contains(selection), selection != "default" {
            Text(selection).tag(Optional(selection))
        }
    }

    @ViewBuilder private func credential(
        _ title: String, key: String, change: Binding<HostDraft.CredentialChange>, value: Binding<String>
    ) -> some View {
        Picker(title, selection: change) {
            ForEach(HostDraft.CredentialChange.allCases) { choice in
                if draft.original != nil || choice != .clear {
                    Text(draft.original == nil && choice == .keep ? L("不设置") : choice.label).tag(choice)
                }
            }
        }.accessibilityIdentifier("editor-\(key)-mode")
        if change.wrappedValue == .replace {
            SecureField(L("输入\(title)"), text: value).accessibilityIdentifier("editor-\(key)")
        }
    }

    private func requestClose() {
        guard !confirmingDiscard else { return }
        switch closeAction {
        case .close: dismiss()
        case .confirmDiscard: confirmingDiscard = true
        case .waitForWrite: break
        }
    }

    private func save() {
        guard canSave else { return }
        writeState = .saving
        notice = nil
        let write = draft.write
        let privilegeScope = editorPrivilegeScope
        let privilegeAdapter = workspace.privilegeHostAdapter
        let privilegeWrite = draft.privilegeWrite(for: privilegeState)
        Task {
            defer {
                if writeState == .saving { writeState = .editable }
            }
            do {
                if let scope = privilegeScope {
                    guard openedPrivilegeScope == scope, editorPrivilegeScope == scope, let privilegeAdapter,
                          workspace.privilegeHostAdapter === privilegeAdapter, let (plan, replacement) = privilegeWrite else {
                        throw DaemonError(message: L("验证服务已变化，请重新打开主机编辑。"))
                    }
                    switch await workspace.saveHostPrivilege(write, plan: plan, replacement: replacement, in: scope) {
                    case .saved: break
                    case let .refused(issue): throw issue
                    case let .unconfirmed(observations):
                        writeState = .resultUnknown
                        draft.clearSecretInputs()
                        let summary = observations?.map(\.label).joined(separator: L("、"))
                        notice = summary.map { L("主机保存结果待确认。已核对当前状态：\($0)") }
                            ?? L("主机保存结果待确认。请查询原服务中的相关主机。")
                        return
                    }
                } else {
                    guard draft.suPasswordChange == .keep, openedPrivilegeScope == nil, editorPrivilegeScope == nil else {
                        throw DaemonError(message: L("验证服务已变化，请重新打开主机编辑。"))
                    }
                    try await workspace.writeHost(write, revision: revision)
                }
                draft.clearSecretInputs()
                onSaved()
                dismiss()
            } catch {
                let issue = error as? HostPrivilegeWriteIssue
                let failure = error as? DaemonError
                switch issue {
                case .bindingChanged:
                    stalePrivilegeBinding = true
                    draft.clearSecretInputs()
                    notice = L("验证服务已变化，请重新打开主机编辑。")
                case .conflict:
                    notice = L("主机或凭据修订已变化，请重新读取后核对。")
                case .rejected:
                    notice = L("服务拒绝保存主机，请核对配置和凭据库状态。")
                case .outcomeUnknown:
                    notice = L("主机保存结果待确认。请查询原服务中的相关主机。")
                case nil:
                    notice = error.localizedDescription
                }
                if issue == .outcomeUnknown || failure?.kind == .resultUnknown {
                    writeState = .resultUnknown
                    draft.clearSecretInputs()
                }
                if let original = draft.original, issue == .conflict || failure?.status == 409 || failure?.status == 404 {
                    if privilegeScope != nil {
                        showConflict = true
                        current = nil
                    }
                    guard editorPrivilegeScope == privilegeScope else { return }
                    do {
                        let reloaded = try await workspace.reloadEditedHost(original.name, revision: revision)
                        guard editorPrivilegeScope == privilegeScope else { return }
                        current = reloaded
                        showConflict = privilegeScope != nil || original != current
                    } catch {
                        notice = L("无法读取原别名的当前配置。\(error.localizedDescription)")
                    }
                }
            }
        }
    }
}

// SwiftUI's dismissal policy cannot report a window close attempt on macOS.
// Register only the presented editor window and keep its existing delegate.
@MainActor
struct HostEditorCloseHook: NSViewRepresentable {
    let onClose: () -> Void

    private static let editors = NSMapTable<NSWindow, CloseView>.weakToWeakObjects()

    static func requestClose(in window: NSWindow) -> Bool {
        var current: NSWindow? = window
        while let candidate = current {
            if let editor = editors.object(forKey: candidate) {
                if candidate.attachedSheet == nil, NSApp.modalWindow == nil || NSApp.modalWindow === candidate {
                    editor.onClose?()
                }
                return true
            }
            current = candidate.attachedSheet
        }
        return false
    }

    func makeNSView(context: Context) -> CloseView {
        let view = CloseView()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: CloseView, context: Context) {
        view.onClose = onClose
    }

    static func dismantleNSView(_ view: CloseView, coordinator: ()) {
        view.detach()
        view.onClose = nil
    }

    final class CloseView: NSView, NSWindowDelegate {
        var onClose: (() -> Void)?
        private weak var installedWindow: NSWindow?
        private var keyMonitor: Any?
        // AppKit forwards the optional delegate methods on the main thread.
        nonisolated(unsafe) private weak var previousDelegate: (any NSWindowDelegate)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== installedWindow else { return }
            detach()
            guard let window else { return }

            installedWindow = window
            previousDelegate = window.delegate
            window.delegate = self
            editors.setObject(self, forKey: window)
            // A titled sheet may not expose the native Close menu item.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let window = self?.installedWindow, event.window === window,
                      event.modifierFlags.intersection(NativeKeyboardInput.editingModifiers) == .command,
                      event.charactersIgnoringModifiers == "w" else { return event }
                if !event.isARepeat { _ = HostEditorCloseHook.requestClose(in: window) }
                return nil
            }
        }

        func detach() {
            if let window = installedWindow {
                editors.removeObject(forKey: window)
                if window.delegate === self { window.delegate = previousDelegate }
            }
            installedWindow = nil
            previousDelegate = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }

        func windowShouldClose(_ window: NSWindow) -> Bool {
            if HostEditorCloseHook.requestClose(in: window) { return false }
            return previousDelegate?.windowShouldClose?(window) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || previousDelegate?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if previousDelegate?.responds(to: selector) == true { return previousDelegate }
            return super.forwardingTarget(for: selector)
        }
    }
}

struct HostOperationMessage: View {
    let text: String
    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("host-operation-message")
    }
}

struct HostDeleteSheet: View {
    let workspace: Workspace
    let host: Host
    let revision: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var busy = false
    @State private var unknown = false

    var body: some View {
        let refs = workspace.hostReferences(host.name)
        let retained = workspace.connections.contains { $0.host == host.name && ($0.connected || $0.reconnecting) } || workspace.connectionRequests.contains(host.name)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("删除主机 \(host.name)")).font(.title2.bold())
            Text(host.address).font(.callout).foregroundStyle(.secondary)
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
            }
            if !workspace.canAddressForRemoval(host) {
                Text(L("该别名与服务路径冲突，请通过 CLI 或现有桌面版删除。"))
            }
            if !refs.isEmpty { Text(L("请先解除 \(refs.joined(separator: L("、"))) 的跳板引用。")) }
            if retained { Text(L("请先断开此主机的保持连接。")) }
            ActiveSessionsNote(workspace: workspace, host: host)
            if let message { HostOperationMessage(text: message) }
            HStack {
                Spacer()
                Button(unknown ? L("完成") : L("取消"), role: .cancel) { dismiss() }.accessibilityIdentifier("delete-cancel")
                Button(L("删除"), role: .destructive) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await workspace.deleteHost(host, revision: revision)
                            dismiss()
                        } catch {
                            unknown = (error as? DaemonError)?.kind == .resultUnknown
                            message = error.localizedDescription
                        }
                    }
                }
                .accessibilityIdentifier("delete-confirm")
                .disabled(busy || unknown || !workspace.canAddressForRemoval(host) || retained || !refs.isEmpty || !workspace.canWriteHosts)
            }
        }.padding(20).frame(width: 490).interactiveDismissDisabled(busy)
    }
}

struct HostImportSheet: View {
    let workspace: Workspace
    let revision: UUID?
    var onImported: ([Host]) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var choosing = false
    @State private var busy = false
    @State private var message: String?
    @State private var done = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("导入 SSH 配置")).font(.title2.bold())
            Text(L("仅添加新别名。"))
            LabeledContent(L("来源"), value: source?.path ?? L("~/.ssh/config（默认配置）"))
                .accessibilityIdentifier("import-source")
            HStack {
                Button(L("选择配置文件…")) { choosing = true }.accessibilityIdentifier("import-pick")
                if source != nil { Button(L("使用默认配置")) { source = nil } }
            }.disabled(busy || done)
            if let message { HostOperationMessage(text: message) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(done ? L("完成") : L("取消"), role: .cancel) { dismiss() }.accessibilityIdentifier("import-cancel")
                if !done {
                    Button(L("导入")) { submit() }.keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("import-confirm")
                        .disabled(busy || !workspace.canImportHosts)
                }
            }
        }
        .padding(20).frame(width: 530).interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result { source = url }
        }
        .fileDialogDefaultDirectory(DaemonSettings.sshDirectory)
    }

    private func submit() {
        busy = true
        let selected = source
        Task {
            defer { busy = false }
            do {
                let added = try await workspace.importHosts(selected, revision: revision)
                message = added.isEmpty ? L("没有新别名。") : L("新增 \(added.count) 台主机 · \(added.map(\.name).joined(separator: L("、")))")
                done = true
                onImported(added)
            } catch {
                message = error.localizedDescription
                done = (error as? DaemonError)?.kind == .resultUnknown
            }
        }
    }
}

struct HostFingerprintSheet: View {
    let workspace: Workspace
    let host: Host
    let revision: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var fingerprint: HostFingerprint?
    @State private var busy = false
    @State private var message: String?
    @State private var requiresFreshProbe = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("主机指纹 · \(host.name)")).font(.title2.bold())
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).foregroundStyle(.secondary)
            }
            LabeledContent(L("地址"), value: fingerprint?.address ?? host.address)
            if let fingerprint {
                LabeledContent(L("算法"), value: fingerprint.hostKeyAlgorithm)
                LabeledContent(L("已保存"), value: fingerprint.expectedFingerprintSha256 ?? L("此算法没有已保存指纹"))
                LabeledContent(L("当前"), value: fingerprint.fingerprintSha256)
                if fingerprint.trusted { Label(L("指纹与已保存记录一致"), systemImage: "checkmark.circle") }
            }
            if let message { HostOperationMessage(text: message) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Button(L("重新探测")) { Task { await probe() } }.disabled(busy).accessibilityIdentifier("fingerprint-probe")
                Spacer()
                Button(L("关闭"), role: .cancel) { dismiss() }.accessibilityIdentifier("fingerprint-cancel")
                if let fingerprint, !fingerprint.trusted {
                    Button(L("信任当前指纹")) { trust(fingerprint) }
                        .disabled(busy || requiresFreshProbe || !workspace.canCheckFingerprint)
                        .accessibilityIdentifier("fingerprint-trust")
                }
            }
        }
        .textSelection(.enabled)
        .padding(20).frame(width: 575).interactiveDismissDisabled(busy)
        .task { await probe() }
    }

    private func probe() async {
        busy = true
        defer { busy = false }
        do {
            fingerprint = try await workspace.probeFingerprint(host, revision: revision)
            requiresFreshProbe = false
            message = nil
        } catch {
            requiresFreshProbe = true
            message = error.localizedDescription
        }
    }

    private func trust(_ shown: HostFingerprint) {
        busy = true
        Task {
            defer { busy = false }
            do {
                fingerprint = try await workspace.trustFingerprint(host, shown, revision: revision)
                message = L("已保存指纹。重新打开终端以使用新的信任记录。")
            } catch {
                requiresFreshProbe = true
                if (error as? DaemonError)?.status == 409 {
                    message = L("指纹或主机状态已变化。请重新探测。\n\(error.localizedDescription)")
                } else {
                    message = L("请重新探测。\n\(error.localizedDescription)")
                }
            }
        }
    }
}

private struct ActiveSessionsNote: View {
    let workspace: Workspace
    let host: Host
    var body: some View {
        let sessions = workspace.tabs.live.filter { $0.sshHost == host.name }
        if !sessions.isEmpty {
            let addresses = Set(sessions.map(\.address)).sorted().joined(separator: L("、"))
            Text(L("\(sessions.count) 个已打开的终端将继续连接原地址 \(addresses)。"))
                .foregroundStyle(.secondary)
        }
    }
}
