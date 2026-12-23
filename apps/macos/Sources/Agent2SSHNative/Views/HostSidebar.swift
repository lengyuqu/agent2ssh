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

    /// Batch selection mode. While it is on, a click toggles a host instead of
    /// browsing it and a double click does not connect — the two ways a
    /// multi-select list otherwise misfires.
    @State private var selecting = false
    /// The aliases the user ticked. A stable identity set, never indices: the
    /// list re-sorts and re-filters underneath it.
    @State private var selection = Set<String>()
    /// The anchor for Shift-click ranges, also by alias.
    @State private var anchor: String?
    /// The hosts the confirmation was built from, so an external edit between
    /// planning and confirming can be detected instead of deleting blind.
    @State private var batchPlan: HostBatchPlan?

    private var hostsShown: Bool { layout.shown(.hosts) || searchRevealed }

    private var directory: HostDirectory {
        HostDirectory(hosts: workspace.hosts, groups: workspace.hostGroups, query: search)
    }

    var body: some View {
        let results = directory
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(L("主机")).font(.headline)
                Text(results.matches.count.formatted()).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if hostsShown {
                    if workspace.canImportHosts || workspace.canImportNetcatty {
                        // One import menu rather than two buttons: the two
                        // importers are independent capabilities and each entry
                        // appears only when its own is present.
                        Menu {
                            if workspace.canImportHosts {
                                Button(L("SSH 配置…")) { action = .importConfig }
                            }
                            if workspace.canImportNetcatty {
                                Button(L("Netcatty 备份…")) { action = .importNetcatty }
                                    .accessibilityIdentifier("host-import-netcatty")
                            }
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                        .help(L("导入主机")).accessibilityIdentifier("host-import")
                    }
                    moreMenu
                    if workspace.canWriteHosts {
                        Button(L("新增主机"), systemImage: "plus") { action = .create }
                            .help(L("新增主机")).accessibilityIdentifier("host-create")
                        // Batch selection is an explicit mode, never a modifier
                        // the user has to discover.
                        Button(selecting ? L("完成选择") : L("选择主机"),
                               systemImage: selecting ? "checkmark.circle.fill" : "checklist") {
                            toggleSelecting()
                        }
                        .help(selecting ? L("退出多选") : L("选择多台主机以批量操作"))
                        .accessibilityIdentifier("host-select-toggle")
                    }
                }
                RegionFoldButton(region: .hosts, shown: hostsShown) { layout.toggle(.hosts) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, compact ? 6 : 10)
            if hostsShown { searchField(results) }
            if results.sections.isEmpty {
                if !search.isEmpty {
                    VStack(spacing: 8) {
                        Text(L("没有匹配的主机")).foregroundStyle(.secondary)
                        Button(L("清除筛选")) { search = "" }.buttonStyle(.link)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 18)
                } else if !workspace.available {
                    VStack(spacing: 8) {
                        Text(L("正在等待本地服务")).foregroundStyle(.secondary)
                        Text(workspace.status)
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity).padding(.top, 18)
                    .accessibilityIdentifier("hosts-waiting-service")
                } else if let error = workspace.hostsReadError {
                    VStack(spacing: 8) {
                        Label(L("读取主机列表失败"), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L("重试")) { workspace.refresh() }
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity).padding(.top, 18)
                    .accessibilityIdentifier("hosts-read-failed")
                } else if !workspace.hostsLoaded {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(L("正在读取主机列表…"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 18)
                    .accessibilityIdentifier("hosts-loading")
                } else if workspace.isFirstUse {
                    // First use is only shown after a successful host read
                    // returned an empty list; loading, offline and failed reads
                    // are separate states above.
                    HostOnboardingCard(workspace: workspace, action: $action)
                } else {
                    VStack(spacing: 8) {
                        Text(L("还没有主机")).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 18)
                }
                Spacer()
            } else {
                hostList(results)
            }
            ForEach(workspace.connections.filter { connection in
                (connection.connected || connection.reconnecting)
                    && !workspace.hosts.contains { $0.name == connection.host }
            }, id: \.host) { connection in
                Button(L("断开 \(connection.host)"), systemImage: "link.badge.minus") {
                    workspace.retain(connection.host, connect: false)
                }
                .help(L("断开已改名或删除的主机的保持连接"))
                .disabled(!workspace.available || workspace.connectionRequests.contains(connection.host))
                .padding(10)
            }
            // The batch bar replaces the single-host actions while picking: two
            // action panels at once would make "which host does this apply to"
            // ambiguous, which is the whole question a batch has to answer.
            if selecting {
                Divider()
                batchBar(results)
            } else if let selected = workspace.selected, let host = results.matches.first(where: { $0.name == selected }) {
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
        .sheet(item: $batchPlan) { plan in
            HostBatchDeleteSheet(workspace: workspace, plan: plan, revision: workspace.hostRevision) {
                // Leaving the sheet always exits selection: the ticks described
                // hosts that may no longer exist.
                batchPlan = nil
                selecting = false
                selection.removeAll()
                anchor = nil
            }
        }
    }

    private func searchField(_ results: HostDirectory) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(L("搜索主机、分组或标签"), text: $search)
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
                Button(L("清除搜索"), systemImage: "xmark.circle.fill") { search = ""; searchFocused = true }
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

    /// The sidebar's "more" menu: read-only views that do not deserve their
    /// own sidebar button. The topology window is the only entry that opens a
    /// window; the overview entry only selects the activity segment.
    private var moreMenu: some View {
        Menu {
            Button(L("连接拓扑…"), systemImage: "point.3.connected.trianglepath.dotted") {
                workspace.topology.launch()
            }
            .accessibilityIdentifier("host-open-topology")
            Button(L("活动概览")) {
                workspace.activitySection = .overview
                workspace.mainPageRequest = .activity
            }
            .accessibilityIdentifier("host-open-overview")
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(L("更多主机视图"))
        .accessibilityLabel(L("更多主机视图"))
        .accessibilityIdentifier("host-more-menu")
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
                        if HostDirectory.isSectionExpanded(sectionId: section.id, query: search,
                                                           foldedGroups: layout.profile.foldedGroups) {
                            ForEach(section.hosts) { host in
                                hostRow(host, in: section.hosts)
                                    .id(host.name)
                                    // In selection mode a double click must not
                                    // connect: the user is picking hosts, and a
                                    // stray connect is the misfire this mode
                                    // exists to prevent.
                                    .onTapGesture(count: 2) {
                                        if selecting { toggle(host) } else { open(host.name, false) }
                                    }
                                    .onTapGesture {
                                        if selecting { toggle(host, in: section.hosts) }
                                        else { workspace.selected = host.name }
                                    }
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
        let folded = !HostDirectory.isSectionExpanded(sectionId: section.id, query: search,
                                                      foldedGroups: layout.profile.foldedGroups)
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
        .help(folded ? L("展开\(section.title)") : L("收起\(section.title)"))
        .accessibilityLabel(L("\(folded ? L("展开") : L("收起"))\(section.title)，\(section.hosts.count) 台主机"))
        .accessibilityIdentifier("group-\(section.id)")
    }

    private func hostRow(_ host: Host, in section: [Host]) -> some View {
        let sessions = workspace.tabs.live.filter { $0.matches(host) }
        let current = sessions.contains { $0 === workspace.terminal }
        let retained = workspace.connections.first { $0.host == host.name }
        let selected = workspace.selected == host.name
        let ticked = selecting && selection.contains(host.name)
        return HStack(spacing: 8) {
            // In selection mode the leading glyph becomes the checkbox, so the
            // row reads as "picked / not picked" rather than "has a terminal".
            if selecting {
                Image(systemName: ticked ? "checkmark.square.fill" : "square")
                    .frame(width: 16)
                    .foregroundStyle(ticked ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
            } else {
                // The dot means "has a live terminal", never "this row is selected".
                Image(systemName: current ? "terminal.fill" : "server.rack")
                    .frame(width: 16)
                    .foregroundStyle(current ? Color.accentColor : .secondary)
            }
            VStack(alignment: .leading, spacing: compact ? 0 : 2) {
                Text(host.name).fontWeight(.medium).lineLimit(1)
                if !compact {
                    Text(host.address).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                }
                if host.aiAllowed == false {
                    Text(L("仅人工操作")).font(.caption2).foregroundStyle(.orange)
                }
            }.lineLimit(1)
            Spacer(minLength: 0)
            if !sessions.isEmpty {
                Text("\(sessions.count)").font(.caption.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                    .help(L("已打开 \(sessions.count) 个终端"))
            }
            if retained?.connected == true || retained?.reconnecting == true {
                Image(systemName: "link").font(.caption).foregroundStyle(retained?.healthy == true ? .green : .orange)
                    .help(L("已为自动化保持 SSH 连接"))
            }
            // A discoverable "more" entry, so the row's actions are not
            // right-click-only. Hidden while picking hosts: the row's whole
            // surface is the checkbox there, and a nested menu would swallow
            // the click that is meant to tick it.
            if !selecting {
                Menu {
                    rowActions(host)
                } label: {
                    Image(systemName: "ellipsis").font(.caption)
                }
                .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
                .opacity(selected ? 1 : 0.55)
                .help(L("\(host.name) 的主机操作"))
                .accessibilityLabel(L("\(host.name) 的主机操作"))
                .accessibilityIdentifier("host-more-\(host.name)")
            }
        }
        .padding(.horizontal, 6).padding(.vertical, compact ? 3 : 4)
        .contentShape(Rectangle())
        // Browsing selection is a fill plus the row's own text colour, so it
        // stays readable in light mode and when the window is not key. In
        // selection mode the tick is the state, so the browse fill is dropped to
        // avoid two competing highlights.
        .background(selecting ? (ticked ? Color.accentColor.opacity(0.14) : .clear)
                              : (selected ? Color.accentColor.opacity(0.16) : .clear),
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
        .accessibilityLabel(selecting
                            ? L("\(rowLabel(host, sessions: sessions.count, retained: retained))，\(ticked ? L("已选择") : L("未选择"))")
                            : rowLabel(host, sessions: sessions.count, retained: retained))
        .accessibilityHint(selecting ? L("点按切换选择；Shift 点按选择一段连续主机") : L("双击打开终端，右键查看更多操作"))
        .help(selecting ? L("\(host.name) · 点按选择，Shift 点按连续选择")
                        : L("\(host.name) · \(host.address)\n双击打开终端，右键查看更多操作"))
        .contextMenu { rowActions(host) }
        // The default accessibility action must follow the mode, or a VoiceOver
        // user pressing a row in selection mode would browse instead of tick —
        // the mouse gesture and the AX action would disagree.
        .accessibilityAction(.default) {
            if selecting { toggle(host) } else { workspace.selected = host.name }
        }
        .accessibilityAction(named: Text(L("打开终端"))) { open(host.name, false) }
    }

    /// One complete sentence for the combined row: alias, address, live
    /// terminals, and the two states that are drawn as colour or an icon.
    private func rowLabel(_ host: Host, sessions: Int, retained: Connection?) -> String {
        var parts = [L("\(host.name)，\(host.address)")]
        if host.aiAllowed == false { parts.append(L("仅人工操作")) }
        if sessions > 0 { parts.append(L("已打开 \(sessions) 个终端")) }
        if retained?.connected == true || retained?.reconnecting == true {
            parts.append(retained?.healthy == true ? L("已保持连接") : L("保持连接异常"))
        }
        if workspace.selected == host.name { parts.append(L("已选中")) }
        return parts.joined(separator: L("，"))
    }

    /// Every action here is bound to the row it was opened on, not to whatever
    /// happens to be selected.
    @ViewBuilder private func rowActions(_ host: Host) -> some View {
        let existing = workspace.tabs.existing(for: host)
        if existing != nil {
            Button(L("回到终端")) { open(host.name, false) }
        } else {
            Button(L("打开终端")) { open(host.name, false) }
                .disabled(!workspace.available)
        }
        Button(L("在新标签页中连接")) { open(host.name, true) }
            .disabled(!workspace.available)
        if workspace.tabs.displayed && workspace.terminal != nil {
            ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                Button(L("\(direction.title)：\(host.name)"), systemImage: direction.icon) {
                    workspace.splitTerminal(direction, host: host.name)
                }
                .disabled(!workspace.canSplit(direction, host: host.name))
            }
        }
        Divider()
        Button(workspace.connections.first { $0.host == host.name }?.connected == true
               ? L("断开保持连接") : L("保持连接"),
               systemImage: "link") {
            let connected = workspace.connections.first { $0.host == host.name }?.connected == true
            workspace.retain(host.name, connect: !connected)
        }
        .disabled(!workspace.available || workspace.connectionRequests.contains(host.name))
        Divider()
        // Tunnels belong to a host, so the host's own menu is where one starts.
        Button(L("新建隧道…"), systemImage: "arrow.left.arrow.right") {
            workspace.selected = host.name
            workspace.openTunnelEditor = TunnelEditorDraft(host: host.name)
        }
        .disabled(!workspace.available)
        .accessibilityIdentifier("host-new-tunnel-\(host.name)")
        Button(L("执行命令…"), systemImage: "play.rectangle") {
            workspace.execution.launch(host: host.name)
        }
        .disabled(!workspace.available)
        .accessibilityIdentifier("host-exec-\(host.name)")
        // A playbook runs over SSH, so the host that was right-clicked is the
        // run target. Opening the window is all this does — nothing runs until
        // the user previews and confirms.
        Button(L("运行剧本…"), systemImage: "text.book.closed") {
            workspace.playbooks.launch(host: host.name)
        }
        .disabled(!workspace.available)
        .accessibilityIdentifier("host-playbooks-\(host.name)")
        Divider()
        if workspace.canWriteHosts { Button(L("编辑主机…")) { action = .edit(host) } }
        if workspace.canCheckFingerprint { Button(L("检查指纹…")) { action = .fingerprint(host) } }
        if workspace.canWriteHosts {
            Button(L("删除主机…"), role: .destructive) { action = .delete(host) }
        }
    }

    // MARK: Batch selection

    /// Enters or leaves batch selection. Leaving always clears the ticks, so the
    /// next entry starts from nothing rather than from a stale set the user
    /// cannot see.
    private func toggleSelecting() {
        selecting.toggle()
        if !selecting { selection.removeAll(); anchor = nil }
        searchFocused = false
    }

    /// Ticks or unticks one host. `Shift` extends from the anchor through the
    /// hosts currently *rendered* in that section — extending through hidden
    /// rows would select hosts the user cannot see.
    private func toggle(_ host: Host, in section: [Host]? = nil) {
        let shift = NSEvent.modifierFlags.contains(.shift)
        if shift, let anchor, let section,
           let from = section.firstIndex(where: { $0.name == anchor }),
           let to = section.firstIndex(where: { $0.name == host.name }) {
            let range = from <= to ? from...to : to...from
            selection.formUnion(section[range].map(\.name))
        } else {
            if selection.contains(host.name) { selection.remove(host.name) } else { selection.insert(host.name) }
        }
        anchor = host.name
    }

    /// The aliases the list is actually showing: matches minus folded groups.
    private func visibleNames(_ results: HostDirectory) -> Set<String> {
        Set(results.sections
            .filter {
                HostDirectory.isSectionExpanded(sectionId: $0.id, query: search,
                                                foldedGroups: layout.profile.foldedGroups)
            }
            .flatMap { $0.hosts.map(\.name) })
    }

    private func selectAll(_ results: HostDirectory) {
        // "All" means all *matching* hosts, including ones in folded groups:
        // the filter is the user's stated scope, folding is just a view state.
        selection.formUnion(results.matches.map(\.name))
        anchor = results.matches.last?.name
    }

    /// The batch action bar. It exists only while picking, and it says how many
    /// are ticked and how many of those the current filter hides — a filtered
    /// batch that silently deletes more than the list shows is the failure this
    /// line prevents.
    private func batchBar(_ results: HostDirectory) -> some View {
        let visible = visibleNames(results)
        let hidden = selection.subtracting(visible)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(L("已选 \(selection.count) 台")).font(.callout.weight(.medium))
                    .accessibilityIdentifier("host-batch-count")
                Spacer()
                Button(L("全选")) { selectAll(results) }
                    .disabled(results.matches.isEmpty)
                    .accessibilityIdentifier("host-batch-all")
                Button(L("清空")) { selection.removeAll(); anchor = nil }
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier("host-batch-clear")
            }
            .buttonStyle(.borderless).font(.callout)
            if !hidden.isEmpty {
                // Naming the hidden ones is what makes a filtered batch honest.
                Text(L("其中 \(hidden.count) 台被当前筛选隐藏：\(hidden.sorted().joined(separator: L("、")))"))
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("host-batch-hidden")
            }
            HStack(spacing: 6) {
                Button(L("删除所选（\(selection.count)）…"), role: .destructive) {
                    batchPlan = workspace.planBatchDelete(selected: selection, visible: visible)
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(selection.isEmpty || !workspace.canWriteHosts)
                .accessibilityIdentifier("host-batch-delete")
                Spacer()
                Button(L("取消")) { toggleSelecting() }
                    .accessibilityIdentifier("host-batch-cancel")
            }
        }
        .padding(12)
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
                    Button(L("编辑"), systemImage: "pencil") { action = .edit(host) }
                        .help(L("编辑主机")).accessibilityIdentifier("host-edit")
                }
                if workspace.canCheckFingerprint {
                    Button(L("检查指纹"), systemImage: "checkmark.shield") { action = .fingerprint(host) }
                        .help(L("检查主机指纹")).accessibilityIdentifier("host-fingerprint")
                }
                if workspace.canWriteHosts {
                    Button(L("删除"), systemImage: "trash") { action = .delete(host) }
                        .help(L("删除主机")).accessibilityIdentifier("host-delete")
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            HStack(spacing: 6) {
                Button { open(host.name, active) } label: {
                    Label(active ? L("新建终端标签页") : (existing == nil ? L("打开终端") : L("回到终端")),
                          systemImage: active ? "plus" : "terminal")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier(active ? "new-host-tab" : "open-terminal")
                if existing != nil && !active {
                    Button(L("新建标签页"), systemImage: "plus.square.on.square") { open(host.name, true) }
                        .labelStyle(.iconOnly).help(L("为 \(host.name) 新开一个独立终端"))
                        .accessibilityIdentifier("new-host-tab")
                }
            }.disabled(!workspace.available)
            Button(connected ? L("断开保持连接") : L("保持连接"), systemImage: connected ? "link.badge.minus" : "link") {
                workspace.retain(host.name, connect: !connected)
            }
            .buttonStyle(.borderless).font(.callout)
            .disabled(!workspace.available || workspace.connectionRequests.contains(host.name))
            .help(connection?.lastError ?? L("供自动化执行命令时复用，独立于终端标签页"))
            .accessibilityIdentifier("retain")
            if workspace.connectionRequests.contains(host.name) || connection?.reconnecting == true || connection?.lastError != nil {
                Text(connection?.lastError ?? (connection?.reconnecting == true ? L("正在重新连接…") : L("正在处理…")))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).accessibilityIdentifier("retained-status")
            }
        }.padding(12)
    }
}
