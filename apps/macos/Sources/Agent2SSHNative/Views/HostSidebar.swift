import AppKit
import SwiftUI

struct HostSidebar: View {
    @Bindable var workspace: Workspace
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    private var directory: HostDirectory {
        HostDirectory(hosts: workspace.hosts, groups: workspace.hostGroups, query: search)
    }

    var body: some View {
        let results = directory
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text("主机").font(.headline)
                Text(results.matches.count.formatted()).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if workspace.canImportHosts {
                    Button("导入 SSH 配置", systemImage: "square.and.arrow.down") { action = .importConfig }
                        .help("导入 SSH 配置").accessibilityIdentifier("host-import")
                }
                if workspace.canWriteHosts {
                    Button("新增主机", systemImage: "plus") { action = .create }
                        .help("新增主机").accessibilityIdentifier("host-create")
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 14).padding(.vertical, 11)
            searchField(results)
            if results.sections.isEmpty {
                VStack(spacing: 8) {
                    Text(search.isEmpty ? (workspace.available ? "还没有主机" : "正在等待本地服务") : "没有匹配的主机")
                        .foregroundStyle(.secondary)
                    if !search.isEmpty {
                        Button("清除筛选") { search = "" }.buttonStyle(.link)
                    }
                }
                .frame(maxWidth: .infinity).padding(.top, 18)
                Spacer()
            } else {
                hostList(results)
            }
            ForEach(workspace.connections.filter { connection in
                (connection.connected || connection.reconnecting)
                    && !workspace.hosts.contains { $0.name == connection.host }
            }, id: \.host) { connection in
                Button("断开 \(connection.host)", systemImage: "link.badge.minus") {
                    workspace.retain(connection.host, connect: false)
                }
                .help("断开已改名或删除的主机的保持连接")
                .disabled(!workspace.available || workspace.connectionRequests.contains(connection.host))
                .padding(10)
            }
            if let selected = workspace.selected, let host = results.matches.first(where: { $0.name == selected }) {
                Divider()
                hostActions(host)
            }
        }
        .background(.bar)
        .onChange(of: workspace.searchFocus) { searchFocused = true }
        .onChange(of: workspace.hostRevision) { search = "" }
    }

    private func searchField(_ results: HostDirectory) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索主机、分组或标签", text: $search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("host-search")
                .onChange(of: search) { _, query in
                    if !query.isEmpty { workspace.selected = directory.matches.first?.name }
                }
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard searchFocused, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                    else { return .ignored }
                    workspace.selected = results.move(workspace.selected, by: press.key == .upArrow ? -1 : 1)
                    return .handled
                }
                .onSubmit {
                    guard let host = results.target(workspace.selected) else { return }
                    searchFocused = false
                    open(host.name, false)
                }
                .onExitCommand {
                    if !search.isEmpty { search = "" }
                    else { searchFocused = false; workspace.terminal?.focus() }
                }
            if !search.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { search = ""; searchFocused = true }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            } else if !searchFocused {
                Text("⌘F").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8).frame(height: 30)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(searchFocused ? Color.accentColor : .clear, lineWidth: 1.5))
        .padding(.horizontal, 10).padding(.bottom, 8)
    }

    private func hostList(_ results: HostDirectory) -> some View {
        ScrollViewReader { reader in
            List(selection: $workspace.selected) {
                ForEach(results.sections) { section in
                    Section {
                        ForEach(section.hosts) { host in
                            hostRow(host)
                                .tag(host.name)
                                .id(host.name)
                                .accessibilityIdentifier("host-\(host.name)")
                        }
                    } header: {
                        HStack {
                            Text(section.title)
                            Spacer()
                            Text(section.hosts.count.formatted()).monospacedDigit()
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: String.self) { names in
                if let host = results.matches.first(where: { names.contains($0.name) }) {
                    if workspace.tabs.existing(for: host) != nil {
                        Button("回到终端") { open(host.name, false) }
                    }
                    Button("在新标签页中连接") { open(host.name, true) }
                        .disabled(!workspace.available)
                    if workspace.tabs.displayed && workspace.terminal != nil {
                        ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                            Button(direction.title, systemImage: direction.icon) {
                                workspace.splitTerminal(direction, host: host.name)
                            }
                            .disabled(!workspace.canSplit(direction, host: host.name))
                        }
                    }
                    Divider()
                    if workspace.canWriteHosts { Button("编辑主机…") { action = .edit(host) } }
                    if workspace.canCheckFingerprint { Button("检查指纹…") { action = .fingerprint(host) } }
                    if workspace.canWriteHosts {
                        Button("删除主机…", role: .destructive) { action = .delete(host) }
                    }
                }
            } primaryAction: { names in
                if let host = names.first { open(host, false) }
            }
            .onChange(of: workspace.selected) { _, name in
                if let name { reader.scrollTo(name) }
            }
        }
    }

    private func hostRow(_ host: Host) -> some View {
        let sessions = workspace.tabs.live.filter { $0.matches(host) }
        let current = sessions.contains { $0 === workspace.terminal }
        let retained = workspace.connections.first { $0.host == host.name }
        return HStack(spacing: 9) {
            Image(systemName: current ? "terminal.fill" : "server.rack")
                .frame(width: 18)
                .foregroundStyle(current ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(host.name).fontWeight(.medium)
                Text(host.address).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                if host.aiAllowed == false { Text("仅人工操作").font(.caption).foregroundStyle(.orange) }
            }.lineLimit(1)
            Spacer(minLength: 0)
            if !sessions.isEmpty {
                Text("\(sessions.count)").font(.caption.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                    .help("已打开 \(sessions.count) 个终端")
            }
            if retained?.connected == true || retained?.reconnecting == true {
                Image(systemName: "link").font(.caption).foregroundStyle(retained?.healthy == true ? .green : .orange)
                    .help("已为自动化保持 SSH 连接")
            }
        }
        .padding(.vertical, 5).contentShape(Rectangle())
        .help("\(host.name) · \(host.address)\n双击打开终端，右键查看更多操作")
        .accessibilityElement(children: .combine)
        .accessibilityAction(.default) { workspace.selected = host.name }
        .accessibilityAction(named: Text("打开终端")) { open(host.name, false) }
    }

    private func hostActions(_ host: Host) -> some View {
        let connection = workspace.connections.first { $0.host == host.name }
        let connected = connection?.connected == true || connection?.reconnecting == true
        let existing = workspace.tabs.existing(for: host)
        let active = existing != nil && existing === workspace.terminal && workspace.tabs.displayed
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(host.name).font(.headline).lineLimit(1).accessibilityIdentifier("selected-host")
                Spacer()
                if workspace.canWriteHosts {
                    Button("编辑", systemImage: "pencil") { action = .edit(host) }
                        .help("编辑主机").accessibilityIdentifier("host-edit")
                }
                if workspace.canCheckFingerprint {
                    Button("检查指纹", systemImage: "checkmark.shield") { action = .fingerprint(host) }
                        .help("检查主机指纹").accessibilityIdentifier("host-fingerprint")
                }
                if workspace.canWriteHosts {
                    Button("删除", systemImage: "trash") { action = .delete(host) }
                        .help("删除主机").accessibilityIdentifier("host-delete")
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            HStack(spacing: 6) {
                Button { open(host.name, active) } label: {
                    Label(active ? "新建终端标签页" : (existing == nil ? "打开终端" : "回到终端"),
                          systemImage: active ? "plus" : "terminal")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(active ? "new-host-tab" : "open-terminal")
                if existing != nil && !active {
                    Button("新建标签页", systemImage: "plus.square.on.square") { open(host.name, true) }
                        .labelStyle(.iconOnly).help("为 \(host.name) 新开一个独立终端")
                        .accessibilityIdentifier("new-host-tab")
                }
            }.disabled(!workspace.available)
            Button(connected ? "断开保持连接" : "保持连接", systemImage: connected ? "link.badge.minus" : "link") {
                workspace.retain(host.name, connect: !connected)
            }
            .buttonStyle(.borderless).font(.callout)
            .disabled(!workspace.available || workspace.connectionRequests.contains(host.name))
            .help(connection?.lastError ?? "供自动化执行命令时复用，独立于终端标签页")
            .accessibilityIdentifier("retain")
            if workspace.connectionRequests.contains(host.name) || connection?.reconnecting == true || connection?.lastError != nil {
                Text(connection?.lastError ?? (connection?.reconnecting == true ? "正在重新连接…" : "正在处理…"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).accessibilityIdentifier("retained-status")
            }
        }.padding(12)
    }
}
