import SwiftUI

struct WelcomeStatePresentation: Equatable, Sendable {
    let icon: String
    let title: String
    let showsCreate: Bool
    let showsImport: Bool

    static func resolve(state: HostSidebarState, discovering: Bool, selectedName: String?,
                        canWriteHosts: Bool, canImportHosts: Bool) -> WelcomeStatePresentation {
        switch state {
        case .waitingService:
            return WelcomeStatePresentation(
                icon: discovering ? "circle.dotted" : "bolt.horizontal.circle",
                title: discovering ? L("正在连接本地服务") : L("本地服务不可用"),
                showsCreate: false, showsImport: false)
        case .loading:
            return WelcomeStatePresentation(
                icon: "circle.dotted",
                title: L("正在读取主机列表…"),
                showsCreate: false, showsImport: false)
        case .failed:
            return WelcomeStatePresentation(
                icon: "exclamationmark.triangle",
                title: L("读取主机列表失败"),
                showsCreate: false, showsImport: false)
        case .empty:
            return WelcomeStatePresentation(
                icon: "server.rack",
                title: L("添加第一台主机"),
                showsCreate: canWriteHosts, showsImport: canImportHosts)
        case .hosts:
            return WelcomeStatePresentation(
                icon: "terminal",
                title: selectedName ?? L("连接到主机"),
                showsCreate: selectedName == nil && canWriteHosts,
                showsImport: false)
        }
    }
}

/// The system menu must work even when focus mode removes the whole tab bar.
/// Read the current pane and visibility again when invoking a retained action.
@MainActor
struct TerminalFilePanelAction {
    let workspace: Workspace
    let layout: LayoutPreferences

    private var hasDraft: Bool {
        workspace.remoteEditors.activeDraft?.openedFromRecovery == true
            || workspace.remoteEditors.activeDraft?.fileSide == .local
    }

    private var availability: TerminalSession.FileAvailability {
        workspace.terminal?.fileAvailability(
            serviceAvailable: workspace.available,
            declaresFiles: workspace.daemonHealth?.supports("sftp.terminal") == true,
            allowsFiles: workspace.supportsTerminalFiles) ?? .disconnected
    }

    // Browsing this Mac requires neither an SSH attachment nor an online daemon.
    var localBrowser: Bool {
        workspace.remoteServiceName == nil && workspace.isPresentedService && availability == .localShell
    }

    var browserEnabled: Bool {
        localBrowser || (workspace.terminal?.sshHost != nil && workspace.supportsTerminalFiles)
    }

    var help: String { hasDraft || localBrowser ? TerminalSession.FileAvailability.available.help : availability.help }
    var isOpen: Bool { layout.visible(.files) && (hasDraft || browserEnabled) }
    var canToggle: Bool {
        workspace.isPresentedService && workspace.tabs.displayed && workspace.terminal != nil
            && (isOpen || hasDraft || localBrowser || availability == .available)
    }

    func toggle() {
        guard canToggle else { return }
        let open = isOpen
        layout.set(.files, shown: !open)
        if open { workspace.terminal?.focus() }
    }
}

struct TerminalPage: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    let search: () -> Void
    let newTab: () -> Void
    var tabsInToolbar = false
    @GestureState private var drawerDrag = 0.0

    private var density: LayoutDensity { layout.mode.density }
    private var filesShown: Bool { layout.visible(.files) }

    var body: some View {
        GeometryReader { geometry in
            let paneHeight = workspace.tabs.currentTab?.displayLayout.minimumSize().height ?? 0
            content(height: geometry.size.height,
                    fileLimit: max(150, geometry.size.height - max(190, paneHeight + 45)))
        }
        .focusedSceneValue(\.terminalFilePanel, TerminalFilePanelAction(workspace: workspace, layout: layout))
    }

    private func content(height: CGFloat, fileLimit: CGFloat) -> some View {
        VStack(spacing: 0) {
            if let tab = workspace.tabs.currentTab {
                let session = tab.active
                if !tabsInToolbar && layout.mode != .focus {
                    TerminalTabBar(workspace: workspace, layout: layout, action: $action,
                                   open: open, search: search, newTab: newTab)
                }
                if !tab.hasMultipleSlots, session.isClosed || session.error != nil {
                    sessionNotice(session)
                }
                QuickTerminalPrefillView(session: session, pageDisplayed: workspace.tabs.displayed)
                TerminalSplitView(tab: tab, workspace: workspace, layout: layout, onHostAction: { action = $0 })
                    .id(tab.id)
                    .frame(minHeight: 138, maxHeight: .infinity)
                let draft = workspace.remoteEditors.visibleDraft(in: layout)
                let panel = TerminalFilePanelAction(workspace: workspace, layout: layout)
                if filesShown && (panel.browserEnabled || draft?.fileSide == .local
                                  || draft?.openedFromRecovery == true) {
                    divider(mainHeight: height, limit: fileLimit)
                    TerminalFilesView(session: session, workspace: workspace, layout: layout,
                                      enabled: panel.browserEnabled, onHostAction: { action = $0 }) {
                        layout.set(.files, shown: false)
                        session.focus()
                    }
                    .id(session.id)
                    .frame(height: drawerHeight(height: height, limit: fileLimit))
                } else if layout.visible(.queue), let active = standaloneQueueTarget(current: session) {
                    Divider()
                    standaloneQueueBar(session: active.session, task: active.task)
                }
            } else if let draft = workspace.remoteEditors.visibleDraft(in: layout) {
                // Keep the original text and bound route accessible without opening another SSH session.
                RemoteEditorView(model: draft, previewAllowed: false, onPreview: nil, onDownload: nil,
                                 recoveryStore: workspace.remoteEditors)
                    .id(draft.id)
                    .padding(6)
                    .accessibilityIdentifier("remote-editor-standalone")
            } else {
                welcome
            }
        }
    }

    /// The stored height is a share of the main area; the live drag is applied
    /// only for the duration of the gesture and never written back per frame.
    private func drawerHeight(height: CGFloat, limit: CGFloat) -> CGFloat {
        let target = height * layout.profile.height - drawerDrag
        return min(limit, max(min(210, limit), target))
    }

    private func divider(mainHeight: CGFloat, limit: CGFloat) -> some View {
        let current = min(limit, max(min(210, limit), mainHeight * layout.profile.height))
        return Rectangle().fill(.quaternary)
            .frame(height: 5)
            .contentShape(Rectangle())
            .overlay { Capsule().fill(.secondary).frame(width: 24, height: 2) }
            .gesture(DragGesture(coordinateSpace: .global)
                .updating($drawerDrag) { value, drag, _ in drag = value.translation.height }
                .onEnded { value in
                    // Only the drop is committed; per-frame drags stay local so
                    // a live resize never reaches the store.
                    layout.setHeight((current - value.translation.height) / max(1, mainHeight))
                })
            .help(L("拖动调整文件面板高度"))
    }

    private var localWelcomeActions: some View {
        VStack(spacing: 8) {
            HStack {
                Button(L("打开本机终端"), systemImage: "terminal") { workspace.openLocalTerminal() }
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace.localTerminalUnavailable != nil)
                    .accessibilityIdentifier("welcome-local-terminal")
                LocalTerminalEnvironmentMenu(workspace: workspace, source: "welcome").fixedSize()
            }
            Text(workspace.localTerminalUnavailable ?? L("命令在本机运行，识别出的命令可能需要审批。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func sessionNotice(_ session: TerminalSession) -> some View {
        HStack(spacing: 10) {
            Image(systemName: session.error == nil ? "terminal" : "exclamationmark.triangle.fill")
                .foregroundStyle(session.error == nil ? Color.secondary : .orange)
            VStack(alignment: .leading, spacing: 4) {
                if let failure = session.connectionFailure {
                    SSHFailureSummary(failure: failure, identifier: "terminal-error")
                    HStack(spacing: 6) {
                        SSHFailureDetailsButton(failure: failure, identifier: "terminal-error")
                        TerminalSSHFailureActions(session: session, workspace: workspace, failure: failure,
                                                  identifier: "terminal-error", onHostAction: { action = $0 })
                    }
                    .controlSize(.small)
                } else {
                    Text(workspace.restoredPaneNotice(session) ?? session.error ?? session.closedMessage)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("terminal-error")
                    if !session.isClosed {
                        Text(L("请核对输入行。如需清除残留输入，可按 Control-C。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            if session.isClosed {
                if session.isLocalShell, session.host != "local", session.error != nil {
                    LocalEnvironmentEditorButton(workspace: workspace)
                    Button(L("打开默认终端")) { workspace.openLocalTerminal() }
                        .disabled(workspace.localTerminalUnavailable != nil)
                }
                if workspace.canReopen(session) {
                    Button(session.reopenLabel) { workspace.openTerminal(for: session.host, reopening: session) }
                        .disabled(!workspace.available)
                        .accessibilityIdentifier(session.recoveryIntent == nil ? "reopen-terminal" : "work-recovery-reconnect")
                } else if !session.isLocalShell {
                    Button(L("选择主机"), action: search)
                }
            }
        }
        .padding(10)
        .background(session.error == nil ? Color.secondary.opacity(0.06) : Color.orange.opacity(0.12))
    }

    /// Exhaustively renders every sidebar state so loading and read failures
    /// never flash first-use "add host" or import controls.
    private var welcome: some View {
        let state = workspace.hostSidebarState
        let selected = workspace.hosts.first { $0.name == workspace.selected }
        let presentation = WelcomeStatePresentation.resolve(
            state: state, discovering: workspace.discovering, selectedName: selected?.name,
            canWriteHosts: workspace.canWriteHosts, canImportHosts: workspace.canImportHosts)
        let accent: Color
        switch state {
        case .waitingService, .loading: accent = .secondary
        case .failed: accent = .orange
        case .empty, .hosts: accent = NativeAppColors.accent
        }
        let localWelcome = workspace.remoteServiceName == nil && workspace.available && state == .empty
        return VStack(spacing: 16) {
            Image(systemName: localWelcome ? "terminal" : presentation.icon)
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 76, height: 76)
                .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 20))
            VStack(spacing: 6) {
                Text(localWelcome ? L("打开终端") : presentation.title).font(.title2.weight(.semibold)).lineLimit(2)
                switch state {
                case .waitingService(let status):
                    Text(status).textSelection(.enabled).accessibilityIdentifier("welcome-status")
                    Text(workspace.discovering ? L("正在连接本地服务，尚未读取主机列表。")
                         : L("请确认本地 daemon 已启动，或先打开诊断。"))
                        .font(.callout).foregroundStyle(.secondary)
                case .loading:
                    Text(L("正在读取主机列表…"))
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("welcome-loading")
                case .failed(let error):
                    Text(error).textSelection(.enabled)
                        .font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("welcome-error")
                case .empty:
                    Text(localWelcome ? L("直接使用本机，或添加 SSH 主机。") : presentation.showsCreate || presentation.showsImport || workspace.canImportNetcatty
                         ? L("配置主机后即可打开 SSH 终端。")
                         : L("当前 daemon 缺少主机写入与导入能力；更新 daemon 后可从主机栏新增或导入主机。"))
                        .accessibilityIdentifier("welcome-empty-detail")
                case .hosts:
                    if let selected {
                        Text(selected.address).monospaced().textSelection(.enabled).foregroundStyle(.secondary)
                    } else {
                        Text(L("搜索并选择主机，按回车连接。")).foregroundStyle(.secondary)
                    }
                }
            }
            if localWelcome { localWelcomeActions }
            HStack(spacing: 10) {
                switch state {
                case .waitingService:
                    if workspace.discovering {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(L("重试")) { workspace.retry() }
                            .accessibilityIdentifier("welcome-retry")
                    }
                case .loading:
                    ProgressView().controlSize(.small)
                case .failed:
                    Button(L("重试")) { workspace.refresh() }
                        .accessibilityIdentifier("welcome-retry")
                case .empty:
                    HostOnboardingCard(workspace: workspace, presentation: presentation, action: $action)
                case .hosts:
                    if let selected {
                        Button(L("打开终端"), systemImage: "terminal") { open(selected.name, false) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("welcome-connect")
                    }
                    if selected == nil {
                        welcomeSearchButton.buttonStyle(.borderedProminent)
                    } else {
                        welcomeSearchButton.buttonStyle(.bordered)
                    }
                    if presentation.showsCreate {
                        Button(L("新增主机"), systemImage: "plus") { action = .create }
                            .accessibilityIdentifier("welcome-create")
                    }
                }
            }.controlSize(density.controlSize)
            if !localWelcome && workspace.remoteServiceName == nil && workspace.available { localWelcomeActions }
            if case .hosts = state {
                hint("⌘F", L("搜索主机"))
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var welcomeSearchButton: some View {
        Button(L("搜索主机"), systemImage: "magnifyingglass", action: search)
            .accessibilityIdentifier("welcome-search-hosts")
    }

    private func standaloneQueueTarget(current: TerminalSession) -> (session: TerminalSession, task: TransferTask)? {
        if let task = current.files.queueOwner.task, task.isRunning || task.state != .finished {
            return (current, task)
        }
        for candidate in workspace.tabs.sessions {
            if let task = candidate.files.queueOwner.task, task.isRunning {
                return (candidate, task)
            }
        }
        return nil
    }

    private func standaloneQueueBar(session: TerminalSession, task: TransferTask) -> some View {
        let peer = session.files.localPeer
        let files = session.files.queueOwner
        let progressFile = task.progressFile
        return HStack(spacing: 8) {
            Image(systemName: task.direction == .local ? "square.and.arrow.up" : "square.and.arrow.down")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                guard session.files.queueOwner.task?.id == task.id else { return }
                workspace.selectTerminal(session)
                if peer != nil {
                    session.files.showsLocalPeer = true
                    layout.set(.files, shown: true)
                }
                session.focus()
            } label: {
                Text(task.summary).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help(L("\(task.summary)\n目标 \(task.destinationPath)"))
            .accessibilityIdentifier("standalone-queue-target")
            TerminalTransferDetailsButton(task: task, identifier: "standalone-queue-details")
            if task.isRunning {
                if let bytes = progressFile?.bytes, let total = progressFile?.total, total > 0 {
                    ProgressView(value: Double(min(bytes, total)), total: Double(total))
                        .frame(width: 84)
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            Text(task.stateLabel)
                .font(.caption2)
                .foregroundStyle(task.state == .failed || task.state == .restartRequired ? .orange : .secondary)
            Spacer(minLength: 4)
            if peer == nil, !files.transferring, task.continuableCount > 0 {
                Button(L("继续")) { files.continueResumable() }
                    .buttonStyle(.borderless).font(.caption)
                    .accessibilityIdentifier("standalone-queue-continue")
            }
            if files.transferring {
                Button(files.stopping ? L("正在取消…") : L("取消")) {
                    guard session.files.queueOwner.task?.id == task.id else { return }
                    if let peer { peer.cancel() } else { files.cancelTransfer() }
                }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(files.stopping)
                    .accessibilityIdentifier("standalone-queue-cancel")
            }
            RegionFoldButton(region: .queue, shown: true) { layout.set(.queue, shown: false) }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(NativeAppColors.chrome)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("standalone-queue-bar")
    }

    private func hint(_ key: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Text(key).padding(.horizontal, 5).padding(.vertical, 3)
                .foregroundStyle(NativeAppColors.color(\.text, fallback: .primary))
                .background(NativeAppColors.raised, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(NativeAppColors.line))
            Text(text)
        }.font(.callout).foregroundStyle(.secondary)
    }
}

private struct TerminalTabBarInToolbarKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var terminalTabBarInToolbar: Bool {
        get { self[TerminalTabBarInToolbarKey.self] }
        set { self[TerminalTabBarInToolbarKey.self] = newValue }
    }
}

/// The window supplies the title bar placement. The standalone row is used
/// when the window does not host the terminal tabs in its title bar.
struct TerminalTabBar: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    let search: () -> Void
    let newTab: () -> Void
    @Environment(\.terminalTabBarInToolbar) private var inToolbar
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var windowState
    @State private var renaming: TerminalTab?
    @State private var tabDrag = TerminalTabDrag()
    @State private var dropTarget: UUID?

    private var density: LayoutDensity { inToolbar ? .compact : layout.mode.density }
    private var rowHeight: CGFloat { inToolbar ? ChromeMetrics.titleBarHeight : density.tabHeight + 4 }

    var body: some View {
        HStack(alignment: inToolbar ? .center : .bottom, spacing: 6) {
            if inToolbar {
                newTerminalMenu
                tabScroll
                    .frame(minWidth: TerminalTabStripSizing.minimumWidth)
                tools
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                tabScroll
                    .frame(minWidth: TerminalTabStripSizing.minimumWidth)
                newTerminalMenu
                    .padding(.bottom, 3)
                Spacer(minLength: 6)
                Divider().frame(height: 16).padding(.bottom, 6)
                tools
                    .padding(.bottom, 5)
            }
        }
        .padding(.horizontal, inToolbar ? 0 : 8)
        .frame(height: rowHeight, alignment: inToolbar ? .center : .bottom)
        .background(inToolbar ? .clear : NativeAppColors.color(\.sidebar, fallback: Color(red: 0.12, green: 0.135, blue: 0.155)))
        .environment(\.colorScheme, inToolbar ? colorScheme : .dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-tab-bar")
        .sheet(item: $renaming, onDismiss: { workspace.terminal?.focus() }) { tab in
            TabTitleEditor(tab: tab)
        }
        .onDisappear(perform: cancelTabDrag)
        .onChange(of: workspace.isPresentedService) { _, _ in cancelTabDrag() }
    }

    private var newTerminalMenu: some View {
        let sections = HostDirectory(hosts: workspace.hosts, groups: workspace.hostGroups, query: "").sections
        let current = workspace.terminal.flatMap { session in
            !session.isLocalShell && workspace.canReopen(session) ? session : nil
        }
        return Menu {
            if workspace.remoteServiceName == nil {
                let scope = LocalTerminalMenuScope(workspace)
                Button(L("打开本机终端"), systemImage: "desktopcomputer") {
                    scope.afterTracking(in: workspace) { workspace.openLocalTerminal() }
                }
                    .disabled(workspace.localTerminalUnavailable != nil)
                    .accessibilityIdentifier("new-local-terminal")
                if let id = workspace.terminal?.localEnvironmentID, id != "local" {
                    Button(L("用当前环境新建标签 · \(id)")) {
                        scope.afterTracking(in: workspace) { workspace.openLocalTerminal(environmentID: id) }
                    }
                    .disabled(workspace.localTerminalUnavailable(environmentID: id) != nil)
                    .accessibilityIdentifier("new-current-local-environment")
                }
                LocalTerminalEnvironmentMenu(workspace: workspace, source: "new")
                if let reason = workspace.localTerminalUnavailable { Text(reason) }
                Divider()
            }
            if let current {
                Button(L("为 \(current.host) 新建终端  ⌘T"), systemImage: "plus.square") {
                    newTab()
                }
                .disabled(!workspace.available)
                .accessibilityIdentifier("new-terminal-current-host")
                Divider()
            }
            if sections.isEmpty {
                Text(L("还没有保存的主机"))
            } else if sections.count == 1 {
                Section(L("连接到主机")) {
                    ForEach(sections[0].hosts) { host in
                        Button {
                            open(host.name, true)
                        } label: {
                            Label("\(host.name)  ·  \(host.address)", systemImage: "terminal")
                        }
                        .disabled(!workspace.available)
                        .accessibilityIdentifier("new-terminal-host-\(host.name)")
                    }
                }
            } else {
                ForEach(sections) { section in
                    Section(section.title) {
                        ForEach(section.hosts) { host in
                            Button {
                                open(host.name, true)
                            } label: {
                                Label("\(host.name)  ·  \(host.address)", systemImage: "terminal")
                            }
                            .disabled(!workspace.available)
                            .accessibilityIdentifier("new-terminal-host-\(host.name)")
                        }
                    }
                }
            }
            Divider()
            Button(L("搜索主机…  ⌘F"), systemImage: "magnifyingglass", action: search)
                .accessibilityIdentifier("new-terminal-search-hosts")
            if workspace.canWriteHosts {
                Button(L("新增主机…"), systemImage: "server.rack") {
                    action = .create
                }
                .accessibilityIdentifier("new-terminal-add-host")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus").font(.system(size: 11, weight: .bold))
                if density != .compact {
                    Text(L("新建终端")).font(.system(size: 12, weight: .medium))
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(inToolbar ? Color.primary : Color.white)
            .padding(.horizontal, density == .compact ? 7 : 9)
            .frame(height: density.tabHeight - 6)
            .background(Color.accentColor.opacity(0.28), in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1)
            }
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(L("新建终端标签页（可为当前主机新建或选择其他主机）  ⌘T"))
        .accessibilityLabel(L("新建终端"))
        .accessibilityIdentifier("new-terminal-tab")
    }

    private var tabScroll: some View {
        let tabs = workspace.tabs.tabs
        let sameNames = Dictionary(grouping: tabs, by: \.stripTitle)
        return GeometryReader { geometry in
            let width = TerminalTabStripSizing.width(available: geometry.size.width, count: tabs.count)
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: TerminalTabStripSizing.spacing) {
                        ForEach(tabs) { item in
                            tab(item, duplicateTitle: (sameNames[item.stripTitle]?.count ?? 0) > 1,
                                compact: width < TerminalTabStripSizing.detailWidth)
                                .frame(width: width)
                                .id(item.id)
                        }
                    }
                    .frame(height: geometry.size.height, alignment: inToolbar ? .center : .bottom)
                }
                .scrollIndicators(.hidden)
                .onChange(of: workspace.tabs.currentTab?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
                .onChange(of: width) {
                    if let id = workspace.tabs.currentTab?.id { reader.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private var tools: some View {
        HStack(spacing: 4) {
            splitMenu
            if let tab = workspace.tabs.currentTab, !tab.hiddenSessions.isEmpty {
                hiddenSessionsMenu(tab)
            }
            if workspace.remoteServiceName == nil || workspace.remoteOperationsSupported {
                SnippetMenu(workspace: workspace, pageDisplayed: workspace.tabs.displayed)
            }
            filesButton
            if !inToolbar {
                commandBlocksButton
                commandHistoryButton
            }
            terminalList
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .font(.system(size: 12))
    }

    private var commandBlocksButton: some View {
        Button(L("命令块"), systemImage: "square.stack") {
            workspace.terminal?.openCommandPanel(.blocks)
        }
        .disabled(workspace.terminal == nil)
        .help(L("命令块"))
        .accessibilityIdentifier("open-terminal-command-blocks")
    }

    private var commandHistoryButton: some View {
        Button(L("搜索命令历史"), systemImage: "clock.arrow.circlepath") {
            workspace.terminal?.openCommandPanel(.history)
        }
        .disabled(workspace.terminal == nil)
        .help(L("搜索命令历史 · Control-R"))
        .accessibilityIdentifier("open-terminal-command-history")
    }

    private var terminalList: some View {
        let title = inToolbar ? L("更多终端操作") : L("全部终端标签页")
        return Menu {
            if inToolbar {
                commandBlocksButton.labelStyle(.titleAndIcon)
                commandHistoryButton.labelStyle(.titleAndIcon)
                Divider()
            }
            Button(L("命名当前标签页…")) { renaming = workspace.tabs.currentTab }
                .accessibilityIdentifier("rename-current-tab")
            if let current = workspace.tabs.currentTab {
                tabMoveActions(for: current, showUnavailable: true)
            }
            Divider()
            // Keep broadcast on the existing sheet and selection path.
            if workspace.remoteServiceName == nil || workspace.remoteOperationsSupported {
                Button(L("广播到已连接终端…"), systemImage: "antenna.radiowaves.left.and.right") {
                    workspace.openBroadcast()
                }
                .disabled(workspace.broadcastCandidates().count < 2)
                .help(workspace.broadcastCandidates().count < 2
                      ? L("至少需要两个已连接的终端")
                      : L("向多个已连接的终端各发送一条命令"))
                .accessibilityIdentifier("open-broadcast")
                Divider()
            }
            ForEach(workspace.tabs.tabs) { tab in
                Button {
                    workspace.selectTab(tab)
                } label: {
                    Label("\(tab.title)  ·  \(tab.address)",
                          systemImage: workspace.tabs.currentTab === tab ? "checkmark" : "terminal")
                }
            }
        } label: {
            Image(systemName: inToolbar ? "ellipsis" : "chevron.down")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("terminal-list")
    }

    private var filesButton: some View {
        let panel = TerminalFilePanelAction(workspace: workspace, layout: layout)
        let open = panel.isOpen
        let help = panel.help
        // The enclosing hit area can show the reason even when the button is disabled.
        return HStack(spacing: 0) {
            Button(open ? L("关闭终端文件面板") : L("打开文件面板"), systemImage: open ? "folder.fill" : "folder") {
                panel.toggle()
            }
            .disabled(!panel.canToggle)
            .accessibilityHint(help)
            .accessibilityIdentifier("toggle-terminal-files")
        }
        .contentShape(Rectangle())
        .help(help)
    }

    private var splitMenu: some View {
        let selected = workspace.selected.flatMap { name in workspace.hosts.first { $0.name == name } }
        return Menu {
            if let tab = workspace.tabs.currentTab {
                ForEach(TerminalLayoutPreset.allCases) { preset in
                    Button(preset.title, systemImage: preset == tab.preset ? "checkmark" : preset.icon) {
                        workspace.tabs.selectLayout(preset, in: tab)
                    }
                    .disabled(!tab.fits(preset, in: workspace.tabs.viewport))
                    .accessibilityIdentifier("terminal-layout-\(preset.rawValue)")
                }
                Button(L("自由分屏"), systemImage: tab.preset == nil ? "checkmark" : "rectangle.split.2x1") {
                    workspace.tabs.selectLayout(nil, in: tab)
                }
                .accessibilityIdentifier("terminal-layout-free")
                if TerminalLayoutPreset.allCases.contains(where: { !tab.fits($0, in: workspace.tabs.viewport) }) {
                    Text(L("空间不足时可放大窗口或收起侧栏、文件面板"))
                }
            }
            if workspace.tabs.currentTab?.preset == nil {
                Divider()
                let scope = LocalTerminalMenuScope(workspace)
                ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                    Button(L("\(direction.title)：当前格 \(workspace.terminal?.title ?? "")"), systemImage: direction.icon) {
                        if workspace.remoteServiceName == nil {
                            scope.afterTracking(in: workspace) { workspace.splitTerminal(direction) }
                        } else {
                            workspace.splitTerminal(direction)
                        }
                    }
                    .disabled(!workspace.canSplit(direction))
                }
                if workspace.remoteServiceName == nil {
                    Divider()
                    ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                        LocalTerminalEnvironmentMenu(workspace: workspace, source: "split-\(direction.rawValue)",
                                                     split: direction)
                    }
                }
                if let selected, workspace.terminal?.matches(selected) != true {
                    Divider()
                    ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                        Button(L("\(direction.title)：\(selected.name)"), systemImage: direction.icon) {
                            workspace.splitTerminal(direction, host: selected.name)
                        }
                        .disabled(!workspace.canSplit(direction, host: selected.name))
                    }
                }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .accessibilityLabel(L("终端分屏"))
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(L("终端布局与分屏"))
        .accessibilityIdentifier("terminal-split-menu")
    }

    private func hiddenSessionsMenu(_ tab: TerminalTab) -> some View {
        Menu {
            ForEach(tab.hiddenSessions) { session in
                Button("\(session.title) · \(session.address)") { workspace.selectTerminal(session) }
                    .accessibilityIdentifier("terminal-hidden-\(session.host)-\(session.number)")
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "rectangle.stack")
                Text(tab.hiddenSessions.count.formatted()).monospacedDigit()
            }
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel(L("隐藏的终端"))
        .accessibilityIdentifier("terminal-hidden-sessions")
        .help(L("隐藏的终端"))
    }

    private func tab(_ tab: TerminalTab, duplicateTitle: Bool, compact: Bool) -> some View {
        let selected = workspace.tabs.currentTab === tab
        let state = TerminalTabPresentation(tab: tab)
        let title = tab.stripTitle
        let closeTitle = L("关闭 \(title)") + (duplicateTitle ? " (#\(tab.active.number))" : "")
        let shape = UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: inToolbar ? 8 : 0,
                                          bottomTrailingRadius: inToolbar ? 8 : 0, topTrailingRadius: 8)
        return HStack(spacing: 4) {
            Button {
                workspace.selectTab(tab)
            } label: {
                HStack(spacing: 4) {
                    if let icon = state.connectionIcon {
                        Image(systemName: icon)
                            .font(.system(size: 12))
                            .foregroundStyle(state.connection == .failed ? Color.orange : .secondary)
                            .accessibilityHidden(true)
                    }
                    if state.unread {
                        Circle().fill(.blue).frame(width: 5, height: 5)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .font(.system(size: density.fontSize, weight: selected ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if duplicateTitle {
                        Text("#\(tab.active.number)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    if tab.hasMultipleSlots {
                        HStack(spacing: 2) {
                            Image(systemName: "rectangle.split.2x1")
                            if !compact { Text(tab.displayedPaneCount.formatted()).monospacedDigit() }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityHidden(true)
                    }
                }
                .frame(height: density.tabHeight - 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(inToolbar ? (selected ? Color.primary : .secondary)
                             : NativeAppColors.color(\.sidebarText,
                                                     fallback: selected ? Color.white : Color.white.opacity(0.78)))
            .accessibilityLabel(title)
            .accessibilityValue(state.summary)
            .accessibilityIdentifier("tab-\(tab.originHost)-\(tab.originNumber)")
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityActions { tabMoveActions(for: tab, showUnavailable: false) }
            .overlay {
                TabPointerArea(tabID: tab.id, strip: tabDrag, instance: workspace.instanceToken,
                               hover: $dropTarget, select: { workspace.selectTab(tab) },
                               move: { nonce, target in
                    tabDrag.drop(nonce, onto: target, tabs: workspace.tabs,
                                 instance: workspace.instanceToken, presented: workspace.isPresentedService)
                })
                .accessibilityHidden(true)
            }
            TerminalChromeCloseButton(title: closeTitle,
                                      identifier: selected ? "close-terminal" : "close-tab-\(tab.id)") {
                workspace.requestCloseTab(tab)
            }
        }
        .padding(.leading, 8).padding(.trailing, 4)
        .background(tabBackground(selected: selected), in: shape)
        .overlay(alignment: .top) {
            if dropTarget == tab.id || selected {
                Capsule().fill(windowState == .key || dropTarget == tab.id ? NativeAppColors.sidebarAccent : .secondary)
                    .frame(height: dropTarget == tab.id ? 3 : 2).padding(.horizontal, 8)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .help("\(title) · \(state.summary)")
        .contextMenu {
            if tab.active.isLocalShell {
                let scope = LocalTerminalMenuScope(workspace)
                Button(L("打开本机终端")) {
                    scope.afterTracking(in: workspace) { workspace.openLocalTerminal() }
                }
                .disabled(workspace.localTerminalUnavailable != nil)
            } else if workspace.hosts.contains(where: tab.active.matches) {
                Button(L("为 \(tab.active.host) 新建标签页")) { workspace.openTerminal(for: tab.active.host, newTab: true) }
            }
            if workspace.remoteServiceName == nil {
                LocalTerminalEnvironmentMenu(workspace: workspace, source: "tab")
            }
            Button(L("命名标签页…")) { renaming = tab }
            tabMoveActions(for: tab, showUnavailable: true)
            Divider()
            Button(L("关闭此标签页")) { workspace.requestCloseTab(tab) }
        }
    }

    private func tabBackground(selected: Bool) -> Color {
        if selected && windowState != .key { return .primary.opacity(0.10) }
        if inToolbar {
            return selected ? NativeAppColors.selected(fallback: .accentColor.opacity(0.15)) : .primary.opacity(0.055)
        }
        return selected ? NativeAppColors.color(\.selection, fallback: Color(red: 0.055, green: 0.067, blue: 0.086))
                        : Color.white.opacity(0.055)
    }

    private func cancelTabDrag() {
        tabDrag.cancel()
        dropTarget = nil
    }

    private func tabMoveActions(for tab: TerminalTab, showUnavailable: Bool) -> some View {
        ForEach(TerminalTabMoveDirection.allCases, id: \.self) { direction in
            let left = direction == .left
            let enabled = workspace.isPresentedService && workspace.tabs.displayed
                && workspace.tabs.moveTarget(for: tab.id, by: direction) != nil
            if enabled || showUnavailable {
                Button(left ? L("向左移动标签页") : L("向右移动标签页"),
                       systemImage: left ? "arrow.left" : "arrow.right") {
                    guard workspace.isPresentedService,
                          let target = workspace.tabs.moveTarget(for: tab.id, by: direction) else { return }
                    workspace.tabs.move(tab.id, onto: target)
                }
                .disabled(!enabled)
                .accessibilityIdentifier("tab-move-\(left ? "left" : "right")-\(tab.originHost)-\(tab.originNumber)")
            }
        }
    }
}

private struct TabTitleEditor: View {
    let tab: TerminalTab
    @State private var draft: String
    @Environment(\.dismiss) private var dismiss

    init(tab: TerminalTab) {
        self.tab = tab
        _draft = State(initialValue: tab.nickname)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("命名标签页")).font(.headline)
            Text("\(tab.active.sessionDetail)  ·  \(tab.address)")
                .font(.callout).foregroundStyle(.secondary)
            TextField(L("查看日志"), text: $draft)
                .accessibilityIdentifier("tab-nickname")
            Text(L("仅在此标签页显示，留空可恢复默认名称。"))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(L("取消"), role: .cancel) { dismiss() }
                Button(L("完成")) {
                    tab.nickname = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("tab-rename-save")
            }
        }
        .padding(20).frame(width: 370)
    }
}
