import SwiftUI

struct HostSidebar: View {
    @Bindable var workspace: Workspace
    let open: (String) -> Void
    @State private var search = ""
    @State private var action: HostAction?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let matches = workspace.hosts.filter { $0.matches(search) }
        VStack(alignment: .leading, spacing: 0) {
            Text("主机").font(.headline).padding(.bottom, 8)
                .padding(.top, 12).padding(.horizontal, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索主机", text: $search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("host-search")
                if !search.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(7)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .padding(.horizontal, 12).padding(.bottom, 8)
            if workspace.canWriteHosts || workspace.canImportHosts {
                HStack {
                    if workspace.canWriteHosts {
                        Button("新增主机", systemImage: "plus") { action = .create }
                            .labelStyle(.iconOnly).help("新增主机").accessibilityIdentifier("host-create")
                    }
                    if workspace.canImportHosts {
                        Button("导入 SSH 配置", systemImage: "square.and.arrow.down") { action = .importConfig }
                            .labelStyle(.iconOnly).help("导入 SSH 配置").accessibilityIdentifier("host-import")
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if matches.isEmpty {
                Text(search.isEmpty ? (workspace.available ? "没有已配置的主机" : "正在等待 daemon")
                     : "没有匹配的主机")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 7)
            }
            List(matches, selection: $workspace.selected) { host in
                let connection = workspace.connections.first { $0.host == host.name }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(host.name).fontWeight(.medium).lineLimit(1)
                        if connection?.connected == true {
                            Image(systemName: connection?.healthy == true ? "circle.fill" : "circle.lefthalf.filled")
                                .font(.system(size: 7))
                                .foregroundStyle(connection?.healthy == true ? Color.green : Color.orange)
                                .accessibilityLabel("保持连接")
                        }
                    }
                    Text(host.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if host.aiAllowed == false { Text("仅人工操作").font(.caption).foregroundStyle(.orange) }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .gesture(TapGesture(count: 2).onEnded {
                    workspace.selected = host.name
                    open(host.name)
                }.exclusively(before: TapGesture().onEnded {
                    workspace.selected = host.name
                }))
                .accessibilityAction(.default) { workspace.selected = host.name }
                .accessibilityAction(named: Text("打开终端")) {
                    workspace.selected = host.name
                    open(host.name)
                }
                .tag(host.name)
                .accessibilityIdentifier("host-\(host.name)")
            }
            .listStyle(.sidebar)
            Divider()
            ForEach(workspace.connections.filter { connection in
                (connection.connected || connection.reconnecting)
                    && !workspace.hosts.contains { $0.name == connection.host }
            }, id: \.host) { connection in
                Button("断开 \(connection.host)", systemImage: "link.badge.minus") {
                    workspace.retain(connection.host, connect: false)
                }
                .help("断开已改名或删除的主机的保持连接")
                .disabled(!workspace.available || workspace.connectionRequests.contains(connection.host))
                .padding(.horizontal, 12).padding(.top, 6)
            }
            if let host = workspace.selected {
                let connection = workspace.connections.first { $0.host == host }
                let connected = connection?.connected == true
                VStack(alignment: .leading, spacing: 6) {
                    Text("已选中 \(host)").fontWeight(.medium).lineLimit(1).accessibilityIdentifier("selected-host")
                    Text(connectionStatus(host, connection)).font(.caption).foregroundStyle(.secondary)
                        .help(connection?.lastError ?? "").accessibilityIdentifier("retained-status")
                    if let profile = workspace.hosts.first(where: { $0.name == host }) {
                        HStack {
                            if workspace.canWriteHosts {
                                Button("编辑", systemImage: "pencil") { action = .edit(profile) }
                                    .labelStyle(.iconOnly).help("编辑主机").accessibilityIdentifier("host-edit")
                                Button("删除", systemImage: "trash") { action = .delete(profile) }
                                    .labelStyle(.iconOnly).help("删除主机").accessibilityIdentifier("host-delete")
                            }
                            if workspace.canCheckFingerprint {
                                Button("检查指纹", systemImage: "checkmark.shield") { action = .fingerprint(profile) }
                                    .labelStyle(.iconOnly).help("检查主机指纹").accessibilityIdentifier("host-fingerprint")
                            }
                        }
                    }
                    Button("打开终端", systemImage: "terminal") { open(host) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!workspace.available)
                        .accessibilityIdentifier("open-terminal")
                    Button(connected ? "断开保持连接" : "保持连接", systemImage: connected ? "link.badge.minus" : "link") {
                        workspace.retain(host, connect: !connected)
                    }
                    .disabled(!workspace.available || workspace.connectionRequests.contains(host))
                    .accessibilityIdentifier("retain")
                }
                .padding(12)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: workspace.searchFocus) { searchFocused = true }
        .sheet(item: $action) { item in
            switch item {
            case .create: HostEditor(workspace: workspace, original: nil)
            case let .edit(host): HostEditor(workspace: workspace, original: host)
            case let .delete(host): HostDeleteSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            case .importConfig: HostImportSheet(workspace: workspace, revision: workspace.hostRevision)
            case let .fingerprint(host): HostFingerprintSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            }
        }
        .onChange(of: workspace.hostRevision) { _, _ in action = nil }
    }

    private func connectionStatus(_ host: String, _ connection: Connection?) -> String {
        if workspace.connectionRequests.contains(host) { return "正在等待 daemon…" }
        if connection?.reconnecting == true { return "正在重新建立保持连接…" }
        if connection?.connected != true { return "未保持连接" }
        return connection?.healthy == true ? "SSH 连接已保持" : "保持连接异常"
    }
}
