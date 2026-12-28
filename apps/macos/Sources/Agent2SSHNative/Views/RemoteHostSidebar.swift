import SwiftUI

struct RemoteHostSidebar: View {
    let workspace: Workspace
    let service: String
    @FocusState.Binding private var searching: Bool
    let openTerminalPage: () -> Void
    let onReveal: (Workspace.HostReveal) -> Void

    @AppStorage private var storedPreferences: Data
    @State private var state = RemoteHostDirectoryState()
    @State private var connectionConfirmation: RemoteConnectionPlan?
    @State private var scrollTarget: RemoteHostScrollTarget?
    @State private var filterPresented = false
    @State private var fieldsPresented = false
    @State private var activeAttribute = HostAttribute.env

    init(workspace: Workspace, service: String, searching: FocusState<Bool>.Binding,
         openTerminalPage: @escaping () -> Void, onReveal: @escaping (Workspace.HostReveal) -> Void) {
        self.workspace = workspace
        self.service = service
        _searching = searching
        self.openTerminalPage = openTerminalPage
        self.onReveal = onReveal
        _storedPreferences = AppStorage(wrappedValue: Data(), RemoteHostDirectoryPreferences.defaultsKey(service: service))
    }

    private var preferences: RemoteHostDirectoryPreferences { .init(data: storedPreferences) }

    private func updatePreferences(_ update: (inout RemoteHostDirectoryPreferences) -> Void) {
        var next = preferences
        update(&next)
        if let data = next.encode() { storedPreferences = data }
    }

    private var groupIDsToRead: Set<String>? {
        guard workspace.canReadRegisteredHostGroups, !workspace.hosts.isEmpty else { return nil }
        return Set(workspace.hosts.map { $0.group ?? "default" })
    }

    private var directory: HostDirectory {
        state.directory(hosts: workspace.hosts,
                        groups: workspace.canReadRegisteredHostGroups ? workspace.hostGroups : [],
                        sort: preferences.sort, connectionState: workspace.remoteConnectionState)
    }

    var body: some View {
        let results = directory
        let connectionState = workspace.remoteConnectionState
        VStack(alignment: .leading, spacing: 6) {
            Label(L("远程服务 · \(service)"), systemImage: "server.rack")
                .font(.callout)
                .lineLimit(1).truncationMode(.middle).help(service)
                .padding(.horizontal, 6).padding(.top, 6)
                .accessibilityIdentifier("remote-workflow-host-service")
            toolbar(count: results.matches.count)
            if let summary = connectionState.summary {
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("remote-workflow-host-status-summary")
            }
            if let issue = workspace.remoteConnectionControlIssue, issue != connectionState.summary {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .accessibilityIdentifier("remote-workflow-connection-controls-unavailable")
            }
            if let plan = connectionConfirmation {
                RemoteConnectionConfirmation(plan: plan, cancel: { connectionConfirmation = nil }) {
                    connectionConfirmation = nil
                    workspace.submitRemoteConnection(plan)
                }
                .padding(.horizontal, 6)
            }
            hostList(results)
            if !workspace.remoteAllowsTerminal {
                Text(L("此服务的命令范围允许受控执行。交互终端需要允许交互的登记及令牌。"))
                    .font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .frame(width: 205)
        .task(id: groupIDsToRead) {
            if groupIDsToRead != nil { workspace.refreshRegisteredHostGroups() }
        }
        .onChange(of: workspace.hostReveal, initial: true) { _, request in
            guard let request, workspace.presentedHostRevealID != request.id,
                  let target = RemoteHostScrollTarget(request, in: workspace) else { return }
            workspace.presentedHostRevealID = request.id
            state.reveal(target.host, in: results, foldedGroups: preferences.foldedGroups)
            scrollTarget = target
            onReveal(request)
        }
        .onChange(of: workspace.instanceToken) { _, _ in connectionConfirmation = nil }
        .onDisappear { connectionConfirmation = nil }
    }

    private func toolbar(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(L("搜索主机"), text: $state.query)
                    .focused($searching)
                    .accessibilityIdentifier("remote-workflow-host-search")
                Button(L("刷新连接状态"), systemImage: "arrow.clockwise") { workspace.refreshRemoteConnections() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .disabled(!workspace.available || !workspace.isPresentedService)
                    .help(L("刷新连接状态"))
                    .accessibilityIdentifier("remote-workflow-connections-refresh")
            }
            HStack(spacing: 8) {
                Button {
                    filterPresented.toggle()
                } label: {
                    Image(systemName: state.filter.isActive
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .buttonStyle(.borderless)
                .help(L("属性筛选"))
                .accessibilityLabel(L("属性筛选"))
                .accessibilityValue(state.filter.activeCount.formatted())
                .accessibilityIdentifier("remote-workflow-host-filter-toggle")
                .popover(isPresented: $filterPresented, arrowEdge: .trailing) {
                    filters
                }

                HostSortMenu(order: Binding(get: { preferences.sort }, set: { order in
                    updatePreferences { $0.sort = order }
                }), identifier: "remote-workflow-host-sort")
                fieldsButton
                Spacer(minLength: 0)
                if state.isFiltering {
                    Button(L("清除全部"), systemImage: "xmark.circle") { state.clear() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help(L("清除全部"))
                        .accessibilityIdentifier("remote-workflow-host-clear")
                }
            }

            Text(L("匹配 \(count) / 共 \(workspace.hosts.count) 台主机"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("remote-workflow-host-result-count")
        }
        .padding(6)
    }

    private var filters: some View {
        let catalog = HostAttributeCatalog(hosts: workspace.hosts)
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(HostAttribute.allCases) { attribute in
                Button {
                    activeAttribute = attribute
                } label: {
                    HStack {
                        Text(attribute.title)
                        Spacer(minLength: 6)
                        Text(state.filter.summary(for: attribute) ?? L("全部"))
                            .foregroundStyle(.secondary).lineLimit(1)
                        if activeAttribute == attribute {
                            Image(systemName: "chevron.down").accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(activeAttribute == attribute ? .isSelected : [])
                .accessibilityIdentifier("remote-workflow-host-filter-\(attribute.rawValue)")
                if activeAttribute == attribute {
                    filterOptions(attribute, options: catalog.options(for: attribute))
                }
            }
        }
        .padding(12)
        .frame(width: 245)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-workflow-host-filter-panel")
    }

    private func filterOptions(_ attribute: HostAttribute, options: HostAttributeCatalog.Options) -> some View {
        let prefix = "remote-workflow-host-filter-\(attribute.rawValue)"
        return VStack(alignment: .leading, spacing: 6) {
            if !options.hasUnset && options.values.isEmpty {
                Text(L("没有可选值")).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .vertical) {
                    filterValues(attribute, options: options, prefix: prefix)
                    ScrollView {
                        filterValues(attribute, options: options, prefix: prefix)
                    }
                }
                .frame(maxHeight: 150)
            }
            Button(L("清除 \(attribute.title) 筛选")) { state.filter.clear(attribute) }
                .buttonStyle(.link)
                .disabled(state.filter[attribute].isEmpty)
                .accessibilityIdentifier("\(prefix)-clear")
        }
        .padding(.leading, 10)
        .font(.caption)
    }

    private func filterValues(_ attribute: HostAttribute, options: HostAttributeCatalog.Options,
                              prefix: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if options.hasUnset {
                Toggle(L("未设置"), isOn: Binding(get: { state.filter[attribute].includesUnset }, set: { enabled in
                    if enabled != state.filter[attribute].includesUnset { state.filter.toggleUnset(attribute) }
                }))
                .accessibilityIdentifier("\(prefix)-unset")
            }
            ForEach(options.values, id: \.self) { value in
                Toggle(value, isOn: Binding(get: { state.filter[attribute].values.contains(value) }, set: { enabled in
                    if enabled != state.filter[attribute].values.contains(value) {
                        state.filter.toggle(attribute, value: value)
                    }
                }))
                .accessibilityIdentifier("\(prefix)-value-\(value)")
            }
        }
        .toggleStyle(.checkbox)
        .lineLimit(1)
    }

    private var fieldsButton: some View {
        Button {
            fieldsPresented.toggle()
        } label: {
            Image(systemName: preferences.display.isActive
                  ? "list.bullet.rectangle.fill" : "list.bullet.rectangle")
        }
        .buttonStyle(.borderless)
        .help(L("显示字段"))
        .accessibilityLabel(L("显示字段"))
        .accessibilityIdentifier("remote-workflow-host-fields-menu")
        .popover(isPresented: $fieldsPresented, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(HostAttribute.allCases) { attribute in
                    Toggle(attribute.title, isOn: Binding(get: { preferences.display.shows(attribute) }, set: { shown in
                        updatePreferences { $0.display.set(attribute, shown) }
                    }))
                    .accessibilityIdentifier("remote-workflow-host-fields-\(attribute.rawValue)")
                }
                Button(L("全部隐藏")) { updatePreferences { $0.display = .none } }
                    .buttonStyle(.link)
                    .disabled(preferences.display.isEmpty)
                    .accessibilityIdentifier("remote-workflow-host-fields-hide-all")
            }
            .padding(12)
            .toggleStyle(.checkbox)
        }
    }

    private func hostList(_ results: HostDirectory) -> some View {
        let settings = preferences
        let statuses = workspace.remoteConnectionState.statuses
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if results.sections.isEmpty {
                        if !workspace.available {
                            Text(workspace.status).foregroundStyle(.secondary)
                        } else if state.isFiltering && !workspace.hosts.isEmpty {
                            Text(L("没有匹配的主机")).foregroundStyle(.secondary)
                        } else {
                            Text(L("还没有主机")).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(results.sections) { section in
                        groupHeader(section, expanded: state.isExpanded(section.id, preferences: settings))
                        if state.isExpanded(section.id, preferences: settings) {
                            ForEach(section.hosts) { host in
                                hostRow(host, status: statuses[host.name], display: settings.display)
                                    .id(host.name)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
            }
            .accessibilityIdentifier("remote-workflow-host-list")
            .task(id: scrollTarget?.request.id) {
                guard let target = scrollTarget else { return }
                await Task.yield()
                guard !Task.isCancelled, target.matches(workspace),
                      let section = directory.sections.first(where: {
                          $0.hosts.contains { $0.name == target.request.alias }
                      }),
                      state.isExpanded(section.id, preferences: preferences) else { return }
                reader.scrollTo(target.request.alias, anchor: .center)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func groupHeader(_ section: HostSection, expanded: Bool) -> some View {
        Button {
            var next = preferences
            state.toggle(section.id, preferences: &next)
            if next != preferences, let data = next.encode() { storedPreferences = data }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                Text(section.title).lineLimit(1)
                Spacer(minLength: 4)
                Text(section.hosts.count.formatted()).monospacedDigit()
            }
            .font(.caption.weight(.semibold))
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(state.isFiltering)
        .help(expanded ? L("收起\(section.title)") : L("展开\(section.title)"))
        .accessibilityLabel(L("\(expanded ? L("收起") : L("展开"))\(section.title)，\(section.hosts.count) 台主机"))
        .accessibilityIdentifier("remote-workflow-host-group-\(section.id)")
    }

    private func hostRow(_ host: Host, status: RemoteHostConnectionStatus?, display: HostDisplayPreferences) -> some View {
        let selected = workspace.selected == host.name
        let filesTarget = IndependentFileHostTarget(workspace: workspace, alias: host.name, matching: host)
        return HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    selectHost(host)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.name).fontWeight(selected ? .semibold : .regular)
                            .lineLimit(1).truncationMode(.middle)
                        Text(host.address).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: host.name + "\n" + host.address))
                .disabled(!workspace.available)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("remote-workflow-host-\(host.name)")
                ForEach(display.displayRows(for: host)) { row in
                    Text(row.accessibleText).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).help(row.accessibleText)
                        .accessibilityIdentifier("remote-workflow-host-field-\(row.id)-\(host.name)")
                }
                Text(status?.title ?? L("状态未知"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("remote-workflow-host-status-\(host.name)")
                RemoteConnectionControls(workspace: workspace, host: host,
                                         confirming: connectionConfirmation != nil) { plan in
                    if plan.action.confirmationTitle == nil {
                        workspace.submitRemoteConnection(plan)
                    } else {
                        connectionConfirmation = plan
                    }
                }
            }
            VStack(spacing: 6) {
                if workspace.remoteAllowsTerminal {
                    Button(L("打开终端"), systemImage: "terminal") {
                        guard workspace.remoteAllowsTerminal, selectHost(host) else { return }
                        openTerminalPage()
                        workspace.openTerminal(for: host.name)
                    }
                    .disabled(!workspace.available)
                    .help(L("打开 \(host.name) 的终端"))
                    .accessibilityLabel(L("打开 \(host.name) 的终端"))
                    .accessibilityIdentifier("remote-workflow-host-terminal-\(host.name)")
                }
                Button(L("打开文件管理"), systemImage: "folder") {
                    workspace.fileBrowser.open(workspace, target: filesTarget)
                }
                .help(L("打开文件管理"))
                .accessibilityIdentifier("remote-host-open-files-\(host.name)")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
        .padding(4)
        .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .disabled(!workspace.isPresentedService)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-workflow-host-row-\(host.name)")
    }

    @discardableResult
    func selectHost(_ host: Host) -> Bool {
        guard workspace.available, workspace.isPresentedService, workspace.hosts.contains(where: {
            $0.name == host.name && !$0.changesConnection(from: host)
        }) else { return false }
        workspace.selected = host.name
        return true
    }
}
