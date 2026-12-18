import AppKit
import SwiftUI

struct HostSidebar: View {
    @Bindable var workspace: Workspace
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    @Bindable var layout: LayoutPreferences
    var compact = false
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    /// A shortcut-triggered reveal of the host toolbar. It lasts until the user
    /// leaves search, and never writes the `hosts` preference.
    @State private var searchRevealed = false

    private var hostsShown: Bool { layout.shown(.hosts) || searchRevealed }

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
                if hostsShown {
                    if workspace.canImportHosts {
                        Button("导入 SSH 配置", systemImage: "square.and.arrow.down") { action = .importConfig }
                            .help("导入 SSH 配置").accessibilityIdentifier("host-import")
                    }
                    if workspace.canWriteHosts {
                        Button("新增主机", systemImage: "plus") { action = .create }
                            .help("新增主机").accessibilityIdentifier("host-create")
                    }
                }
                RegionFoldButton(region: .hosts, shown: hostsShown) { layout.toggle(.hosts) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, compact ? 6 : 10)
            if hostsShown { searchField(results) }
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
        .onChange(of: workspace.searchFocus) {
            searchRevealed = true
            searchFocused = true
        }
        .onChange(of: searchFocused) { _, focused in
            // Leaving search restores the toolbar the user had folded.
            if !focused { searchRevealed = false }
        }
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

    /// A plain scroll view rather than `List`. The sidebar draws two different
    /// selections — the browsed host and the pane receiving input — so it needs
    /// full control of the row fill; the system's own selection tint would
    /// paint over one of them and is unreadable in light mode.
    private func hostList(_ results: HostDirectory) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(results.sections) { section in
                        groupHeader(section)
                            .padding(.horizontal, 8).padding(.top, 6)
                        if !layout.profile.foldedGroups.contains(section.id) {
                            ForEach(section.hosts) { host in
                                hostRow(host)
                                    .id(host.name)
                                    .onTapGesture(count: 2) { open(host.name, false) }
                                    .onTapGesture { workspace.selected = host.name }
                                    .padding(.horizontal, 8)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("host-list")
            .onChange(of: workspace.selected) { _, name in
                if let name { reader.scrollTo(name, anchor: .center) }
            }
        }
    }

    /// The group header folds the group and remembers it per mode. The key is
    /// the daemon's stable group id, never the display name.
    private func groupHeader(_ section: HostSection) -> some View {
        let folded = layout.profile.foldedGroups.contains(section.id)
        return Button {
            layout.toggleGroup(section.id)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: folded ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                Text(section.title)
                Spacer()
                Text(section.hosts.count.formatted()).monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(folded ? "展开\(section.title)" : "收起\(section.title)")
        .accessibilityLabel("\(folded ? "展开" : "收起")\(section.title)，\(section.hosts.count) 台主机")
        .accessibilityIdentifier("group-\(section.id)")
    }

    private func hostRow(_ host: Host) -> some View {
        let sessions = workspace.tabs.live.filter { $0.matches(host) }
        let current = sessions.contains { $0 === workspace.terminal }
        let retained = workspace.connections.first { $0.host == host.name }
        let selected = workspace.selected == host.name
        return HStack(spacing: 8) {
            // The dot means "has a live terminal", never "this row is selected".
            Image(systemName: current ? "terminal.fill" : "server.rack")
                .frame(width: 16)
                .foregroundStyle(current ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: compact ? 0 : 2) {
                Text(host.name).fontWeight(.medium).lineLimit(1)
                if !compact {
                    Text(host.address).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                }
                if host.aiAllowed == false {
                    Text("仅人工操作").font(.caption2).foregroundStyle(.orange)
                }
            }.lineLimit(1)
            Spacer(minLength: 0)
            if !sessions.isEmpty {
                Text("\(sessions.count)").font(.caption.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                    .help("已打开 \(sessions.count) 个终端")
            }
            if retained?.connected == true || retained?.reconnecting == true {
                Image(systemName: "link").font(.caption).foregroundStyle(retained?.healthy == true ? .green : .orange)
                    .help("已为自动化保持 SSH 连接")
            }
            // A discoverable "more" entry, so the row's actions are not
            // right-click-only.
            Menu {
                rowActions(host)
            } label: {
                Image(systemName: "ellipsis").font(.caption)
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .opacity(selected ? 1 : 0.55)
            .help("\(host.name) 的主机操作")
            .accessibilityLabel("\(host.name) 的主机操作")
            .accessibilityIdentifier("host-more-\(host.name)")
        }
        .padding(.horizontal, 6).padding(.vertical, compact ? 3 : 4)
        .contentShape(Rectangle())
        // Selection is a fill plus the row's own text colour, so it stays
        // readable in light mode and when the window is not key.
        .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if current {
                Capsule().fill(Color.accentColor).frame(width: 2.5).padding(.vertical, 4)
            }
        }
        .accessibilityElement(children: .combine)
        // The hint must be applied *after* the children are combined. Applied
        // before, every child inherited it and VoiceOver read the same sentence
        // once per child; a hint on the combined element is read once.
        .accessibilityLabel(rowLabel(host, sessions: sessions.count, retained: retained))
        .accessibilityHint("双击打开终端，右键查看更多操作")
        .help("\(host.name) · \(host.address)\n双击打开终端，右键查看更多操作")
        .contextMenu { rowActions(host) }
        .accessibilityAction(.default) { workspace.selected = host.name }
        .accessibilityAction(named: Text("打开终端")) { open(host.name, false) }
    }

    /// One complete sentence for the combined row: alias, address, live
    /// terminals, and the two states that are drawn as colour or an icon.
    private func rowLabel(_ host: Host, sessions: Int, retained: Connection?) -> String {
        var parts = ["\(host.name)，\(host.address)"]
        if host.aiAllowed == false { parts.append("仅人工操作") }
        if sessions > 0 { parts.append("已打开 \(sessions) 个终端") }
        if retained?.connected == true || retained?.reconnecting == true {
            parts.append(retained?.healthy == true ? "已保持连接" : "保持连接异常")
        }
        if workspace.selected == host.name { parts.append("已选中") }
        return parts.joined(separator: "，")
    }

    /// Every action here is bound to the row it was opened on, not to whatever
    /// happens to be selected.
    @ViewBuilder private func rowActions(_ host: Host) -> some View {
        let existing = workspace.tabs.existing(for: host)
        if existing != nil {
            Button("回到终端") { open(host.name, false) }
        } else {
            Button("打开终端") { open(host.name, false) }
                .disabled(!workspace.available)
        }
        Button("在新标签页中连接") { open(host.name, true) }
            .disabled(!workspace.available)
        if workspace.tabs.displayed && workspace.terminal != nil {
            ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                Button("\(direction.title)：\(host.name)", systemImage: direction.icon) {
                    workspace.splitTerminal(direction, host: host.name)
                }
                .disabled(!workspace.canSplit(direction, host: host.name))
            }
        }
        Divider()
        Button(workspace.connections.first { $0.host == host.name }?.connected == true
               ? "断开保持连接" : "保持连接",
               systemImage: "link") {
            let connected = workspace.connections.first { $0.host == host.name }?.connected == true
            workspace.retain(host.name, connect: !connected)
        }
        .disabled(!workspace.available || workspace.connectionRequests.contains(host.name))
        Divider()
        // Tunnels belong to a host, so the host's own menu is where one starts.
        Button("新建隧道…", systemImage: "arrow.left.arrow.right") {
            workspace.selected = host.name
            workspace.openTunnelEditor = TunnelEditorDraft(host: host.name)
        }
        .disabled(!workspace.available)
        .accessibilityIdentifier("host-new-tunnel-\(host.name)")
        Button("执行命令…", systemImage: "play.rectangle") {
            workspace.execution.launch(host: host.name)
        }
        .disabled(!workspace.available)
        .accessibilityIdentifier("host-exec-\(host.name)")
        Divider()
        if workspace.canWriteHosts { Button("编辑主机…") { action = .edit(host) } }
        if workspace.canCheckFingerprint { Button("检查指纹…") { action = .fingerprint(host) } }
        if workspace.canWriteHosts {
            Button("删除主机…", role: .destructive) { action = .delete(host) }
        }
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
