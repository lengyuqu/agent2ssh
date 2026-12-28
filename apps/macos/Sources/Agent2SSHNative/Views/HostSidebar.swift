import AppKit
import SwiftUI

struct HostSidebarFilterState {
    struct Settings: Equatable {
        var query = ""
        var attributes = HostAttributeFilter()
        var expanded = false
        var revealedGroup: String?
    }

    var current = Settings()
    private(set) var saved: Settings?

    mutating func suspend(revealing group: String?) {
        if saved == nil { saved = current }
        current = Settings(revealedGroup: group)
    }

    mutating func restore() {
        guard let saved else { return }
        current = saved
        self.saved = nil
    }

    func hiddenTerminalHost(_ active: Host?, in results: HostDirectory) -> Host? {
        guard let active, HostDirectory.isFiltering(query: current.query, attributeFilter: current.attributes),
              !results.matches.contains(where: { $0.name == active.name }) else { return nil }
        return active
    }
}

struct HostSidebar: View {
    @Bindable var workspace: Workspace
    @Environment(\.openSettings) private var openSettings
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    @Bindable var layout: LayoutPreferences
    var compact = false
    var onSearchFocusChange: (Bool) -> Void = { _ in }
    var onServicePresentationChange: (Bool) -> Void = { _ in }
    @State private var filters = HostSidebarFilterState()
    private var search: String { filters.current.query }
    private var filter: HostAttributeFilter { filters.current.attributes }
    private var revealedGroup: String? { filters.current.revealedGroup }
    @State private var scrollRequest: Workspace.HostReveal?
    private var foldedGroups: Set<String> {
        var groups = layout.profile.foldedGroups
        if let revealedGroup { groups.remove(revealedGroup) }
        return groups
    }
    /// Which optional host attributes the rows show. Persisted under its own
    /// key in `HostDisplayPreferences`, separate from the temporary filter.
    @State private var displayPreferences = HostDisplayPreferences.load()
    @AppStorage(HostSortOrder.sidebarDefaultsKey) private var sortOrder: HostSortOrder = .defaultOrder
    @FocusState private var searchFocused: Bool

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

    private var retainedHostsForSorting: Set<String>? {
        workspace.connectionsLoaded ? workspace.retainedHosts : nil
    }

    private var directory: HostDirectory {
        HostDirectory(hosts: workspace.hosts, groups: workspace.hostGroups, query: search,
                      attributeFilter: filter, sortOrder: sortOrder, retainedHosts: retainedHostsForSorting)
    }

    var body: some View {
        let results = directory
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(L("主机")).font(.headline)
                if !workspace.hosts.isEmpty {
                    Text(results.matches.count.formatted()).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("host-match-count")
                }
                Spacer()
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
                    if !workspace.hosts.isEmpty {
                        Button(selecting ? L("完成选择") : L("选择主机"),
                               systemImage: selecting ? "checkmark.circle.fill" : "checklist") {
                            toggleSelecting()
                        }
                        .help(selecting ? L("退出多选") : L("选择多台主机以批量操作"))
                        .accessibilityIdentifier("host-select-toggle")
                    }
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, compact ? 6 : 10)
            RemoteWorkflowPicker(local: workspace, showFileButton: false,
                                 onPresentationChange: onServicePresentationChange, inHostSidebar: true)
            if !workspace.hosts.isEmpty {
                searchField
                filterBar()
                filterContext(results)
            }
            if results.sections.isEmpty {
                emptyState(results)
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
            if selecting && !workspace.hosts.isEmpty {
                Divider()
                batchBar(results)
            } else if let selected = workspace.selected, let host = results.matches.first(where: { $0.name == selected }) {
                Divider()
                hostActions(host)
            }
        }
        .nativeSidebarTheme()
        .onChange(of: workspace.hostReveal, initial: true) { _, request in
            guard let request, !request.openTerminal,
                  workspace.presentedHostRevealID != request.id, request.alias == workspace.selected,
                  let host = workspace.hosts.first(where: { $0.name == request.alias }) else { return }
            workspace.presentedHostRevealID = request.id
            revealRow(host, request: request)
        }
        .onChange(of: searchFocused) { _, focused in onSearchFocusChange(focused) }
        .onDisappear { if searchFocused { onSearchFocusChange(false) } }
        .onChange(of: workspace.searchFocus) {
            searchFocused = !workspace.hosts.isEmpty
        }
        .onChange(of: workspace.hostRevision) {
            filters = HostSidebarFilterState()
            scrollRequest = nil
        }
        .onChange(of: workspace.isFirstUse) { _, isFirstUse in
            guard isFirstUse else { return }
            filters = HostSidebarFilterState()
            scrollRequest = nil
            if selecting { toggleSelecting() }
        }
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

    /// Distinct empty/zero-match/read-failure presentations. The ordering
    /// lives in `HostSidebarEmptyState`, so a failed read never looks like an
    /// empty configuration and a filter with no hits never looks like no hosts.
    @ViewBuilder private func emptyState(_ results: HostDirectory) -> some View {
        let state = HostSidebarEmptyState.resolve(
            available: workspace.available, status: workspace.status,
            hostsLoaded: workspace.hostsLoaded, hostsReadError: workspace.hostsReadError,
            totalHosts: workspace.hosts.count, matchCount: results.matches.count,
            isFirstUse: workspace.isFirstUse)
        if let state {
            switch state {
            case .waitingService:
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
            case .loading:
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L("正在读取主机列表…"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.top, 18)
                .accessibilityIdentifier("hosts-loading")
            case .readFailed(let error):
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
            case .noMatch(let total):
                VStack(spacing: 8) {
                    Text(L("没有匹配的主机")).foregroundStyle(.secondary)
                        .accessibilityIdentifier("hosts-no-match")
                    Text(L("当前搜索或属性筛选没有命中任何主机。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("清除筛选")) { clearSearchAndFilters() }.buttonStyle(.link)
                        .accessibilityIdentifier("host-clear-filters")
                    Text(L("\(total) 台主机"))
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity).padding(.top, 18)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("hosts-no-match-panel")
            case .firstUse, .noHosts:
                VStack(spacing: 8) {
                    Text(L("还没有主机")).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).padding(.top, 18)
                .accessibilityIdentifier("hosts-empty")
            }
        }
    }

    // MARK: Attribute filter and display fields

    /// The temporary attribute filter bar. The filter itself is never stored;
    /// the display-field choice beside it has its own persisted preference.
    private func filterBar() -> some View {
        let catalog = HostAttributeCatalog(hosts: workspace.hosts)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    filters.current.expanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: filter.isActive
                              ? "line.3.horizontal.decrease.circle.fill"
                              : "line.3.horizontal.decrease.circle")
                        Text(L("属性筛选"))
                        if filter.activeCount > 0 {
                            Text("\(filter.activeCount)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 4)
                                .background(Color.accentColor.opacity(0.2), in: Capsule())
                        }
                    }
                }
                .buttonStyle(.borderless).font(.caption)
                .help(L("按环境、角色、负责人或标签筛选主机"))
                .accessibilityLabel(L("属性筛选"))
                .accessibilityValue("\(filter.activeCount)")
                .accessibilityIdentifier("host-filter-toggle")
                if filter.isActive {
                    Button(L("清除全部")) { changeFilter { $0.clearAll() } }
                        .buttonStyle(.link).font(.caption)
                        .accessibilityIdentifier("host-filter-clear-all")
                }
                Spacer(minLength: 0)
                HostSortMenu(order: $sortOrder, identifier: "host-sort")
                displayFieldsMenu
            }
            if filters.current.expanded {
                VStack(spacing: 4) {
                    ForEach(HostAttribute.allCases) { attribute in
                        filterMenu(attribute, catalog: catalog)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("host-filter-panel")
            }
            if filter.isActive {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(filter.tokens) { token in
                            filterChip(token)
                        }
                    }
                }
                .accessibilityIdentifier("host-filter-chips")
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func filterMenu(_ attribute: HostAttribute,
                            catalog: HostAttributeCatalog) -> some View {
        let options = catalog.options(for: attribute)
        let selection = filter[attribute]
        let summary = filter.summary(for: attribute)
        return Menu {
            if options.values.isEmpty && !options.hasUnset {
                Text(L("没有可选值"))
            }
            if options.hasUnset {
                Toggle(L("未设置"), isOn: Binding(
                    get: { filter[attribute].includesUnset },
                    set: { _ in changeFilter { $0.toggleUnset(attribute) } }))
                    .accessibilityIdentifier("host-filter-\(attribute.rawValue)-unset")
            }
            if !options.values.isEmpty {
                if options.hasUnset { Divider() }
                ForEach(options.values, id: \.self) { value in
                    Toggle(value, isOn: Binding(
                        get: { filter[attribute].values.contains(value) },
                        set: { _ in changeFilter { $0.toggle(attribute, value: value) } }))
                        .accessibilityIdentifier("host-filter-\(attribute.rawValue)-value")
                }
            }
            Divider()
            Button(L("清除 \(attribute.title) 筛选")) { changeFilter { $0.clear(attribute) } }
                .disabled(selection.isEmpty)
                .accessibilityIdentifier("host-filter-\(attribute.rawValue)-clear")
        } label: {
            HStack(spacing: 5) {
                Text(attribute.title).font(.caption.weight(.medium))
                Spacer(minLength: 4)
                Text(summary ?? L("全部"))
                    .font(.caption)
                    .foregroundStyle(selection.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .frame(maxWidth: .infinity)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .frame(maxWidth: .infinity)
        .help(selection.isEmpty ? attribute.title : L("\(attribute.title)：\(summary ?? "")"))
        .accessibilityLabel(L("\(attribute.title)：\(summary ?? L("全部"))"))
        .accessibilityValue(summary ?? L("全部"))
        .accessibilityIdentifier("host-filter-\(attribute.rawValue)")
    }

    private func filterChip(_ token: HostAttributeFilter.Token) -> some View {
        Button { changeFilter { $0.remove(token) } } label: {
            HStack(spacing: 3) {
                Text(token.display).lineLimit(1).truncationMode(.tail)
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
            }
            .font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .frame(maxWidth: 160, alignment: .leading)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(token.label)
        .accessibilityLabel(token.label)
        .accessibilityIdentifier(token.accessibilityIdentifier)
    }

    private var displayFieldsMenu: some View {
        Menu {
            ForEach(HostAttribute.allCases) { attribute in
                Toggle(attribute.title, isOn: Binding(
                    get: { displayPreferences.shows(attribute) },
                    set: { value in
                        var next = displayPreferences
                        next.set(attribute, value)
                        displayPreferences = next
                        next.save()
                    }))
                    .accessibilityIdentifier("host-fields-\(attribute.rawValue)")
            }
            Divider()
            Button(L("全部隐藏")) {
                displayPreferences = .none
                displayPreferences.save()
            }
            .disabled(!displayPreferences.isActive)
            .accessibilityIdentifier("host-fields-hide-all")
        } label: {
            Image(systemName: displayPreferences.isActive
                  ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(L("显示字段"))
        .accessibilityLabel(L("显示字段"))
        .accessibilityIdentifier("host-fields-menu")
    }

    /// Optional attribute rows on a host row. Long values truncate inside the
    /// row, with the full text in help and the combined row accessibility
    /// label; the compact layout joins them into up to two short lines.
    @ViewBuilder private func hostAttributes(_ host: Host) -> some View {
        let rows = displayPreferences.displayRows(for: host)
        if !rows.isEmpty {
            if compact {
                Text(rows.map(\.accessibleText).joined(separator: " · "))
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(rows.map(\.accessibleText).joined(separator: "\n"))
                    .accessibilityHidden(true)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(row.label).font(.caption2).foregroundStyle(.tertiary)
                                .fixedSize()
                            Text(row.value).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .help(row.accessibleText)
                        .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    /// Keeps the browsed selection on a host that actually survives the
    /// current filter, and lets keyboard arrows start from the first match.
    private func reconcileSelection() {
        let names = directory.matches.map(\.name)
        if let selected = workspace.selected, names.contains(selected) { return }
        workspace.selected = names.first
    }

    private func changeFilter(_ change: (inout HostAttributeFilter) -> Void) {
        change(&filters.current.attributes)
        reconcileSelection()
    }

    private func clearSearchAndFilters() {
        filters.current.query = ""
        changeFilter { $0.clearAll() }
    }

    private func revealRow(_ host: Host, request: Workspace.HostReveal) {
        let group = host.group ?? "default"
        let foldedGroup = layout.profile.foldedGroups.contains(group) ? group : nil
        if directory.matches.contains(where: { $0.name == host.name }) {
            filters.current.revealedGroup = foldedGroup
        } else {
            filters.suspend(revealing: foldedGroup)
        }
        scrollRequest = request
    }

    @ViewBuilder private func filterContext(_ results: HostDirectory) -> some View {
        let active = workspace.tabs.displayed
            ? workspace.terminal.flatMap { session in workspace.hosts.first(where: session.matches) }
            : nil
        let hidden = filters.hiddenTerminalHost(active, in: results)
        if hidden != nil || filters.saved != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let hidden {
                    Text(L("当前终端 \(hidden.name) 不在筛选结果中"))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("host-active-outside-filter")
                    Button(L("定位当前主机")) {
                        guard workspace.tabs.displayed, let session = workspace.terminal,
                              let host = workspace.hosts.first(where: session.matches),
                              filters.hiddenTerminalHost(host, in: directory) != nil else { return }
                        workspace.selected = host.name
                        searchFocused = false
                        revealRow(host, request: Workspace.HostReveal(alias: host.name, openTerminal: false))
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("host-locate-active")
                }
                if filters.saved != nil {
                    Button(L("恢复原筛选")) {
                        scrollRequest = nil
                        filters.restore()
                    }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("host-restore-filters")
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
    }

    private func setSearch(_ query: String) {
        filters.current.query = query
        if !query.isEmpty { workspace.selected = directory.matches.first?.name }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(L("搜索主机、分组或标签"), text: Binding(get: { search }, set: setSearch))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("host-search")
                .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                    guard searchFocused, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                    else { return .ignored }
                    workspace.selected = directory.move(workspace.selected, by: press.key == .upArrow ? -1 : 1)
                    return .handled
                }
                .onSubmit {
                    guard !selecting, let host = directory.target(workspace.selected) else { return }
                    searchFocused = false
                    open(host.name, false)
                }
                .onExitCommand {
                    if !search.isEmpty { setSearch("") }
                    else { searchFocused = false; workspace.terminal?.focus() }
                }
            if !search.isEmpty {
                Button(L("清除搜索"), systemImage: "xmark.circle.fill") { setSearch(""); searchFocused = true }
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
                                                           attributeFilter: filter,
                                                           foldedGroups: foldedGroups) {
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
            .task(id: scrollRequest) {
                guard let request = scrollRequest else { return }
                await Task.yield()
                guard !Task.isCancelled, workspace.selected == request.alias else { return }
                reader.scrollTo(request.alias, anchor: .center)
            }
            .onChange(of: workspace.selected) { _, name in
                if let name { reader.scrollTo(name, anchor: .center) }
            }
        }
    }

    /// The group header folds the group and remembers it per mode. The key is
    /// the daemon's stable group id, never the display name.
    private func groupHeader(_ section: HostSection) -> some View {
        let folded = !HostDirectory.isSectionExpanded(sectionId: section.id, query: search,
                                                      attributeFilter: filter,
                                                      foldedGroups: foldedGroups)
        return Button {
            if revealedGroup == section.id { filters.current.revealedGroup = nil }
            else { layout.toggleGroup(section.id) }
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
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                Text(host.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if !compact {
                    Text(host.address).font(.caption).foregroundStyle(.secondary)
                        .truncationMode(.middle).lineLimit(1)
                }
                hostAttributes(host)
                if host.aiAllowed == false {
                    Text(L("仅人工操作")).font(.caption2).foregroundStyle(.orange).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Combine the text only. The adjacent actions menu must remain
            // a separate keyboard and VoiceOver target.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(selecting
                                ? L("\(rowLabel(host, sessions: sessions.count, retained: retained, display: displayPreferences))，\(ticked ? L("已选择") : L("未选择"))")
                                : rowLabel(host, sessions: sessions.count, retained: retained, display: displayPreferences))
            .accessibilityIdentifier("host-row-\(host.name)")
            .accessibilityHint(selecting ? L("点按切换选择；Shift 点按选择一段连续主机") : L("双击打开终端，右键查看更多操作"))
            // The default accessibility action must follow the mode, or a VoiceOver
            // user pressing a row in selection mode would browse instead of tick —
            // the mouse gesture and the AX action would disagree.
            .accessibilityAction(.default) {
                if selecting { toggle(host) } else { workspace.selected = host.name }
            }
            .accessibilityAction(named: Text(L("打开终端"))) { open(host.name, false) }
            Spacer(minLength: 0)
            if !sessions.isEmpty {
                Text("\(sessions.count)").font(.caption.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                    .fixedSize()
                    .help(L("已打开 \(sessions.count) 个终端"))
                    .accessibilityHidden(true)
            }
            if retained?.connected == true || retained?.reconnecting == true {
                Image(systemName: "link").font(.caption).foregroundStyle(retained?.healthy == true ? .green : .orange)
                    .fixedSize()
                    .help(L("已为自动化保持 SSH 连接"))
                    .accessibilityHidden(true)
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
        .background((selecting ? ticked : selected) ? NativeAppColors.sidebarSelection : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            if current {
                Capsule().fill(NativeAppColors.sidebarAccent).frame(width: 2.5).padding(.vertical, 4)
            }
        }
        .help(selecting ? L("\(host.name) · 点按选择，Shift 点按连续选择")
                        : L("\(host.name) · \(host.address)\n双击打开终端，右键查看更多操作"))
        .contextMenu { rowActions(host) }
    }

    /// One complete sentence for the combined row: alias, address, live
    /// terminals, and the two states that are drawn as colour or an icon.
    private func rowLabel(_ host: Host, sessions: Int, retained: Connection?,
                          display: HostDisplayPreferences = .none) -> String {
        var parts = [L("\(host.name)，\(host.address)")]
        if host.aiAllowed == false { parts.append(L("仅人工操作")) }
        if sessions > 0 { parts.append(L("已打开 \(sessions) 个终端")) }
        if retained?.connected == true || retained?.reconnecting == true {
            parts.append(retained?.healthy == true ? L("已保持连接") : L("保持连接异常"))
        }
        if workspace.selected == host.name { parts.append(L("已选中")) }
        for row in display.displayRows(for: host) { parts.append(row.accessibleText) }
        return parts.joined(separator: L("，"))
    }

    /// Every action here is bound to the row it was opened on, not to whatever
    /// happens to be selected.
    @ViewBuilder private func rowActions(_ host: Host) -> some View {
        let existing = workspace.tabs.existing(for: host)
        let filesTarget = IndependentFileHostTarget(workspace: workspace, alias: host.name, matching: host)
        if existing != nil {
            Button(L("回到终端")) { open(host.name, false) }
        } else {
            Button(L("打开终端")) { open(host.name, false) }
                .disabled(!workspace.available)
        }
        Button(L("在新标签页中连接")) { open(host.name, true) }
            .disabled(!workspace.available)
        Button(L("打开文件管理"), systemImage: "folder") {
            workspace.fileBrowser.open(workspace, target: filesTarget)
        }
        .accessibilityIdentifier("host-open-files-\(host.name)")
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
        if workspace.canForgetSystemTrust && workspace.isPresentedService {
            let target = LocalSystemTrustTarget(workspace: workspace, host: host)
            Button(L("移除 OpenSSH 信任记录…"), systemImage: "checkmark.shield") {
                if workspace.showSystemTrust(for: target) { openSettings() }
            }
            .accessibilityIdentifier("host-forget-system-trust-\(host.name)")
        }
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
           let names = HostDirectory.range(from: anchor, through: host.name, in: section) {
            selection.formUnion(names)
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
                                                attributeFilter: filter,
                                                foldedGroups: foldedGroups)
            }
            .flatMap { $0.hosts.map(\.name) })
    }

    private func selectAll(_ results: HostDirectory) {
        // "All" means all *matching* hosts, including ones in folded groups:
        // the search/attribute filters are the user's stated scope, folding is
        // just a view state.
        selection.formUnion(results.matches.map(\.name))
        anchor = results.matches.last?.name
    }

    /// The batch action bar. It exists only while picking, and it says how many
    /// are ticked and how many of those the current filter hides — a filtered
    /// batch that silently deletes more than the list shows is the failure this
    /// line prevents.
    private func batchBar(_ results: HostDirectory) -> some View {
        let visible = visibleNames(results)
        let existing = Set(workspace.hosts.map(\.name))
        let missing = selection.subtracting(existing)
        // Only hosts that still exist can be hidden by a filter; a renamed or
        // deleted selection is reported separately as skipped by the plan.
        let hidden = selection.intersection(existing).subtracting(visible)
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
                    // Missing hosts are added to the plan's visible set so the
                    // sheet reports them as skipped instead of filter-hidden.
                    batchPlan = workspace.planBatchDelete(selected: selection,
                                                          visible: visible.union(missing))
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
        let filesTarget = IndependentFileHostTarget(workspace: workspace, alias: host.name, matching: host)
        let connection = workspace.connections.first { $0.host == host.name }
        let connected = connection?.connected == true || connection?.reconnecting == true
        let existing = workspace.tabs.existing(for: host)
        let active = existing != nil && existing === workspace.terminal && workspace.tabs.displayed
        return VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(host.name).font(.headline)
                    .accessibilityIdentifier("selected-host")
                Text(host.address).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("selected-host-address")
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            HStack {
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
            Button(L("打开文件管理"), systemImage: "folder") {
                workspace.fileBrowser.open(workspace, target: filesTarget)
            }
            .buttonStyle(.borderless).font(.callout)
            .accessibilityIdentifier("selected-host-open-files-\(host.name)")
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
