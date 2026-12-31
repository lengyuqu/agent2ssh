import AppKit
import SwiftUI

@main
struct Agent2SSHNativeApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var app

    var body: some Scene {
        Window("Agent2SSH Native", id: "main") {
            MainWindow(workspace: app.workspace, lifecycle: app)
                .frame(minWidth: 950, minHeight: 500)
                .background(WindowCloseHook(lifecycle: app))
                .nativeAppTheme()
                // The first row is the title bar. Let it share the system
                // window buttons' vertical space instead of reserving it twice.
                .ignoresSafeArea(.container, edges: .top)
        }
        .defaultSize(width: 1_190, height: 680)
        .windowStyle(.hiddenTitleBar)
        .commands { ConsoleCommands(lifecycle: app) }
        Settings {
            SettingsView(workspace: app.workspace, preferences: app.preferences)
                .nativeAppTheme()
        }
        .defaultSize(width: 780, height: 640)
        .windowResizability(.contentMinSize)
        Window(L("服务监控"), id: ServiceMonitorView.windowID) {
            ServiceMonitorView(workspace: app.workspace)
                .nativeAppTheme()
        }
        .defaultSize(width: 970, height: 685)
        Window(L("首次使用向导"), id: FirstRunWizard.windowID) {
            FirstRunWizard(workspace: app.workspace)
                .nativeAppTheme()
        }
        .defaultSize(width: 540, height: 380)
    }
}

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    let workspace = Workspace()
    let preferences = LifecyclePreferences()
    private let exit = ExitProtection()
    var isExitInProgress: Bool { exit.busy }
    private let systemConnectionMonitor = SystemConnectionMonitor()
    private var instance: ProfileInstance?
    private var statusItem: LifecycleStatusItem?
    private(set) weak var mainWindow: NSWindow?
    private var started = false
    var openSettings: (() -> Void)?
    var presentCommandPalette: ((NSWindow) -> Void)?
    var showApprovals: (() -> Void)?

    func applicationWillFinishLaunching(_ notification: Notification) {
        ModuleNavigationInput.startObservingSurfaces()
        instance = ProfileInstance(directory: preferences.directory) { [weak self] in
            self?.showMainWindow()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if instance?.isDuplicate == true {
            NSApp.terminate(nil)
            return
        }
        AppearancePreferences.shared.applyToApplication()
        // Bind the notification centre's delegate before anything can post. The
        // notifier stays off — this only makes the delegate reachable, so a tap
        // on a banner is delivered to this app instead of being dropped.
        workspace.notifier.attach()
        started = true
        statusItem = LifecycleStatusItem(lifecycle: self)
        workspace.recovery.begin(directory: workspace.diagnostics.directory)
        workspace.remoteEditors.configureRecovery(directory: preferences.directory)
        workspace.configureWorkRecovery(profile: preferences.directory)
        workspace.recovery.beginApplicationDiagnostics(directory: workspace.diagnostics.directory,
                                                       bundleID: Bundle.main.bundleIdentifier)
        workspace.start()
        systemConnectionMonitor.start { [weak self] trigger in
            self?.workspace.recoverSystemConnection(trigger)
        }
        NativeUpdater.shared.start { [weak self] completion in
            guard let self else { completion(false); return }
            self.requestUpdateInstallation(completion)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if started { workspace.refresh() }
    }

    func registerMainWindow(_ window: NSWindow) {
        mainWindow = window
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return false
    }

    func showMainWindow() {
        guard let window = mainWindow, !exit.busy else { return }
        NSApp.unhide(nil)
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKey()
    }

    func openGlobalCommandPalette() {
        ModuleNavigationInput.afterMenuTracking { [weak self] in
            guard let self else { return }
            let source = workspace.remoteWorkflow.active ?? workspace
            guard !exit.busy else {
                source.noteNavigationBlock(ModuleNavigationBlocker.modal.message)
                return
            }
            guard let window = mainWindow, let presentCommandPalette else {
                source.noteNavigationBlock(ModuleNavigationBlocker.windowUnavailable.message)
                return
            }
            presentCommandPalette(window)
        }
    }

    func closeMainWindow(_ window: NSWindow) {
        guard window === mainWindow, !exit.busy else { return }
        if preferences.keepRunning {
            window.orderOut(nil)
        } else {
            NSApp.terminate(nil)
        }
    }

    // Only the main window's close action requests a quit. Child windows
    // can outlive a hidden main window and close independently.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func requestUpdateInstallation(_ completion: @escaping @MainActor (Bool) -> Void) {
        exit.requestUpdate(completion) { NSApp.terminate(nil) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        exit.confirm {
            let workspaces = [workspace.remoteWorkflow.active, workspace].compactMap { $0 }
            return TerminalClosePrompt.confirmQuit(workspaces)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        exit.finish {
            statusItem?.remove()
            if started {
                systemConnectionMonitor.stop()
                workspace.recovery.finish()
                workspace.remoteWorkflow.stop()
                workspace.stop()
            }
            started = false
        }
    }
}

struct MainWindow: View {
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    let workspace: Workspace
    weak var lifecycle: AppLifecycle?
    /// Injected by the render harness so a test never writes the real
    /// preference domain. The app itself uses the shared instance.
    var injectedLayout: LayoutPreferences?
    @State private var layout = LayoutPreferences.shared
    @State private var page = ConsolePage.terminal
    @State private var hostAction: HostAction?
    @State private var operationDetails: OperationDetailsDestination?
    @State private var paletteOpen = false
    @State private var focusToolsOpen = false
    /// PM25 command palette. A separate boolean from the layout palette: the
    /// two overlays have different shortcuts and different lifetimes.
    @State private var commandPaletteOpen = false
    @State private var commandPaletteMCPDirectory = false
    @State private var paletteNavigationScope: ModuleNavigationScope?
    @State private var navigationHosts = false
    @State private var hostSearchFocused = false
    @State private var navigationApprovals = false
    @State private var inspectorSection = WorkbenchInspectorSection.approvals
    @Environment(\.scenePhase) private var scenePhase
    @State private var servicePickerOpen = false
    @State private var binaryFileWindow = BinaryFileWindowCoordinator()
    @State private var orderedSFTPBatch = OrderedSFTPBatchWindowCoordinator()
    @State private var paletteFocusReturn: CommandPaletteFocusReturn?
    @State private var overlays = ChromeOverlayState()
    @State private var windowWidth: CGFloat = 1190
    @State private var peek = PeekController()
    @State private var auditPrefill: AuditPrefill?
    @State private var auditRelatedQuery = AuditRelatedQuery()
    @State private var approvalNotifications = ApprovalNotificationReview()
    @State private var registeredNotificationRoute: SystemNotifier.Route?
    /// The live sidebar width during a drag. `nil` means "use the stored
    /// width"; the value is only written to the store on drop.
    @GestureState private var sidebarDrag: Double?

    private var promptPollingRevision: UUID? {
        guard workspace.credentials.supported, page == .credentials || workspace.authenticating else { return nil }
        return workspace.credentials.revision
    }

    private var density: LayoutDensity { layout.mode.density }

    private var railPage: Binding<ConsolePage> {
        Binding(get: { page }, set: { destination in
            guard workspace.isPresentedService, !commandPaletteOpen,
                  mainNavigationBlocker(window: lifecycle?.mainWindow, source: workspace) == nil else { return }
            page = destination
            if destination == .terminal { workspace.terminal?.focus() }
        })
    }

    private var credentialsWaiting: Int {
        workspace.credentials.pending.filter { workspace.credentials.answerStates[$0.nonce] == nil }.count
    }

    private var showsRail: Bool { layout.mode != .focus || focusToolsOpen }

    private var railMode: LayoutMode {
        layout.mode == .focus && focusToolsOpen ? .compact : layout.mode
    }

    private var railWidth: CGFloat { WorkbenchRail.width(for: railMode) }

    private var windowPolicy: LayoutWindowPolicy {
        LayoutWindowPolicy(width: max(0, windowWidth - railWidth))
    }

    /// Every pane id that currently exists. Used to prune per-pane header
    /// exceptions when a pane is destroyed.
    private var paneIdentities: [UUID] { workspace.tabs.sessions.map(\.id) }

    /// The sidebar is shown when the preference says so, unless the window is
    /// too narrow for a docked sidebar. The override is a rendering decision.
    private var sidebarVisible: Bool {
        windowPolicy.sidebarVisible(preference: layout.visible(.side) || navigationHosts)
    }

    private var canDockApproval: Bool {
        windowPolicy.canDockApproval(sidebarDocked: sidebarVisible)
    }

    /// At a narrow width the sidebar can only be an overlay, and only because
    /// the user asked for it — never because a new approval arrived.
    private var sidebarOverlayShown: Bool {
        windowPolicy.sidebarOverlay(preference: layout.visible(.side),
                                    requested: overlays.sidebarOverlayRequested, navigating: navigationHosts)
    }

    /// The approval panel takes a grid column only when there is room for both
    /// it and a readable terminal.
    private var approvalDocked: Bool {
        (layout.visible(.review) || navigationApprovals) && canDockApproval
    }

    /// Too narrow to dock: the user's open approval preference becomes an
    /// overlay over the main area instead of squeezing it. Only an explicit
    /// open puts it on screen.
    private var approvalOverlayShown: Bool {
        (windowPolicy.approvalOverlay(preference: layout.visible(.review), sidebarDocked: sidebarVisible)
            || overlays.approvalOverlayForced || (navigationApprovals && !canDockApproval))
            && !overlays.overlayDismissed && !sidebarOverlayShown
    }

    // Each group is an opaque View so Swift can type-check the modifier
    // families independently instead of solving the whole window at once.
    private var windowChrome: some View {
        chrome
            .background(sizeReader)
            .onAppear {
                if let injectedLayout { layout = injectedLayout }
                bindTopologyCallbacks()
                lifecycle?.showApprovals = {
                    revealInspector(.approvals)
                }
            }
            .onChange(of: workspace.mainPageRequest) { _, request in
                guard let request else { return }
                workspace.mainPageRequest = nil
                page = request
                if request == .terminal {
                    navigationHosts = false
                    overlays.sidebarOverlayRequested = false
                    workspace.terminal?.focus()
                }
            }
            .focusedSceneValue(\.consoleActions, actions)
            .focusedSceneValue(\.moduleNavigation, moduleNavigation)
            .overlay(alignment: .top) {
                // While a confirmed broadcast waits for approval the sheet is
                // dismissed so this window (and its approval sidebar) stays
                // usable; the compact banner re-opens the progress/result.
                BroadcastStatusBanner(workspace: workspace, model: workspace.broadcast)
                    .padding(.top, 6)
            }
    }

    private var sheetsChrome: some View {
        windowChrome
            .sheet(item: $operationDetails) { $0.view(in: workspace) }
            .sheet(item: $hostAction) { item in
                switch item {
                case .create: HostEditor(workspace: workspace, original: nil)
                case let .edit(host): HostEditor(workspace: workspace, original: host)
                case let .context(host, api, tab): HostContextSheet(workspace: workspace, host: host, api: api, tab: tab)
                case let .delete(host): HostDeleteSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
                case .importConfig: HostImportSheet(workspace: workspace, revision: workspace.hostRevision)
                case .importNetcatty: NetcattyImportSheet(workspace: workspace, revision: workspace.hostRevision)
                case let .fingerprint(host): HostFingerprintSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
                }
            }
            // One broadcast sheet for every entry point: the terminal toolbar's "…"
            // menu and the macOS menu bar both call `openBroadcast`, so the two
            // cannot drift into different target sets.
            .sheet(isPresented: Binding(get: { workspace.broadcastPresented },
                                        set: { if !$0 { workspace.closeBroadcast() } })) {
                BroadcastSheet(workspace: workspace, model: workspace.broadcast)
            }
            // One sheet for every "新建隧道" entry point: the host row's menu, the
            // activity page and the system menu all set `openTunnelEditor`.
            .sheet(item: Binding(get: { workspace.openTunnelEditor },
                                 set: { workspace.openTunnelEditor = $0 })) { draft in
                TunnelEditor(workspace: workspace, draft: draft) {
                    workspace.openTunnelEditor = nil
                    page = .activity
                }
            }
    }

    private var confirmationsChrome: some View {
        sheetsChrome
            // One confirmation for every snippet entry point. The toolbar menu and
            // the macOS menu bar both park a plan in `pendingSnippet`, so the
            // multi-line preview cannot exist on one route and not the other — the
            // drift this replaced.
            .confirmationDialog(L("插入多行片段「\(workspace.pendingSnippet?.snippet.name ?? "")」？"),
                                isPresented: Binding(get: { workspace.pendingSnippet != nil },
                                                     set: { if !$0 { workspace.cancelSnippet() } }),
                                presenting: workspace.pendingSnippet) { plan in
                Button(L("插入")) {
                    workspace.confirmSnippet(plan, pageDisplayed: page == .terminal)
                }
                Button(L("取消"), role: .cancel) { workspace.cancelSnippet() }
            } message: { plan in
                Text(plan.previewText)
            }
    }

    private var observedChrome: some View {
        confirmationsChrome
            .onChange(of: workspace.hostRevision) { previous, current in
                hostAction = nil
                if let current, previous != current { approvalNotifications.reset() }
            }
            // A per-pane header exception belongs to that pane's lifetime. Pruning
            // from the live pane set covers every path that destroys a pane —
            // closing one pane, closing a whole tab, or ending everything on quit —
            // so a stale id can never survive into the next pane that happens to
            // reuse the slot.
            .onChange(of: paneIdentities, initial: true) { _, ids in
                layout.prunePaneHeaders(keeping: Set(ids))
            }
            .onChange(of: automaticApproval, initial: true) { _, request in
                guard let request else { return }
                Task {
                    do {
                        try await approvalNotifications.openPrompt(request) {
                            try await workspace.prepareApprovalListDecision(request, decision: .approve)
                        }
                    } catch { workspace.noteError(error.localizedDescription) }
                }
            }
            .onChange(of: workspace.approvals) { _, pending in
                if let plan = approvalNotifications.plan, plan.automatic, !pending.contains(plan.request) {
                    approvalNotifications.cancel()
                }
            }
            .onChange(of: layout.shown(.review)) { _, shown in
                if shown { overlays.overlayDismissed = false }
            }
            .onChange(of: windowPolicy.narrow) { _, narrow in
                if !narrow { overlays.sidebarOverlayRequested = false }
            }
            .onChange(of: canDockApproval) { _, allowed in
                overlays.handleDockThresholdChange(canDockApproval: allowed)
            }
            .onChange(of: workspace.instanceToken) { _, _ in
                approvalNotifications.reset()
                inspectorSection = .approvals
            }
            .sheet(item: Binding(get: { approvalNotifications.plan },
                                 set: { if $0 == nil { approvalNotifications.cancel() } })) { plan in
                ApprovalNotificationConfirmation(plan: plan, confirm: {
                    submitPrompt(plan, rejecting: false)
                }, cancel: {
                    if plan.automatic { submitPrompt(plan, rejecting: true) }
                    else { approvalNotifications.cancel() }
                })
                .interactiveDismissDisabled(plan.automatic)
                .task(id: plan.id) {
                    guard plan.automatic, let expires = plan.request.expiresAt else { return }
                    try? await Task.sleep(for: .seconds(max(0, expires.timeIntervalSinceNow)))
                    if !Task.isCancelled, approvalNotifications.plan?.id == plan.id {
                        approvalNotifications.cancel()
                    }
                }
            }
    }

    private var automaticApproval: Approval? {
        guard workspace.isPresentedService, workspace.canReviewApprovalNotifications else { return nil }
        return approvalNotifications.nextPrompt(in: workspace.approvals)
    }

    private func submitPrompt(_ plan: ApprovalNotificationPlan, rejecting: Bool) {
        Task {
            do {
                try await approvalNotifications.confirm(plan.id, rejecting: rejecting,
                                                         submit: workspace.confirmApprovalNotification)
            } catch { workspace.noteError(error.localizedDescription) }
        }
    }

    private struct PrivilegeWatch: Hashable {
        let scope: PrivilegeDesktopScope?
        let adapter: ObjectIdentifier?
    }

    private var privilegeWatch: PrivilegeWatch {
        .init(scope: workspace.privilegeTaskScope, adapter: workspace.privilegeTaskAdapter.map(ObjectIdentifier.init))
    }

    var body: some View {
        VStack(spacing: 0) {
            // The sidebar material can extend into the top safe area.
            windowTopBar.zIndex(1)
            WorkRecoveryArea(workspace: workspace.remoteWorkflow.active ?? workspace)
                .id(ObjectIdentifier(workspace.remoteWorkflow.active ?? workspace))
            if let remote = workspace.remoteWorkflow.active {
                RemoteWorkflowView(workspace: remote, workflow: workspace.remoteWorkflow, layout: layout,
                                   navigationBlocked: servicePickerOpen,
                                   revealWindowForNavigation: { lifecycle?.showMainWindow() },
                                   notificationRoute: registeredNotificationRoute,
                                   consumeNotificationRoute: { registeredNotificationRoute = nil },
                                   reportNotificationIssue: reportRegisteredNotificationIssue)
                    .id(remote.instanceToken)
            } else {
                localBody
            }
        }
        .task(id: privilegeWatch) {
            await workspace.observePrivilegeTasks(in: workspace.privilegeTaskScope)
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await workspace.remoteWorkflow.refreshServiceAvailability() }
        }
        .onChange(of: workspace.notifier.pendingRoute, initial: true) { _, route in
            guard route != nil, let route = workspace.notifier.takeRoute() else { return }
            handleSystemNotificationRoute(route)
        }
        .onChange(of: workspace.notifier.refusedRegisteredRoute) { _, refusal in
            if let refusal { reportRegisteredNotificationIssue(refusal.issue) }
        }
        .onChange(of: workspace.hostReveal) { _, request in
            presentInspection(request, in: workspace)
        }
        .onChange(of: workspace.remoteWorkflow.active?.hostReveal) { _, request in
            if let remote = workspace.remoteWorkflow.active { presentInspection(request, in: remote) }
        }
        .onAppear {
            workspace.dismissCommandPalette = { closeCommandPalette() }
            lifecycle?.openSettings = { openSettings() }
            lifecycle?.presentCommandPalette = { openCommandPalette(in: $0) }
        }
        .onChange(of: workspace.remoteWorkflow.active?.instanceToken) { _, _ in
            closeCommandPalette(restoreFocus: false)
        }
        .onChange(of: workspace.remoteWorkflow.busy || workspace.remoteWorkflow.needsReselection
                  || servicePickerOpen) { _, blocked in
            if blocked { closeCommandPalette(restoreFocus: false) }
        }
        .overlay {
            if commandPaletteOpen, let scope = paletteNavigationScope {
                CommandPalette(workspace: scope.workspace, mcpDirectory: commandPaletteMCPDirectory,
                               onChoose: runPaletteCommand,
                               onClose: { closeCommandPalette() })
                    .transition(.opacity)
                    .zIndex(50)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ModuleNavigationRequest.notification)) { notice in
            guard let request = notice.object as? ModuleNavigationRequest,
                  workspace.remoteWorkflow.active == nil, request.scope.workspace === workspace else { return }
            navigateModule(request, revealMainWindow: true)
        }
    }

    private func presentInspection(_ request: Workspace.HostReveal?, in source: Workspace) {
        guard let request, source.isPresentedService, source.selected == request.alias else { return }
        if source === workspace {
            page = .terminal
            if !request.openTerminal {
                revealSidebarForNavigation()
            } else {
                navigationHosts = false
                overlays.sidebarOverlayRequested = false
            }
        }
        lifecycle?.showMainWindow()
        if request.openTerminal, let session = source.terminal {
            session.focus()
            // AppKit may close the presenting window after the terminal mounts.
            // Register the intended responder even if the app is still activating.
            Task { @MainActor [weak source, weak session] in
                for _ in 0..<10 {
                    do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                    guard let source, let session, source.isPresentedService,
                          source.hostReveal?.id == request.id, source.tabs.displayed,
                          source.terminal === session, !session.isClosed,
                          !source.isCommandPaletteOpen else { return }
                    guard let window = session.view.window, window.isVisible else { continue }
                    guard window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
                    let responder = window.firstResponder
                    if responder === session.view { continue }
                    guard !(responder is NSTextInputClient), !(responder is NSControl),
                          !(responder is TerminalInputView) else { return }
                    session.focus()
                }
            }
        }
    }

    private var localBody: some View {
        observedChrome
            .modifier(FileDraftRecoveryPresentation(store: workspace.remoteEditors))
            .task(id: promptPollingRevision) {
                if promptPollingRevision != nil { await workspace.credentials.pollPrompts() }
            }
            .onChange(of: page) { _, current in
                navigationHosts = false
                navigationApprovals = false
                workspace.tabs.displayed = current == .terminal
                if current == .terminal { workspace.terminal?.focus() }
            }
            .onChange(of: layout.mode) { _, _ in
                focusToolsOpen = false
                overlays = ChromeOverlayState()
                navigationHosts = false
                navigationApprovals = false
            }
    }

    private var headerTabs: AnyView? {
        guard page == .terminal, workspace.tabs.currentTab != nil else { return nil }
        return AnyView(TerminalTabBar(workspace: workspace, layout: layout, action: $hostAction,
                                      open: open, search: searchHosts, newTab: newTab))
    }

    private var windowTopBar: some View {
        let remote = workspace.remoteWorkflow.active != nil
        return HStack(spacing: 0) {
            if !remote {
                TopChrome(workspace: workspace, layout: layout, page: $page, paletteOpen: $paletteOpen,
                          toggleSidebar: toggleSidebar, toggleApprovals: toggleApprovals,
                          leaveFocus: layout.toggleFocus,
                          openMcpOperations: { openCommandPalette(mcpDirectory: true) },
                          relatedNavigation: relatedNavigation, focusToolsOpen: focusToolsOpen,
                          toggleFocusTools: { focusToolsOpen.toggle() },
                          terminalTabs: headerTabs,
                          sidebarShown: sidebarVisible || sidebarOverlayShown,
                          approvalShown: (approvalDocked || approvalOverlayShown) && inspectorSection == .approvals)
            }
            if remote || (!sidebarVisible && !sidebarOverlayShown && showsRail) {
                RemoteWorkflowPicker(local: workspace, showFileButton: remote,
                                     onPresentationChange: { servicePickerOpen = $0 })
                    .fixedSize(horizontal: !remote, vertical: false)
            }
        }
        .padding(.leading, ChromeMetrics.windowButtonsWidth)
        .frame(minHeight: ChromeMetrics.titleBarHeight)
        .background(NativeAppColors.chrome)
        .overlay(alignment: .bottom) { NativeAppColors.line.frame(height: 1).allowsHitTesting(false) }
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            FileDraftRecoveryBanner(store: workspace.remoteEditors)
            content
                .overlay(alignment: .topTrailing) { approvalNotificationBanner }
            FootChrome(workspace: workspace, layout: layout, retry: retry,
                       openTerminal: returnToTerminal, locate: locate, page: page,
                       revealApprovals: { revealInspector(.approvals) },
                       showLayout: { paletteOpen.toggle() }, showTasks: showTasks)
        }
        .overlay(alignment: .topLeading) { peeks }
    }

    private var relatedNavigation: RelatedNavigation {
        let scope = navigationScope
        var primaryDestinations: Set<NavigationModule> = [.terminal, .audit, .activity, .approvals]
        if scope.host == nil { primaryDestinations.insert(.files) }
        return RelatedNavigation(source: navigationSource, workspace: workspace, inline: true,
                                 excluding: primaryDestinations) { module in
            navigateModule(ModuleNavigationRequest(module: module, scope: scope))
        }
    }

    private var navigationSource: NavigationModule {
        if navigationHosts || hostSearchFocused { return .hosts }
        switch page {
        case .terminal:
            return workspace.terminal == nil || (sidebarVisible && workspace.selected != workspace.terminal?.host)
                ? .hosts : .terminal
        case .audit: return .audit
        case .activity:
            switch workspace.activitySection {
            case .overview: return .dashboard
            case .tunnels: return .tunnels
            case .sessions: return .residentSessions
            case .containers: return .containers
            case .events, .jobs: return .activity
            }
        case .credentials: return .dashboard
        }
    }

    private var navigationScope: ModuleNavigationScope {
        .current(workspace, onTerminal: page == .terminal, preferHost: navigationSource == .hosts)
    }

    private var moduleNavigation: ModuleNavigationActions {
        ModuleNavigationActions(available: { $0.isAvailable(in: workspace) }, open: { module in
            navigateModule(ModuleNavigationRequest(module: module, scope: navigationScope))
        })
    }

    private func navigateModule(_ request: ModuleNavigationRequest, revealMainWindow: Bool = false) {
        let module = request.module
        if let blocker = mainNavigationBlocker(window: lifecycle?.mainWindow, source: workspace) {
            workspace.noteNavigationBlock(blocker)
            return
        }
        guard !commandPaletteOpen, !workspace.isCommandPaletteOpen else {
            workspace.noteNavigationBlock(ModuleNavigationBlocker.popover.message)
            return
        }
        guard workspace.remoteWorkflow.active == nil, module.isAvailable(in: workspace) else {
            workspace.noteAction(L("当前服务不提供此模块"))
            return
        }
        guard request.scope.matches(workspace, module: module) else {
            workspace.noteAction(L("导航来源已变化，请重新选择。"))
            return
        }
        workspace.clearNavigationBlock()
        navigationHosts = module == .hosts
        navigationApprovals = module == .approvals
        if revealMainWindow { lifecycle?.showMainWindow() }
        switch module {
        case .approvals:
            inspectorSection = .approvals
            overlays.sidebarOverlayRequested = false
            overlays.overlayDismissed = false
        case .dashboard: showActivity(.overview)
        case .terminal:
            page = .terminal
            workspace.tabs.displayed = true
            workspace.terminal?.focus()
        case .execute: workspace.execution.launch(host: request.scope.host)
        case .hosts:
            if let host = request.scope.host {
                workspace.navigateToInspectedHost(host, openTerminal: false)
            }
        case .files:
            if let host = request.scope.host { workspace.fileBrowser.open(workspace, host: host) }
            else { workspace.fileBrowser.open(workspace) }
        case .tunnels: showActivity(.tunnels)
        case .audit: page = .audit
        case .activity: showActivity(.events)
        case .topology: workspace.topology.launch()
        case .residentSessions:
            workspace.sessions.navigate(to: .resident(id: nil))
            showActivity(.sessions)
        case .containers: showActivity(.containers)
        case .proxies: showSettings(.proxies)
        case .keys: showSettings(.keys)
        case .recordings: showSettings(.recordings)
        case .sync, .config: showSettings(.configSync)
        }
    }

    private func showActivity(_ section: TunnelSection) {
        workspace.activitySection = section
        page = .activity
    }

    private func showSettings(_ section: SettingsSection) {
        workspace.settingsSection = section
        openSettings()
    }

    @ViewBuilder private var approvalNotificationBanner: some View {
        if workspace.available, let revision = workspace.hostRevision, !workspace.approvals.isEmpty {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                // The inspector already exposes the live count in both tabs.
                // A floating card here could cover a different selected request.
                if let request = approvalNotifications.visible(in: workspace.approvals, now: context.date,
                                                               inspectorVisible: approvalDocked || approvalOverlayShown) {
                    ApprovalNotificationBanner(request: request,
                                               shortcutsAvailable: workspace.canReviewApprovalNotifications,
                                               busy: approvalNotifications.loading || approvalNotifications.submitting,
                                               open: { decision in
                        let route = SystemNotifier.Route(kind: .approval, id: request.id, host: request.host,
                                                         revision: revision, decision: decision)
                        handleApprovalNotificationRoute(route)
                    }, dismiss: { approvalNotifications.dismiss(request.id) },
                                               serviceName: workspace.remoteServiceName)
                    .padding(8)
                }
            }
        }
    }

    private func handleSystemNotificationRoute(_ route: SystemNotifier.Route) {
        guard route.registeredScope != nil else {
            guard workspace.isPresentedService else { return }
            lifecycle?.showMainWindow()
            handleApprovalNotificationRoute(route)
            return
        }
        do {
            guard let remote = workspace.remoteWorkflow.active else { throw RegisteredNotificationIssue.changedService }
            try remote.validateRegisteredNotification(route)
            lifecycle?.showMainWindow()
            registeredNotificationRoute = route
        } catch {
            reportRegisteredNotificationIssue(.verificationFailure(error))
        }
    }

    private func reportRegisteredNotificationIssue(_ issue: RegisteredNotificationIssue) {
        let presenting = workspace.remoteWorkflow.active ?? workspace
        presenting.noteAction(issue.localizedDescription)
        if issue != .locked { lifecycle?.showMainWindow() }
    }

    private func handleApprovalNotificationRoute(_ route: SystemNotifier.Route) {
        guard route.kind == .approval else { locate(route); return }
        Task {
            do {
                if route.decision != nil {
                    try await approvalNotifications.open { try await workspace.prepareApprovalNotification(route) }
                } else {
                    try await workspace.refreshNotificationApproval(id: route.id, revision: route.revision)
                    locate(route)
                }
            } catch {
                workspace.noteError(error.localizedDescription)
            }
        }
    }

    /// The four edge handles plus the floating panel. A peek is never written
    /// to preferences, so a glance at the host list cannot change the layout.
    @ViewBuilder private var peeks: some View {
        ForEach(LayoutEdge.allCases, id: \.rawValue) { edge in
            EdgePeekHandle(edge: edge, layout: layout, controller: peek, pin: pin,
                           foldedForDisplay: foldedForDisplay)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: alignment(for: edge))
        }
        if let edge = peek.edge, peek.isShown {
            EdgePeekPanel(edge: edge, layout: layout, controller: peek, close: {}, pin: pin,
                          foldedForDisplay: foldedForDisplay)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: panelAlignment(for: edge))
                .padding(12)
        }
    }

    /// Regions whose preference says "shown" but the window is too narrow to
    /// render. A peek treats these as hidden, so the width-driven fold is always
    /// reachable from its own edge.
    private var foldedForDisplay: Set<LayoutRegion> {
        layout.shown(.side) && !sidebarVisible ? [.side] : []
    }

    private func pin(_ region: LayoutRegion) {
        if region == .side {
            layout.set(.side, shown: true)
            peek.hide()
            revealSidebarForNavigation()
            return
        }
        layout.set(region, shown: true)
        peek.hide()
        if region == .review {
            revealInspector(.approvals)
        }
    }

    private func alignment(for edge: LayoutEdge) -> Alignment {
        switch edge {
        case .leading: .leading
        case .trailing: .trailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    private func panelAlignment(for edge: LayoutEdge) -> Alignment {
        switch edge {
        case .leading: .topLeading
        case .trailing: .topTrailing
        case .top: .top
        case .bottom: .bottom
        }
    }

    private var sizeReader: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear {
                    windowWidth = proxy.size.width
                }
                .onChange(of: proxy.size.width) { _, width in
                    windowWidth = width
                }
        }
    }

    private var actions: ConsoleActions {
        let snippetTarget = workspace.terminal
        return ConsoleActions(
            workspace: workspace,
            tabs: ConsoleTabMenu(tabs: workspace.tabs, terminalPageDisplayed: page == .terminal),
            search: searchHosts, newTab: newTab, cycle: cycle,
            jump: { id in
                guard let index = ConsoleTabMenu.currentIndex(of: id, in: workspace.tabs) else { return }
                jump(index)
            },
            toggleSidebar: toggleSidebar, toggleApprovals: toggleApprovals,
            split: { if page == .terminal { workspace.splitTerminal($0) } },
            canSplit: { page == .terminal && workspace.canSplit($0) },
            cyclePane: { if page == .terminal { workspace.selectPane($0) } },
            setMode: { layout.select($0) }, toggleFocus: layout.toggleFocus,
            togglePalette: { paletteOpen.toggle() }, mode: layout.mode,
            showTunnels: { showActivity(.tunnels) },
            newTunnel: {
                workspace.openTunnelEditor = TunnelEditorDraft(
                    host: workspace.selected ?? workspace.hosts.first?.name ?? "")
            },
            snippetNames: workspace.snippets.snippets.map(\.name),
            snippetTarget: snippetTarget,
            allowsSnippets: workspace.available && workspace.snippets.supported
                && page == .terminal && workspace.tabs.displayed,
            insertSnippet: { name in
                guard let snippetTarget, workspace.terminal === snippetTarget,
                      let snippet = workspace.snippets.snippets.first(where: { $0.name == name })
                else { return }
                // The same call the toolbar makes. The window supplies the page
                // because the menu bar cannot know it; the preview, the target
                // re-check and the outcome all happen inside the workspace, so
                // this entry cannot drift from the toolbar's.
                workspace.insertSnippet(snippet, from: .systemMenu, pageDisplayed: page == .terminal)
            },
            showSnippets: {
                workspace.settingsSection = .snippets
                openSettings()
            },
            openExecution: { workspace.execution.launchFromConsole(terminalPageDisplayed: page == .terminal) },
            openPlaybooks: { workspace.playbooks.launch() },
            openBinaryFile: { showBinaryFile(.read, host: workspace.selected ?? workspace.terminal?.sshHost) },
            openOrderedSFTPBatch: {
                orderedSFTPBatch.open(workspace: workspace, host: workspace.selected ?? workspace.terminal?.sshHost)
            },
            openBroadcast: { workspace.openBroadcast() }
        )
    }

    // MARK: PM25 · Command palette

    private func mainNavigationBlocker(window: NSWindow?, source: Workspace) -> String? {
        if let blocker = ModuleNavigationInput.blocker(destination: window) { return blocker.message }
        if paletteOpen || servicePickerOpen { return ModuleNavigationBlocker.popover.message }
        if source.pendingSnippet != nil { return ModuleNavigationBlocker.modal.message }
        if workspace.remoteWorkflow.busy { return L("请等服务切换完成。") }
        if workspace.remoteWorkflow.needsReselection || !source.isPresentedService {
            return L("请重新选择服务。")
        }
        return nil
    }

    /// Opens the single palette instance and records the first responder so
    /// closing restores focus where the user was.
    private func openCommandPalette(mcpDirectory: Bool = false, in requestedWindow: NSWindow? = nil) {
        guard !commandPaletteOpen else { return }
        let scope = workspace.remoteWorkflow.active.map { ModuleNavigationScope.current($0, onTerminal: $0.tabs.displayed) }
            ?? navigationScope
        let window = requestedWindow ?? lifecycle?.mainWindow ?? NSApp.mainWindow ?? NSApp.keyWindow
        if let blocker = mainNavigationBlocker(window: window, source: scope.workspace) {
            scope.workspace.noteNavigationBlock(blocker)
            return
        }
        guard let window else {
            scope.workspace.noteNavigationBlock(ModuleNavigationBlocker.windowUnavailable.message)
            return
        }
        // AX presses and first clicks can precede key-window delivery. The
        // visible main window can present now and focus when activation finishes.
        if !window.isKeyWindow { lifecycle?.showMainWindow() }
        guard window.isVisible, !window.isMiniaturized else {
            scope.workspace.noteNavigationBlock(ModuleNavigationBlocker.windowUnavailable.message)
            return
        }
        scope.workspace.clearNavigationBlock()
        paletteNavigationScope = scope
        scope.workspace.isCommandPaletteOpen = true
        paletteFocusReturn = CommandPaletteFocusReturn(window: window)
        commandPaletteMCPDirectory = mcpDirectory
        commandPaletteOpen = true
    }

    /// Closes the palette and returns focus to the recorded responder when it
    /// is still attached to a window; otherwise falls back to the active
    /// terminal, or the main window itself. Opening/closing alone never changes
    /// the selected host, page, tab or pane.
    private func closeCommandPalette(restoreFocus: Bool = true) {
        guard commandPaletteOpen else { return }
        let source = paletteNavigationScope?.workspace
        if restoreFocus, let blocker = ModuleNavigationInput.blocker(destination: paletteFocusReturn?.window) {
            source?.noteNavigationBlock(blocker.message)
            return
        }
        commandPaletteOpen = false
        paletteNavigationScope = nil
        source?.isCommandPaletteOpen = false
        let focus = paletteFocusReturn
        paletteFocusReturn = nil
        guard restoreFocus, let focus else { return }
        DispatchQueue.main.async {
            guard !commandPaletteOpen, let window = focus.window, window.isKeyWindow,
                  ModuleNavigationInput.blocker(destination: window) == nil, !focus.restore()
            else { return }
            if let session = source?.terminal, !session.isClosed, session.view.window === window {
                session.focus()
            } else {
                window.makeFirstResponder(nil)
            }
        }
    }

    private func showBinaryFile(_ entry: BinaryFileEntry, host: String?, path: String? = nil) {
        binaryFileWindow.open(entry, host: host, path: path, workspace: workspace)
    }

    /// Runs a palette destination after the palette has closed and focus has
    /// returned to the original surface. Every branch is navigation or a
    /// pre-fill through an existing confirmation-protected entry point.
    private func runPaletteCommand(_ destination: PaletteDestination) {
        if case let .remote(request) = destination {
            guard let source = paletteNavigationScope?.workspace,
                  request.availability(in: source).isEnabled,
                  ModuleNavigationInput.allowsNavigation() else { return }
            closeCommandPalette(restoreFocus: false)
            NotificationCenter.default.post(name: RemotePaletteRequest.notification, object: request)
            return
        }
        if case let .module(module) = destination {
            let scope = paletteNavigationScope
            closeCommandPalette(restoreFocus: false)
            guard let scope else { return }
            let request = ModuleNavigationRequest(module: module, scope: scope)
            if scope.workspace === workspace { navigateModule(request) }
            else { request.send() }
            return
        }
        if case let .webDavSync(request) = destination,
           let source = paletteNavigationScope?.workspace, source.remoteServiceName != nil {
            guard request.availability(in: source).isEnabled, ModuleNavigationInput.allowsNavigation() else { return }
            closeCommandPalette(restoreFocus: false)
            NotificationCenter.default.post(name: WebDavPaletteRequest.remoteNotification, object: request)
            return
        }
        guard paletteNavigationScope?.workspace === workspace, workspace.remoteWorkflow.active == nil else {
            closeCommandPalette()
            return
        }
        if case let .webDavSync(request) = destination {
            guard ModuleNavigationInput.allowsNavigation(), request.prepare(in: workspace) else { return }
            closeCommandPalette(restoreFocus: false)
            openSettings()
            return
        }
        if case .localEnvironment(let choice) = destination {
            guard ModuleNavigationInput.allowsNavigation() else { return }
            closeCommandPalette(restoreFocus: false)
            choice.open(in: workspace)
            return
        }
        closeCommandPalette()
        switch destination {
        case .page(let destinationPage):
            page = destinationPage
            if destinationPage == .terminal {
                workspace.tabs.displayed = true
                workspace.terminal?.focus()
            } else if destinationPage == .audit, workspace.review.auditTime == nil {
                workspace.queryAudit(workspace.review.auditQuery)
            }
        case .activity(let section):
            workspace.activitySection = section
            page = .activity
        case .settings(let section):
            workspace.settingsSection = section
            openSettings()
        case .approvalReview(let tab):
            workspace.approvalPolicies.tab = tab
            workspace.settingsSection = .review
            openSettings()
        case .monitor(let section):
            workspace.monitoringSection = section
            openWindow(id: ServiceMonitorView.windowID)
        case .remoteServices:
            RemoteDaemonPanelNavigation.request(for: workspace)
            openSettings()
        case .remoteVersionCheck(let alias):
            RemoteDaemonPanelNavigation.request(for: workspace, showVersion: true, alias: alias)
            openSettings()
        case .hostConnect(let host):
            guard workspace.hosts.contains(where: { $0.name == host }) else {
                workspace.noteAction(L("该主机已不在当前主机列表中。"))
                return
            }
            page = .terminal
            workspace.tabs.displayed = true
            workspace.openTerminal(for: host)
        case .hostLocate(let host):
            guard workspace.hosts.contains(where: { $0.name == host }) else {
                workspace.noteAction(L("该主机已不在当前主机列表中。"))
                return
            }
            workspace.navigateToInspectedHost(host, openTerminal: false)
        case .hostContext(let host, let tab):
            guard let scope = workspace.hostContextScope, scope.supports(tab),
                  let target = workspace.hosts.first(where: { $0.name == host }),
                  let api = workspace.hostContextAPI(for: scope) else {
                workspace.noteAction(L("当前服务不支持连接档案或共享记忆。"))
                return
            }
            hostAction = .context(target, api, tab)
        case .selectSession(let id):
            guard let session = workspace.tabs.sessions.first(where: { $0.id == id }),
                  !session.isClosed, workspace.tabs.containing(session) != nil else {
                workspace.noteAction(L("目标窗格或标签已关闭，未切换焦点。"))
                return
            }
            page = .terminal
            workspace.tabs.displayed = true
            workspace.selectTerminal(session)
            session.focus()
        case .approval(let id):
            // Locate only: the request must still be pending in the current
            // daemon snapshot, and nothing here responds to it.
            guard workspace.approvals.contains(where: { $0.id == id }) else {
                workspace.noteAction(L("该待审批事项已不在当前待办中，未定位。"))
                return
            }
            revealInspector(.approvals)
            workspace.locateRequest = LocateRequest(target: .approval(id), revision: workspace.hostRevision)
        case .approvalQueue:
            revealInspector(.approvals)
        case .riskCheck(let command, let host):
            operationDetails = .risk(command: command, host: host)
        case .fileProperties(let host, let path):
            operationDetails = .file(host: host, path: path)
        case .snippetRun(let snippet):
            guard workspace.snippets.snippets.contains(snippet), workspace.supportsShared("snippets.params") else {
                workspace.noteAction(L("该命令片段已不存在。"))
                return
            }
            operationDetails = .snippet(snippet)
        case .openExecution(let host):
            workspace.execution.launch(host: host)
        case .openPlaybooks:
            workspace.playbooks.launch()
        case .openTopology:
            workspace.topology.launch()
        case .newHost:
            hostAction = .create
        case .importConfig:
            hostAction = .importConfig
        case .newTunnel(let host):
            workspace.openTunnelEditor = TunnelEditorDraft(host: host ?? workspace.selected ?? "")
        case .binaryFile(let entry, let host, let path):
            showBinaryFile(entry, host: host, path: path)
        case .filePermissions(let host, let path):
            orderedSFTPBatch.openFromPalette(workspace: workspace, host: host ?? workspace.hosts.first?.name ?? "",
                                             operation: .chmod, path: path)
        case .orderedSFTPBatch(let host, let checksumPath):
            orderedSFTPBatch.open(workspace: workspace, host: host, checksumPath: checksumPath)
        case .executionForm(let mode, let host):
            workspace.execution.launchForm(mode: mode, host: host)
        case .jobs(let section, let taskID):
            workspace.sharedJobsSection = section
            workspace.mcpTaskLocation = taskID.map { McpTaskLocation(id: $0, revision: workspace.hostRevision) }
            workspace.activitySection = .jobs
            page = .activity
        case .session(let destination):
            workspace.sessions.navigate(to: destination)
            workspace.activitySection = .sessions
            page = .activity
        case .independentFiles:
            let selected = workspace.remoteWorkflow.active ?? workspace
            selected.fileBrowser.open(selected)
        case .openFiles:
            let selected = workspace.remoteWorkflow.active ?? workspace
            if selected.terminal?.canUseFiles != true || selected !== workspace {
                selected.fileBrowser.open(selected)
                return
            }
            page = .terminal
            workspace.tabs.displayed = true
            layout.set(.files, shown: true)
        case .openBroadcast:
            workspace.openBroadcast()
        case .insertSnippet(let snippet):
            // closeCommandPalette queues restoration of the first responder.
            // Capture the pane now, then deliver behind that restoration, never
            // to a different tab that happens to be active on the next turn.
            let pane = workspace.terminal
            let terminalID = pane?.terminalId
            let revision = workspace.hostRevision
            DispatchQueue.main.async {
                guard !commandPaletteOpen, workspace.isPresentedService,
                      workspace.hostRevision == revision, let pane,
                      workspace.terminal === pane, pane.terminalId == terminalID else {
                    workspace.noteAction(SnippetInsertionOutcome.targetChanged.message)
                    return
                }
                guard workspace.snippets.snippets.contains(snippet) else {
                    workspace.noteAction(L("该命令片段已不存在。"))
                    return
                }
                workspace.insertSnippet(snippet, from: .other, pageDisplayed: page == .terminal)
            }
        case .searchHosts:
            searchHosts()
        case .toggleSidebar:
            toggleSidebar()
        case .toggleApprovals:
            toggleApprovals()
        case .layoutPalette:
            paletteOpen.toggle()
        case .layoutMode(let mode):
            layout.select(mode)
        case .newTab:
            newTab()
        case .split(let direction):
            workspace.splitTerminal(direction)
        case .refresh:
            workspace.refresh()
        case .refreshLocalEnvironments(let scope):
            Task {
                guard scope.matches(workspace), LocalTerminalPicker(workspace).canRefresh else { return }
                await workspace.refreshLocalEnvironments()
            }
        case .module, .remote, .webDavSync, .localEnvironment:
            break
        }
    }

    /// Overview cards jump to existing pages and panels. None of these
    /// decisions approves, executes, connects or edits anything.
    private func overviewNavigate(_ route: OverviewRoute) {
        switch route {
        case .hosts:
            page = .terminal
            searchHosts()
        case .approvals:
            revealInspector(.approvals)
        case .anomalies, .audit:
            page = .audit
            if workspace.review.auditTime == nil { workspace.queryAudit(workspace.review.auditQuery) }
        case .tunnels:
            workspace.activitySection = .tunnels
            page = .activity
        case .credentials:
            page = .credentials
        case .diagnostics:
            workspace.settingsSection = .diagnostics
            openSettings()
        case .topology:
            workspace.topology.launch()
        }
    }

    /// The topology window lives on its own; its only callbacks are explicit
    /// navigation the user triggers from a node's detail actions. Opening the
    /// window, selecting nodes and filtering never call any of these.
    private func bindTopologyCallbacks() {
        workspace.topology.onLocateHost = { host in
            workspace.navigateToInspectedHost(host, openTerminal: false)
        }
        workspace.topology.onOpenTerminal = { host in
            workspace.navigateToInspectedHost(host, openTerminal: true)
        }
        workspace.topology.onOpenExecution = { host in
            guard workspace.isPresentedService, workspace.hosts.contains(where: { $0.name == host }) else { return }
            workspace.execution.launch(host: host)
        }
        workspace.topology.onOpenTunnels = {
            guard workspace.isPresentedService else { return }
            showActivity(.tunnels)
            lifecycle?.showMainWindow()
        }
        workspace.topology.onOpenActivity = {
            guard workspace.isPresentedService else { return }
            showActivity(.events)
            lifecycle?.showMainWindow()
        }
        workspace.topology.onOpenProxyManagement = {
            guard workspace.isPresentedService else { return }
            showSettings(.proxies)
        }
    }

    private func retry() { workspace.retry() }

    private func returnToTerminal() {
        page = .terminal
        if let session = workspace.terminal { workspace.selectTerminal(session) }
    }

    /// Returns to the exact pane that started a transfer. The pane object is
    /// the identity: a closed pane reports why instead of opening a new
    /// session under the same alias.
    private func locate(_ session: TerminalSession) {
        guard workspace.isPresentedService, workspace.tabs.containing(session) != nil else {
            workspace.noteAction(L("发起这次传输的窗格已关闭，任务结果保留在原连接上。"))
            return
        }
        page = .terminal
        workspace.tabs.displayed = true
        workspace.selectTerminal(session)
    }

    @ViewBuilder private var content: some View {
        HStack(spacing: 0) {
            if showsRail {
                WorkbenchRail(page: railPage, mode: railMode, credentialsWaiting: credentialsWaiting)
            }
            if sidebarVisible {
                HostSidebar(workspace: workspace, action: $hostAction, open: open, layout: layout,
                            compact: density == .compact, onSearchFocusChange: { hostSearchFocused = $0 },
                            onServicePresentationChange: { servicePickerOpen = $0 })
                    // A fixed width, not `idealWidth`: the drag writes this
                    // value on drop, so the layout must not also be trying to
                    // pull it back to a stored ideal on every frame.
                    .frame(width: sidebarDrag ?? layout.profile.width)
                sidebarDivider
            }
            main
                .padding(.trailing, approvalDocked ? inspectorWidth : 0)
                .overlay(alignment: .trailing) {
                    if approvalDocked || approvalOverlayShown { inspector }
                }
        }
        .overlay(alignment: .leading) {
            if sidebarOverlayShown {
                sidebarOverlay.padding(.leading, railWidth)
            }
        }
    }

    /// The narrow-window sidebar. It floats over the main area instead of
    /// squeezing the terminal, and closing it is an overlay decision: the
    /// `side` preference keeps whatever the user last chose.
    private var sidebarOverlay: some View {
        HostSidebar(workspace: workspace, action: $hostAction, open: open, layout: layout,
                    compact: density == .compact, onSearchFocusChange: { hostSearchFocused = $0 },
                    onServicePresentationChange: { servicePickerOpen = $0 })
            .frame(width: max(240, min(320, layout.profile.width)))
            .frame(maxHeight: .infinity)
            .background {
                Rectangle().fill(NativeAppColors.chrome)
                    .shadow(color: .black.opacity(0.16), radius: 12, x: 4)
            }
            .overlay(alignment: .trailing) { NativeAppColors.line.frame(width: 1).allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sidebar-overlay")
            .overlay(alignment: .topTrailing) {
                Button {
                    overlays.sidebarOverlayRequested = false
                    navigationHosts = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(6)
                .help(L("收起主机浮层（不改变侧栏设置）"))
                .accessibilityLabel(L("收起主机浮层"))
                .accessibilityIdentifier("close-sidebar-overlay")
            }
    }

    /// The sidebar's edge. The drag is previewed locally and only committed on
    /// drop, matching the file drawer: a live resize must never reach the
    /// preference store frame by frame.
    private var sidebarDivider: some View {
        Rectangle().fill(NativeAppColors.canvas)
            .frame(width: 5)
            .contentShape(Rectangle())
            .overlay { Capsule().fill(.secondary).frame(width: 2, height: 24).allowsHitTesting(false) }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($sidebarDrag) { value, drag, _ in
                    drag = SidebarResize.width(base: layout.profile.width, translation: value.translation.width)
                }
                .onEnded { value in
                    layout.setWidth(SidebarResize.width(base: layout.profile.width,
                                                        translation: value.translation.width))
                })
            .help(L("拖动调整主机侧栏宽度"))
            .accessibilityElement()
            .accessibilityLabel(L("主机侧栏宽度"))
            .accessibilityIdentifier("sidebar-divider")
            .accessibilityValue("\(Int(layout.profile.width)) pt")
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 16.0 : -16.0
                layout.setWidth(layout.profile.width + step)
            }
    }

    /// Switching primary pages keeps the same mounted terminal and split tree.
    private var main: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                TerminalPage(workspace: workspace, layout: layout, action: $hostAction, open: open,
                             search: searchHosts, newTab: newTab, tabsInToolbar: true)
                    .opacity(page == .terminal ? 1 : 0)
                    .allowsHitTesting(page == .terminal)
                    .accessibilityHidden(page != .terminal)
                switch page {
                case .terminal: EmptyView()
                case .activity: pagePanel(ActivityView(review: workspace.review,
                                                       online: workspace.eventStreamOnline,
                                                       layout: layout, workspace: workspace,
                                                       navigateOverview: overviewNavigate))
                case .audit: pagePanel(AuditView(workspace: workspace, layout: layout,
                                                 prefill: auditPrefill,
                                                 consumePrefill: { auditPrefill = nil },
                                                 relatedQuery: $auditRelatedQuery,
                                                 goToTerminal: returnToTerminal))
                case .credentials: pagePanel(CredentialsView(workspace: workspace, layout: layout))
                }
            }
            .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
        }
    }

    private var inspectorWidth: CGFloat {
        min(340, max(280, (windowWidth - railWidth) * 0.28))
    }

    // One subtree on either side of the docking threshold. Resizing should
    // never recreate a pending decision, discard a filter or change task IDs.
    private var inspector: some View {
        WorkbenchInspector(workspace: workspace, layout: layout, section: $inspectorSection,
                           openAudit: openAudit, close: closeInspector, openJobs: openJobs,
                           localNavigation: AnyView(relatedApprovalNavigation),
                           locateJob: locateInspectorTask)
            .frame(width: inspectorWidth)
            .frame(maxHeight: .infinity)
            .background {
                NativeAppColors.raised
                    .shadow(color: .black.opacity(approvalDocked ? 0 : 0.16), radius: 12, x: -4)
            }
            .overlay(alignment: .leading) { NativeAppColors.line.frame(width: 1).allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(approvalDocked ? "approval-dock" : "approval-overlay")
    }

    private func revealInspector(_ section: WorkbenchInspectorSection) {
        guard workspace.isPresentedService else { return }
        inspectorSection = section
        navigationHosts = false
        navigationApprovals = true
        overlays.sidebarOverlayRequested = false
        overlays.overlayDismissed = false
    }

    private func showTasks() {
        revealInspector(.tasks)
    }

    private func locateInspectorTask(_ row: SharedTask, _ scope: SharedTaskServiceScope) {
        guard !commandPaletteOpen, !workspace.isCommandPaletteOpen else { return }
        if let reason = mainNavigationBlocker(window: lifecycle?.mainWindow, source: workspace) {
            workspace.noteNavigationBlock(reason)
            return
        }
        guard workspace.stageInspectorTask(row, from: scope) else {
            workspace.noteAction(L("任务定位来自上一个服务实例，请重新选择。"))
            return
        }
        openJobs()
    }

    private func openJobs() {
        guard workspace.isPresentedService else { return }
        workspace.sharedJobsSection = .exec
        showActivity(.jobs)
        closeInspector(restoreFocus: false)
    }

    private func closeInspector() { closeInspector(restoreFocus: true) }

    private func closeInspector(restoreFocus: Bool) {
        navigationApprovals = false
        overlays.dismissApprovalOverlay()
        if canDockApproval && layout.shown(.review) {
            layout.set(.review, shown: false)
        }
        guard restoreFocus, page == .terminal, let pane = workspace.terminal else { return }
        DispatchQueue.main.async {
            guard workspace.isPresentedService, workspace.tabs.displayed, workspace.terminal === pane,
                  !commandPaletteOpen, !approvalDocked, !approvalOverlayShown,
                  let window = pane.view.window, window.attachedSheet == nil,
                  ModuleNavigationInput.blocker(destination: window) == nil else { return }
            pane.focus()
        }
    }

    private var relatedApprovalNavigation: some View {
        let scope = ModuleNavigationScope.current(workspace, onTerminal: false)
        return RelatedNavigation(source: .approvals, workspace: workspace, identifier: "approval-related-navigation") {
            navigateModule(ModuleNavigationRequest(module: $0, scope: scope))
        }
    }

    private func openAudit(_ request: AuditPrefill) {
        guard request.isCurrent(in: workspace) else {
            workspace.noteAction(L("无法应用关联筛选。请返回原记录重新打开。"))
            return
        }
        guard !commandPaletteOpen, !workspace.isCommandPaletteOpen else { return }
        if let reason = mainNavigationBlocker(window: lifecycle?.mainWindow, source: workspace) {
            workspace.noteNavigationBlock(reason)
            return
        }
        overlays.dismissApprovalOverlay()
        navigationApprovals = false
        auditPrefill = request
        page = .audit
    }

    /// The confirmation body for a pending prefill.
    ///
    /// Names the new command, the target it will run on, and — when they differ —
    /// the target it replaces. An unmappable target says so and says nothing will
    /// be applied, because "replace the draft with a command aimed nowhere" is not
    /// an offer worth making.
    static func prefillMessage(_ prefill: ExecutionModel.Prefill,
                               current: SingleTarget?) -> String {
        if let refusal = prefill.refusal, prefill.target == nil {
            return L("这条记录无法确定执行目标：\n\(refusal)\n\n草稿和目标都会保持不变，也不会执行任何命令。")
        }
        var lines = [L("新命令："), prefill.command, ""]
        lines.append(L("执行目标：\(prefill.target?.title ?? L("需要重新选择"))"))
        if let current, let target = prefill.target, current != target {
            lines.append(L("（当前目标是「\(current.title)」，确认后才会切换）"))
        }
        lines.append("")
        lines.append(L("原草稿会保留到这次确认之前，取消不会改变任何内容，也不会执行任何命令。"))
        return lines.joined(separator: "\n")
    }

    /// Navigate to what a tapped notification pointed at.
    ///
    /// Three rules, all of them the point of routing on identifiers rather than
    /// on payloads:
    ///
    /// 1. **Nothing is decided or executed.** There is no `respond`, no
    ///    `rejectApproval` and no exec route anywhere below — only `page`,
    ///    `select`, and the audit query.
    /// 2. **The instance is verified first.** A route from another daemon
    ///    instance names an id that now belongs to a different object, so it is
    ///    reported instead of located.
    /// 3. **The object is re-read, not remembered.** An approval is located by
    ///    looking it up in the current pending set; a request that has since been
    ///    decided, expired, or dropped from the list is reported as gone rather
    ///    than matched to a lookalike.
    private func locate(_ route: SystemNotifier.Route) {
        switch route.kind {
        case .approval:
            guard route.revision == nil || route.revision == workspace.hostRevision else {
                workspace.noteAction(L("这条通知来自上一个 daemon 实例，对应审批已无法确认。请刷新待办后重试。"))
                return
            }
            // Pending *or* already decided: a decided request is still a real
            // record the user may want to look at, and the panel can show it under
            // its history. Only a request the client no longer holds at all is
            // "gone".
            let known = workspace.approvals.contains { $0.id == route.id }
                || workspace.review.resolved.contains { $0.id == route.id }
            guard known else {
                workspace.noteAction(L("这条通知对应的审批已不在待办中（可能已被处理或过期）。"))
                return
            }
            // The approval sidebar is the only place a request can be shown, so
            // opening it is the whole navigation. It is a display decision for
            // this width, never a preference write.
            revealInspector(.approvals)
            // Opening the panel is not locating. The request id goes with it, so
            // the panel can lift a filter, open the history disclosure and scroll
            // to the card — without this the tap only ever showed the top of the
            // list.
            workspace.locateRequest = LocateRequest(target: .approval(route.id),
                                                    revision: route.revision)
        case .privilege:
            Task {
                if await workspace.locatePrivilegeTask(route) {
                    revealInspector(.approvals)
                } else {
                    workspace.noteAction(L("无法确认这条通知对应的原任务。请打开原服务的任务列表核对。"))
                }
            }
        case .activity:
            guard route.revision == nil || route.revision == workspace.hostRevision else {
                workspace.noteAction(L("这条通知来自上一个 daemon 实例，对应事件已无法定位。"))
                return
            }
            page = .activity
            workspace.locateRequest = LocateRequest(target: .event(route.id),
                                                    revision: route.revision)
        }
    }

    /// A management page keeps the terminal alive underneath with an always-visible header.
    private func pagePanel<Content: View>(_ content: Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { page = .terminal } label: {
                    Label(L("返回终端"), systemImage: "chevron.left").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .help(L("返回终端"))
                .accessibilityIdentifier("page-back")
                Text(page.title).font(.headline)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(NativeAppColors.chrome)
            Divider()
            content
        }
        .background(.background)
    }

    private func revealSidebarForNavigation() {
        if windowPolicy.narrow {
            navigationApprovals = false
        } else if !layout.visible(.side) {
            navigationHosts = true
        }
        overlays.revealSidebarForNavigation(layout: layout, narrow: windowPolicy.narrow)
    }

    private func toggleSidebar() {
        if navigationHosts {
            navigationHosts = false
            overlays.sidebarOverlayRequested = false
            if !layout.shown(.side) || windowPolicy.narrow { return }
        }
        if windowPolicy.narrow {
            if sidebarOverlayShown {
                overlays.sidebarOverlayRequested = false
            } else {
                revealSidebarForNavigation()
            }
            return
        }
        layout.toggle(.side)
        overlays.sidebarOverlayRequested = false
    }

    private func toggleApprovals() {
        if approvalDocked || approvalOverlayShown {
            if inspectorSection == .tasks { inspectorSection = .approvals }
            else { closeInspector() }
            return
        }
        inspectorSection = .approvals
        navigationHosts = false
        overlays.toggleApprovals(layout: layout,
                                 canDockApproval: canDockApproval,
                                 approvalOverlayShown: approvalOverlayShown,
                                 approvalDocked: approvalDocked)
    }

    private func searchHosts() {
        revealSidebarForNavigation()
        Task { @MainActor in
            await Task.yield()
            workspace.searchFocus = UUID()
        }
    }

    private func open(_ host: String, _ newTab: Bool) {
        navigationHosts = false
        overlays.sidebarOverlayRequested = false
        page = .terminal
        workspace.tabs.displayed = true
        workspace.openTerminal(for: host, newTab: newTab)
    }

    private func newTab() {
        if workspace.terminal?.isLocalShell == true ||
            (workspace.terminal == nil && workspace.remoteServiceName == nil &&
             (workspace.localTerminalSelected || (workspace.hosts.isEmpty && workspace.localTerminalUnavailable == nil))) {
            workspace.openLocalTerminal()
        } else if let current = workspace.terminal {
            guard workspace.hosts.contains(where: current.matches) else { searchHosts(); return }
            open(current.host, true)
        } else if let name = workspace.selected {
            open(name, true)
        } else {
            searchHosts()
        }
    }

    private func cycle(_ offset: Int) {
        if let tab = workspace.tabs.neighbor(offset) {
            page = .terminal
            workspace.tabs.displayed = true
            workspace.selectTab(tab)
        }
    }

    private func jump(_ index: Int) {
        let tabs = workspace.tabs.tabs
        guard tabs.indices.contains(index) else { return }
        page = .terminal
        workspace.tabs.displayed = true
        workspace.selectTab(tabs[index])
    }
}

enum SettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case generalAppearance
    case connectionSecurity
    case automationSync
    case diagnosticsAbout

    var id: String { rawValue }

    var title: String {
        switch self {
        case .generalAppearance: L("常规与外观")
        case .connectionSecurity: L("连接与安全")
        case .automationSync: L("自动化与同步")
        case .diagnosticsAbout: L("诊断与关于")
        }
    }

    var sections: [SettingsSection] {
        switch self {
        case .generalAppearance: [.lifecycle, .appearance, .terminalRules, .notifications]
        case .connectionSecurity: [.connection, .security, .review, .keys, .groups, .proxies, .trust]
        case .automationSync: [.snippets, .integrations, .configSync, .recordings, .netcatty]
        case .diagnosticsAbout: [.diagnostics, .maintenance, .about]
        }
    }
}

struct SettingsView: View {
    let workspace: Workspace
    var preferences: LifecyclePreferences = LifecyclePreferences()
    /// Presents the Netcatty sheet from the import section.
    @State private var netcattyOpen = false
    @State private var search = ""
    @State private var location: SettingsLocation?
    @State private var configSection: ConfigSyncSettingsView.Section = .snapshots
    @State private var algorithmsExpanded = false
    @State private var approvalPreviewInput = ApprovalPolicyPreviewInput()
    @State private var searchSelection = SettingsSearchSelection()
    @State private var searchFocus = SettingsSearchFocus()
    @State private var searchResultUnavailable = false

    private var searchResults: [SettingsSearchResult] {
        let sections = SettingsGroup.allCases.flatMap(\.sections)
            .filter { Self.isSectionAvailable($0, for: workspace) }
        return SettingsSearchResult.matches(search, in: sections, targetAvailable: isTargetAvailable) { section in
            [Self.meta(for: section, language: .zhHans).title, Self.meta(for: section, language: .en).title]
        }
    }

    private func isTargetAvailable(_ target: SettingsSearchTarget) -> Bool {
        guard let capability = target.requiredCapability else { return true }
        if capability == .webdavSync { return workspace.webdav.supportsWebDAV }
        return workspace.supports(capability)
    }

    private func updateSearch(_ query: String) {
        search = query
        searchSelection.reconcile(with: searchResults)
        searchResultUnavailable = false
    }

    private func handleSearchKey(_ key: SettingsSearchKey) {
        switch key {
        case .focus: break
        case .move(let offset):
            searchResultUnavailable = false
            searchSelection.move(offset, in: searchResults)
        case .open:
            openSearchResult()
        case .escape:
            if search.isEmpty { searchFocus.leave(restore: true) }
            else { updateSearch("") }
        }
    }

    private func openSearchResult(_ requestedID: SettingsSearchResult.ID? = nil) {
        let results = searchResults
        guard let result = searchSelection.selected(in: results, requestedID: requestedID) else {
            if requestedID != nil || searchSelection.id != nil { searchResultUnavailable = true }
            searchSelection.reconcile(with: results)
            return
        }
        navigate(to: result.section, target: result.target)
    }

    private func navigate(to section: SettingsSection, target: SettingsSearchTarget? = nil) {
        guard Self.isSectionAvailable(section, for: workspace) else { return }
        if target == .webdav { configSection = .webdav }
        if target == .algorithms { algorithmsExpanded = true }
        location = target.map { SettingsLocation(target: $0) }
        workspace.settingsSection = section
        updateSearch("")
        searchFocus.leave()
    }

    private var selection: Binding<SettingsSection?> {
        Binding(get: { workspace.settingsSection },
                set: { if let next = $0, next != workspace.settingsSection { navigate(to: next) } })
    }

    static func isSectionAvailable(_ section: SettingsSection, for workspace: Workspace) -> Bool {
        switch section {
        case .lifecycle, .appearance, .diagnostics, .maintenance, .snippets, .about, .notifications:
            return true
        case .configSync, .recordings, .connection, .security, .terminalRules:
            return workspace.available
        case .review:
            return true
        case .integrations:
            return workspace.supports(.mcp) || workspace.supports(.cliPath) || workspace.supports(.skills)
        case .keys:
            return workspace.canManageKeys
        case .groups:
            return workspace.canWriteGroups
        case .proxies:
            return workspace.canWriteProxies
        case .trust:
            return workspace.canImportTrust || workspace.canForgetSystemTrust
        case .netcatty:
            return workspace.canImportNetcatty
        }
    }

    static func meta(for section: SettingsSection, language: ResolvedLanguage? = nil) -> (title: String, icon: String) {
        func label(_ value: LocalizedStringValue) -> String {
            if let language { return Localization.shared.render(value, language: language) }
            return L(value)
        }
        return switch section {
        case .lifecycle: (label("窗口与后台"), "macwindow")
        case .appearance: (label("外观"), "paintpalette")
        case .terminalRules: (label("终端"), "terminal")
        case .notifications: (label("通知"), "bell.badge")
        case .connection: (label("连接"), "lock.rotation")
        case .security: (label("安全"), "shield.lefthalf.filled")
        case .review: (label("审阅"), "checkmark.shield")
        case .keys: (label("SSH 密钥"), "key")
        case .groups: (label("主机分组"), "folder")
        case .proxies: (label("代理"), "network")
        case .trust: (label("SSH 信任"), "checkmark.shield")
        case .snippets: (label("命令片段"), "text.append")
        case .integrations: (label("Agent 集成"), "puzzlepiece.extension")
        case .configSync: (label("同步与配置"), "arrow.triangle.2.circlepath")
        case .recordings: (label("录制"), "record.circle")
        case .netcatty: (label("导入"), "square.and.arrow.down.on.square")
        case .diagnostics: (label("诊断"), "info.circle")
        case .maintenance: (label("维护"), "wrench.and.screwdriver")
        case .about: (label("关于与帮助"), "questionmark.circle")
        }
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    SettingsSearchField(label: L("搜索设置"), query: search, focus: searchFocus,
                                        updateQuery: updateSearch, onKey: handleSearchKey)
                        .fixedSize(horizontal: false, vertical: true)
                    if !search.isEmpty {
                        Button { updateSearch("") } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(L("清除设置搜索"))
                            .accessibilityIdentifier("settings-search-clear")
                    }
                }
                .padding(7)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10)
                .padding(.top, 8)
                if searchResultUnavailable {
                    Text(L("此设置已不可用。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings-search-unavailable")
                }
                sidebarList
            }
            .nativeSidebarTheme()
            .navigationSplitViewColumnWidth(min: 185, ideal: 205, max: 240)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-sidebar")
        } detail: {
            detailView(for: workspace.settingsSection)
                .environment(\.settingsToolbarSection, workspace.settingsSection)
                .environment(\.settingsLocation,
                              location?.target.section == workspace.settingsSection ? location : nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar { SettingsWindowToolbar(workspace: workspace) }
        }
        .frame(minWidth: 780, minHeight: 640)
        .background(SettingsWindowChrome())
        .sheet(isPresented: $netcattyOpen) {
            NetcattyImportSheet(workspace: workspace, revision: workspace.hostRevision)
        }
        .task(id: workspace.hostRevision) { validateSelection() }
        .onChange(of: workspace.available) { _, _ in validateSelection() }
        .onChange(of: workspace.hostCapabilities) { _, _ in validateSelection() }
        .onChange(of: searchResults) { _, results in searchSelection.reconcile(with: results) }
        .onChange(of: workspace.settingsSection) { _, section in
            if location?.target.section != section { location = nil }
        }
    }

    @ViewBuilder private var sidebarList: some View {
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            List(selection: selection) {
                ForEach(SettingsGroup.allCases) { group in
                    let items = group.sections.filter { Self.isSectionAvailable($0, for: workspace) }
                    if !items.isEmpty {
                        Section(group.title) {
                            ForEach(items) { section in
                                let info = Self.meta(for: section)
                                Label(info.title, systemImage: info.icon)
                                    .tag(section)
                                    .accessibilityIdentifier("settings-nav-\(section.rawValue)")
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(NativeAppColors.palette == nil ? .automatic : .hidden)
        } else {
            let results = searchResults
            let selectedID = searchSelection.id
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        if results.isEmpty {
                            Text(L("没有匹配的设置"))
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("settings-search-empty")
                        }
                        ForEach(results) { result in
                            let info = Self.meta(for: result.section)
                            let selected = selectedID == result.id
                            Button { openSearchResult(result.id) } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(result.target?.title ?? info.title)
                                        if result.target != nil {
                                            Text(info.title).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: {
                                    Image(systemName: info.icon)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(5)
                                .background {
                                    if selected {
                                        RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.17))
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("settings-search-result-\(result.id)")
                            .id(result.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { reader.scrollTo(id) }
                }
                .onChange(of: results) { _, _ in
                    if let selectedID { reader.scrollTo(selectedID) }
                }
            }
        }
    }

    @ViewBuilder private func detailView(for section: SettingsSection) -> some View {
        switch section {
        case .lifecycle:
            LifecycleSettingsView(preferences: preferences)
        case .appearance:
            AppearanceSettingsView(workspace: workspace)
        case .diagnostics:
            DiagnosticsSettingsView(workspace: workspace)
        case .maintenance:
            LocalMaintenanceView()
        case .snippets:
            SnippetsSettingsView(workspace: workspace)
        case .configSync:
            ConfigSyncSettingsView(workspace: workspace, selection: $configSection)
        case .recordings:
            RecordingSettingsView(workspace: workspace)
                .relatedNavigation(.recordings, workspace: workspace)
        case .connection:
            connectionSettings
        case .security:
            SecuritySettingsView(workspace: workspace)
        case .notifications:
            NotificationWebhookSettingsView(workspace: workspace, includesSystemNotifications: true)
        case .terminalRules:
            VStack(spacing: 0) {
                HStack {
                    settingLink(.terminalFont, identifier: "terminal-settings-font")
                    settingLink(.terminalPalette, identifier: "terminal-settings-palette")
                    Spacer()
                }
                .padding(12)
                Divider()
                TerminalRulesSettingsView(workspace: workspace)
            }
        case .review:
            ApprovalReviewSettingsView(workspace: workspace, previewInput: approvalPreviewInput)
        case .integrations:
            AgentIntegrationSettingsView(workspace: workspace)
        case .keys:
            ManagedKeysView(workspace: workspace)
                .relatedNavigation(.keys, workspace: workspace)
        case .groups:
            ConnectionSettingsView(workspace: workspace, isProxy: false, revision: workspace.hostRevision)
                .id("groups-\(workspace.hostRevision?.uuidString ?? "")")
        case .proxies:
            ConnectionSettingsView(workspace: workspace, isProxy: true, revision: workspace.hostRevision)
                .id("proxies-\(workspace.hostRevision?.uuidString ?? "")")
                .relatedNavigation(.proxies, workspace: workspace)
        case .trust:
            TrustSettingsView(workspace: workspace, revision: workspace.hostRevision)
                .id("trust-\(workspace.hostRevision?.uuidString ?? "")")
        case .about:
            HelpAboutView(workspace: workspace)
        case .netcatty:
            Form {
                Section {
                    Text(L("从 Netcatty 的备份文件导入主机、分组、密钥、命令片段与跳板关系。备份由本地服务解密，先预览，确认后才写入。"))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L("选择 Netcatty 备份…")) { netcattyOpen = true }
                        .accessibilityIdentifier("settings-netcatty-open")
                    Text(L("已存在的主机、密钥和片段不会覆盖。转发规则不会自动创建，导入结果里会列出需要重建的命令。"))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let message = workspace.actionError {
                    Text(message).font(.caption).foregroundStyle(.red)
                }
            }
            .padding(20)
        }
    }

    private var connectionSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if workspace.canWriteProxies {
                    settingLink(.proxies, identifier: "connection-settings-proxies")
                }
                if Self.isSectionAvailable(.trust, for: workspace) {
                    Button(Self.meta(for: .trust).title) { navigate(to: .trust) }
                        .accessibilityIdentifier("connection-settings-trust")
                }
                if workspace.canManageKeys {
                    Button(Self.meta(for: .keys).title) { navigate(to: .keys) }
                        .accessibilityIdentifier("connection-settings-keys")
                }
            }
            // A flexible scroll view inside DisclosureGroup can make the
            // entire settings split view overflow while expanding on macOS.
            Button {
                algorithmsExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: algorithmsExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 12)
                    Text(L("高级：SSH 算法"))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(algorithmsExpanded ? L("已展开") : L("已收起"))
            .accessibilityIdentifier("connection-settings-advanced")
            .settingsAnchor(.algorithms)
            if algorithmsExpanded {
                ConnectionAlgorithmSettingsView(workspace: workspace)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func settingLink(_ target: SettingsSearchTarget, identifier: String) -> some View {
        Button(target.title) { navigate(to: target.section, target: target) }
            .accessibilityIdentifier(identifier)
    }

    /// A requested section may not exist for the connected daemon (for example
    /// 生成密钥 on a daemon without `keys.manage`). Fall back to 诊断 instead
    /// of showing a blank settings window.
    private func validateSelection() {
        let section = workspace.settingsSection
        if !Self.isSectionAvailable(section, for: workspace) && section != .diagnostics {
            workspace.settingsSection = .diagnostics
        }
    }
}

private extension Optional {
    func map(_ transform: (Wrapped) -> Void) { if let self { transform(self) } }
}
