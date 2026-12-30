import SwiftUI

private struct ProxySettingsAnchor: ViewModifier {
    let isProxy: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if isProxy { content.settingsAnchor(.proxies) }
        else { content }
    }
}

struct ConnectionSettingsView: View {
    let workspace: Workspace
    @Environment(\.settingsToolbarSection) private var toolbarSection
    let isProxy: Bool
    let revision: UUID?
    var remoteProxyLocation: RemoteManagementLocation? = nil
    var onLocated: (() -> Void)? = nil
    @State private var groups: [HostGroup] = []
    @State private var proxies: [HostProxy] = []
    @State private var busy = false
    @State private var loaded = false
    @State private var groupEditor: GroupDraft?
    @State private var proxyEditor: ProxyDraft?
    @State private var deletion: ChoiceDeletion?
    @State private var message: String?

    private var kind: String { isProxy ? L("代理") : L("分组") }
    private var identifier: String { isProxy ? "proxy" : "group" }

    private var revealedProxy: HostProxy? {
        if let remoteProxyLocation {
            guard isProxy, remoteProxyLocation.matches(workspace),
                  case .proxy(let proxy) = remoteProxyLocation.destination else { return nil }
            return proxy
        }
        guard isProxy, let reveal = workspace.topology.reveal,
              reveal.scope == TopologyNavigationScope(workspace),
              case .proxy(let proxy) = reveal.destination else { return nil }
        return proxy
    }

    private var focusedProxyID: String? {
        guard let proxy = revealedProxy, loaded else { return nil }
        if remoteProxyLocation != nil {
            return RemoteManagementDestination.matchingProxy(proxy, in: proxies)?.id
        }
        return proxies.filter { $0.id == proxy.id }.count == 1 ? proxy.id : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if toolbarSection == nil {
                    Text(isProxy ? L("SSH 代理配置") : L("主机分组")).font(.headline)
                }
                Spacer()
                Button(L("刷新"), systemImage: "arrow.clockwise") { Task { await reload() } }
                    .accessibilityIdentifier("\(identifier)-refresh")
                Button(L("新增\(kind)…")) {
                    message = nil
                    if isProxy { proxyEditor = ProxyDraft() }
                    else { groupEditor = GroupDraft() }
                }
                .disabled(!loaded)
                .accessibilityIdentifier("\(identifier)-new")
            }
            .modifier(ProxySettingsAnchor(isProxy: isProxy))
            if let message { Text(message).font(.callout).accessibilityIdentifier("\(identifier)-message") }
            if busy { ProgressView().controlSize(.small) }
            if !busy && loaded && (isProxy ? proxies.isEmpty : groups.isEmpty) {
                Text(L("暂无\(kind)。")).foregroundStyle(.secondary)
            }
            if let remoteProxyLocation, !remoteProxyLocation.matches(workspace) {
                Text(L("导航来源已变化，请重新选择。"))
                    .font(.caption)
                    .accessibilityIdentifier("remote-management-proxy-reveal-message")
            }
            if let proxy = revealedProxy {
                VStack(alignment: .leading, spacing: 3) {
                    Label(remoteProxyLocation == nil ? L("拓扑代理：\(proxy.name)（\(proxy.id)）")
                          : L("定位代理：\(proxy.name)（\(proxy.id)）"), systemImage: "network")
                        .accessibilityIdentifier(remoteProxyLocation == nil ? "topology-proxy-reveal"
                                                 : "remote-management-proxy-reveal")
                    if !workspace.available {
                        Text(L("服务离线，显示缓存的拓扑位置。"))
                            .accessibilityIdentifier("topology-proxy-reveal-message")
                    } else if loaded && focusedProxyID == nil {
                        Text(TopologyNavigationIssue.proxyUnavailable.message)
                            .accessibilityIdentifier(remoteProxyLocation == nil ? "topology-proxy-reveal-message"
                                                     : "remote-management-proxy-reveal-message")
                    }
                }
                .font(.caption)
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if isProxy {
                            ForEach(proxies) { proxy in
                                row(id: proxy.id, name: proxy.name,
                                    detail: "\(proxy.protocolName.uppercased()) · \(proxy.host):\(proxy.port)",
                                    proxy: proxy) {
                                    proxyEditor = ProxyDraft(profile: proxy, isNew: false)
                                }
                                .id(proxy.id)
                            }
                        } else {
                            ForEach(groups) { group in
                                row(id: group.id, name: group.name,
                                    detail: L("顺序 \(group.sortOrder) · \(group.color)")) {
                                    groupEditor = GroupDraft(group: group, isNew: false)
                                }
                            }
                        }
                    }.padding(.vertical, 4)
                }
                .onChange(of: focusedProxyID, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
                .onChange(of: workspace.topology.reveal?.id) { _, _ in
                    if let id = focusedProxyID { reader.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(18)
        .disabled(busy)
        .task(id: remoteProxyLocation?.id) {
            loaded = false
            await reload()
        }
        .sheet(item: $groupEditor) { draft in
            GroupSettingsSheet(draft: draft) { group in
                run {
                    let result = try await workspace.saveGroup(group, revision: revision)
                    return L("已保存分组「\(result.name)」。")
                }
            }
        }
        .sheet(item: $proxyEditor) { draft in
            ProxySettingsSheet(draft: draft, canChangePassword: workspace.canEditCredentials) { proxy in
                run {
                    let result = try await workspace.saveProxy(proxy, revision: revision)
                    return L("已保存代理「\(result.name)」。")
                }
            }
        }
        .sheet(item: $deletion) { confirmation in
            VStack(alignment: .leading, spacing: 12) {
                Text(L("删除\(kind)「\(confirmation.name)」？")).font(.headline)
                Text(isProxy ? L("以下主机将保留失效代理引用，重新连接前须选择其他代理或直连。已有连接仍使用原路径。")
                     : L("分组内的主机将移入默认分组。"))
                Text(confirmation.hosts.isEmpty ? L("没有引用主机。") :
                        L("\(confirmation.hosts.count) 台主机 · \(confirmation.hosts.joined(separator: L("、")))"))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier)-deletion-hosts")
                HStack {
                    Spacer()
                    Button(L("取消")) { deletion = nil }.keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("\(identifier)-cancel-delete")
                    Button(L("删除"), role: .destructive) {
                        deletion = nil
                        run {
                            let removed = try await workspace.removeChoice(confirmation.id, proxy: isProxy, revision: revision)
                            return removed ? L("已删除\(kind)「\(confirmation.name)」。") : L("该\(kind)已不存在。")
                        }
                    }
                    .accessibilityIdentifier("\(identifier)-confirm-delete")
                }
            }.padding(18).frame(width: 400)
        }
    }

    private func row(id: String, name: String, detail: String, proxy: HostProxy? = nil,
                     edit: @escaping () -> Void) -> some View {
        let hosts = referencingHosts(id)
        let count = proxy == nil ? hosts.count : Set(hosts).count
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(name).fontWeight(.medium)
                Text(id).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button(L("编辑…"), action: edit).accessibilityIdentifier("\(identifier)-edit-\(id)")
                Button(L("删除…")) { prepareDeletion(id: id, name: name) }
                    .disabled(!isProxy && id == "default")
                    .help(!isProxy && id == "default" ? L("默认分组不能删除") : L("查看删除影响"))
                    .accessibilityIdentifier("\(identifier)-delete-\(id)")
            }
            Text(L("\(detail) · \(count) 台主机")).font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("\(identifier)-detail-\(id)")
            if let proxy {
                HostReferenceList(workspace: workspace, aliases: hosts, source: .proxy(proxy),
                                  identifier: "proxy-locate-host-\(id)", onLocated: onLocated)
            }
            Divider()
        }
        .background {
            if focusedProxyID == id {
                RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.12))
            }
        }
    }

    private func referencingHosts(_ id: String) -> [String] {
        if isProxy { return Self.proxyHostAliases(id, in: workspace.hosts) }
        return workspace.hosts.filter { ($0.group ?? "default") == id }.map(\.name)
    }

    static func proxyHostAliases(_ id: String, in hosts: [Host]) -> [String] {
        hosts.compactMap { $0.proxyId == id ? $0.name : nil }
    }

    private func prepareDeletion(id: String, name: String) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await workspace.managementHosts(revision: revision)
                deletion = ChoiceDeletion(id: id, name: name, hosts: referencingHosts(id))
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        do {
            let choices = try await workspace.hostChoices(revision: revision)
            try Task.checkCancellation()
            (groups, proxies) = choices
            loaded = true
        } catch {
            if !Task.isCancelled {
                message = error.localizedDescription
                loaded = false
            }
            return
        }
        // Registered workspaces refresh their route inventory through the remote workflow.
        if isProxy && workspace.remoteServiceName == nil {
            do {
                try await workspace.managementHosts(revision: revision)
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> String) {
        busy = true
        message = nil
        Task {
            do {
                let result = try await operation()
                await reload()
                message = loaded ? result : result + L(" 列表暂时无法刷新。")
            } catch let error as DaemonError where error.kind == .resultUnknown {
                await reload()
                message = loaded ? L("结果待确认。已重查列表，请核对保存内容与实际连接。")
                    : L("结果待确认。请刷新后核对。")
            } catch {
                await reload()
                message = error.localizedDescription
            }
        }
    }
}

private struct ChoiceDeletion: Identifiable {
    let id: String
    let name: String
    let hosts: [String]
}

private struct GroupDraft: Identifiable {
    let id = UUID()
    var group = HostGroup(id: "", name: "", color: "#64748B", sortOrder: 0)
    var isNew = true
}

private struct GroupSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: GroupDraft
    let submit: (HostGroup) -> Void

    var body: some View {
        Form {
            TextField("ID", text: $draft.group.id).disabled(!draft.isNew)
                .accessibilityIdentifier("group-id")
            TextField(L("名称"), text: $draft.group.name).accessibilityIdentifier("group-name")
            TextField(L("颜色（#RRGGBB）"), text: $draft.group.color).accessibilityIdentifier("group-color")
            TextField(L("排序（小值在前）"), value: $draft.group.sortOrder, format: .number)
                .accessibilityIdentifier("group-order")
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("group-cancel")
                Button(L("保存")) { dismiss(); submit(draft.group) }.keyboardShortcut(.defaultAction)
                    .disabled(!validID(draft.group.id) || draft.group.name.trimmed.isEmpty)
                    .accessibilityIdentifier("group-save")
            }
        }.padding(18).frame(width: 410)
    }
}

private struct ProxyDraft: Identifiable {
    let id = UUID()
    var profile = HostProxy(id: "", name: "", protocolName: "http", host: "", port: 8080, username: nil)
    var isNew = true
}

private struct ProxySettingsSheet: View {
    enum PasswordIntent: String, CaseIterable {
        case preserve, replace, clear

        var title: String {
            switch self {
            case .preserve: L("保留原密码")
            case .replace: L("设置密码")
            case .clear: L("清除密码")
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State var draft: ProxyDraft
    @State private var portText: String
    @State private var passwordIntent: PasswordIntent = .preserve
    @State private var password = ""
    let canChangePassword: Bool
    let submit: (ProxyWrite) -> Void

    init(draft: ProxyDraft, canChangePassword: Bool, submit: @escaping (ProxyWrite) -> Void) {
        self.canChangePassword = canChangePassword
        _draft = State(initialValue: draft)
        _portText = State(initialValue: String(draft.profile.port))
        self.submit = submit
    }

    private var port: Int? {
        guard let value = Int(portText.trimmed), (1...65535).contains(value) else { return nil }
        return value
    }

    var body: some View {
        Form {
            TextField("ID", text: $draft.profile.id).disabled(!draft.isNew).accessibilityIdentifier("proxy-id")
            TextField(L("名称"), text: $draft.profile.name).accessibilityIdentifier("proxy-name")
            Picker(L("协议"), selection: $draft.profile.protocolName) {
                Text("HTTP CONNECT").tag("http")
                Text("SOCKS5").tag("socks5")
            }.accessibilityIdentifier("proxy-protocol")
            TextField(L("地址"), text: $draft.profile.host).accessibilityIdentifier("proxy-host")
            TextField(L("端口"), text: $portText)
                .accessibilityIdentifier("proxy-port")
            TextField(L("用户名（可选）"), text: Binding(get: { draft.profile.username ?? "" },
                                                      set: { draft.profile.username = $0 }))
                .accessibilityIdentifier("proxy-user")
            if canChangePassword {
                Picker(L("密码"), selection: $passwordIntent) {
                    Text(draft.isNew ? L("不设置密码") : PasswordIntent.preserve.title).tag(PasswordIntent.preserve)
                    Text(PasswordIntent.replace.title).tag(PasswordIntent.replace)
                    if !draft.isNew { Text(PasswordIntent.clear.title).tag(PasswordIntent.clear) }
                }.accessibilityIdentifier("proxy-password-intent")
                if passwordIntent == .replace {
                    SecureField(L("代理密码"), text: $password).accessibilityIdentifier("proxy-password")
                }
            }
            HStack {
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("proxy-cancel")
                Button(L("保存")) {
                    guard let port else { return }
                    draft.profile.port = port
                    let value: String? = switch passwordIntent {
                    case .preserve: nil
                    case .replace: password
                    case .clear: ""
                    }
                    password = ""
                    dismiss()
                    submit(ProxyWrite(profile: draft.profile, password: value))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!validID(draft.profile.id) || draft.profile.name.trimmed.isEmpty
                          || draft.profile.host.trimmed.isEmpty || port == nil
                          || (passwordIntent == .replace && password.isEmpty))
                .accessibilityIdentifier("proxy-save")
            }
        }
        .padding(18)
        .frame(width: 425)
        .onChange(of: passwordIntent) { _, _ in password = "" }
        .onDisappear { password = "" }
    }
}

private func validID(_ value: String) -> Bool {
    !value.trimmed.isEmpty && value.trimmed != "." && value.trimmed != ".."
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
