import AppKit
import SwiftUI

@main
struct Agent2SSHNativeApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var app

    var body: some Scene {
        Window("Agent2SSH Native", id: "main") {
            MainWindow(workspace: app.workspace)
                .frame(minWidth: 950, minHeight: 500)
                .background(WindowCloseHook(workspace: app.workspace))
                .task { app.workspace.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    app.workspace.refresh()
                }
        }
        .defaultSize(width: 1_190, height: 680)
        .windowStyle(.hiddenTitleBar)
        .commands { ConsoleCommands() }
        Settings { SettingsView(workspace: app.workspace) }
    }
}

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    let workspace = Workspace()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Bind the notification centre's delegate before anything can post. The
        // notifier stays off — this only makes the delegate reachable, so a tap
        // on a banner is delivered to this app instead of being dropped.
        workspace.notifier.attach()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { workspace.stop() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard TerminalClosePrompt.confirm(workspace.tabs.live, quitting: true) else { return .terminateCancel }
        workspace.tabs.endAll()
        return .terminateNow
    }
}

struct MainWindow: View {
    let workspace: Workspace
    /// Injected by the render harness so a test never writes the real
    /// preference domain. The app itself uses the shared instance.
    var injectedLayout: LayoutPreferences?
    @State private var layout = LayoutPreferences.shared
    @State private var page = ConsolePage.terminal
    @State private var hostAction: HostAction?
    @State private var paletteOpen = false
    @State private var autoOpened = false
    @State private var gateMenu = false
    @State private var gateReason = ""
    @State private var windowWidth: CGFloat = 1190
    /// A width-driven fold, never written back to preferences.
    @State private var narrowOverride = false
    /// True once the user explicitly asks for the sidebar while the window is
    /// too narrow to dock it. The sidebar then appears as an overlay, which is
    /// what the spec calls for: a narrow window never docks it, but the user's
    /// own request must still be honoured.
    @State private var sidebarOverlayRequested = false
    /// Closing an approval overlay is not the same act as switching the
    /// approval preference off, so it is remembered separately and only for
    /// this width.
    @State private var overlayDismissed = false
    @State private var peek = PeekController()
    @State private var auditPrefill: AuditPrefill?
    /// The live sidebar width during a drag. `nil` means "use the stored
    /// width"; the value is only written to the store on drop.
    @GestureState private var sidebarDrag: Double?

    private var promptPollingRevision: UUID? {
        guard workspace.credentials.supported, page == .credentials || workspace.authenticating else { return nil }
        return workspace.credentials.revision
    }

    private var density: LayoutDensity { layout.mode.density }

    private var windowPolicy: LayoutWindowPolicy { LayoutWindowPolicy(width: windowWidth) }

    /// Every pane id that currently exists. Used to prune per-pane header
    /// exceptions when a pane is destroyed.
    private var paneIdentities: [UUID] { workspace.tabs.sessions.map(\.id) }

    /// The sidebar is shown when the preference says so, unless the window is
    /// too narrow for a docked sidebar. The override is a rendering decision.
    private var sidebarVisible: Bool {
        windowPolicy.sidebarVisible(preference: layout.visible(.side))
    }

    /// At a narrow width the sidebar can only be an overlay, and only because
    /// the user asked for it — never because a new approval arrived.
    private var sidebarOverlayShown: Bool {
        windowPolicy.narrow && layout.visible(.side) && sidebarOverlayRequested
    }

    /// The approval panel takes a grid column only when there is room for both
    /// it and a readable terminal.
    private var approvalDocked: Bool {
        windowPolicy.approvalDocked(preference: layout.visible(.review), sidebarDocked: sidebarVisible)
    }

    /// Too narrow to dock: the user's open approval preference becomes an
    /// overlay over the main area instead of squeezing it. Only an explicit
    /// open puts it on screen.
    private var approvalOverlayShown: Bool {
        windowPolicy.approvalOverlay(preference: layout.visible(.review), sidebarDocked: sidebarVisible)
            && !overlayDismissed
    }

    var body: some View {
        chrome
            .background(sizeReader)
            .onAppear { if let injectedLayout { layout = injectedLayout } }
            .focusedSceneValue(\.consoleActions, actions)
            .overlay(alignment: .top) {
                // While a confirmed broadcast waits for approval the sheet is
                // dismissed so this window (and its approval sidebar) stays
                // usable; the compact banner re-opens the progress/result.
                BroadcastStatusBanner(workspace: workspace, model: workspace.broadcast)
                    .padding(.top, 52)
            }
        .sheet(item: $hostAction) { item in
            switch item {
            case .create: HostEditor(workspace: workspace, original: nil)
            case let .edit(host): HostEditor(workspace: workspace, original: host)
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
        // One confirmation for every snippet entry point. The toolbar menu and
        // the macOS menu bar both park a plan in `pendingSnippet`, so the
        // multi-line preview cannot exist on one route and not the other — the
        // drift this replaced.
        .confirmationDialog("插入多行片段「\(workspace.pendingSnippet?.snippet.name ?? "")」？",
                            isPresented: Binding(get: { workspace.pendingSnippet != nil },
                                                 set: { if !$0 { workspace.cancelSnippet() } }),
                            presenting: workspace.pendingSnippet) { plan in
            Button("插入") {
                workspace.confirmSnippet(plan, pageDisplayed: page == .terminal)
            }
            Button("取消", role: .cancel) { workspace.cancelSnippet() }
        } message: { plan in
            Text(plan.previewText)
        }
        // The execution workbench's draft is not replaced behind the user's
        // back. A prefill that would discard an unsent command asks first, and
        // cancelling leaves both the command and the target exactly as they were.
        .confirmationDialog(
            "用这条命令替换未提交的草稿？",
            isPresented: Binding(get: { workspace.execution.model?.pendingPrefill?.needsConfirmation == true },
                                 set: { if !$0 { workspace.execution.model?.cancelPrefill() } }),
            presenting: workspace.execution.model?.pendingPrefill) { prefill in
            Button("替换草稿") { workspace.execution.model?.applyPrefill(prefill) }
            Button("保留原草稿", role: .cancel) { workspace.execution.model?.cancelPrefill() }
        } message: { prefill in
            // The target is named in full, including when it could not be
            // mapped: "a local command on poc" is exactly the confusion this
            // dialog exists to prevent, so the two halves are never summarised
            // into one line.
            Text(Self.prefillMessage(prefill,
                                     current: workspace.execution.model?.singleTarget))
        }
        .onChange(of: workspace.hostRevision) { _, _ in hostAction = nil }
        // A per-pane header exception belongs to that pane's lifetime. Pruning
        // from the live pane set covers every path that destroys a pane —
        // closing one pane, closing a whole tab, or ending everything on quit —
        // so a stale id can never survive into the next pane that happens to
        // reuse the slot.
        .onChange(of: paneIdentities, initial: true) { _, ids in
            layout.prunePaneHeaders(keeping: Set(ids))
        }
        .onChange(of: workspace.approvals.map(\.id), initial: true) { previous, pending in
            // A new request only updates the count. It never takes the first
            // responder, and it never writes the user's review preference.
            guard !pending.isEmpty, !Set(pending).isSubset(of: previous) else { return }
            // A docked panel may open itself when there is room for it. An
            // overlay never covers the terminal on its own: that would hide
            // the very command the request is about.
            autoOpened = !approvalDocked
                && windowPolicy.width >= LayoutWindowPolicy.approvalDockAlone
        }
        .onChange(of: workspace.approvals.isEmpty) { _, empty in
            if empty { autoOpened = false }
        }
        // A tapped notification is navigation and nothing else. The route is
        // consumed once, and the record it names is re-read from the *current*
        // daemon instance before the window points at it: a banner from a
        // previous instance names an id that now belongs to something else.
        .onChange(of: workspace.notifier.pendingRoute, initial: true) { _, route in
            guard let route else { return }
            _ = workspace.notifier.takeRoute()
            locate(route)
        }
        .task(id: promptPollingRevision) {
            if promptPollingRevision != nil { await workspace.credentials.pollPrompts() }
        }
        .onChange(of: page) { _, current in
            workspace.tabs.displayed = current == .terminal
            if current == .terminal { workspace.terminal?.focus() }
        }
        .onChange(of: layout.mode) { _, _ in
            // A mode change must not recreate sessions or move the caret into
            // another pane; it only re-lays out the chrome.
            workspace.tabs.displayed = page == .terminal
        }
    }

    private var chrome: some View {
        VStack(spacing: 0) {
            TopChrome(workspace: workspace, layout: layout, page: $page, paletteOpen: $paletteOpen,
                      toggleSidebar: toggleSidebar, toggleApprovals: toggleApprovals,
                      leaveFocus: leaveFocus, resumeExecution: resumeExecution)
            content
            FootChrome(workspace: workspace, layout: layout, retry: retry,
                       openTerminal: returnToTerminal, locate: locate)
        }
        .overlay(alignment: .topLeading) { peeks }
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
        layout.set(region, shown: true)
        peek.hide()
        // Pinning is an explicit user decision, so it also clears the
        // width-driven fold — otherwise the preference flips to shown while the
        // window still hides it, and "固定" would appear to do nothing.
        if region == .side {
            narrowOverride = false
            sidebarOverlayRequested = windowPolicy.narrow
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
                    updateNarrow()
                }
                .onChange(of: proxy.size.width) { _, width in
                    windowWidth = width
                    updateNarrow()
                }
        }
    }

    private var actions: ConsoleActions {
        ConsoleActions(
            search: searchHosts, newTab: newTab, cycle: cycle, jump: jump,
            toggleSidebar: toggleSidebar, toggleApprovals: toggleApprovals,
            split: { workspace.splitTerminal($0) }, canSplit: { workspace.canSplit($0) },
            cyclePane: { workspace.selectPane($0) },
            paneCount: page == .terminal ? workspace.tabs.currentTab?.sessions.count ?? 0 : 0,
            count: workspace.tabs.tabs.count,
            setMode: { layout.select($0) }, leaveFocus: leaveFocus,
            togglePalette: { paletteOpen.toggle() }, mode: layout.mode
            , showTunnels: { page = .activity },
            newTunnel: {
                workspace.openTunnelEditor = TunnelEditorDraft(
                    host: workspace.selected ?? workspace.hosts.first?.name ?? "")
            },
            snippetNames: workspace.snippets.snippets.map(\.name),
            insertSnippet: { name in
                guard let snippet = workspace.snippets.snippets.first(where: { $0.name == name })
                else { return }
                // The same call the toolbar makes. The window supplies the page
                // because the menu bar cannot know it; the preview, the target
                // re-check and the outcome all happen inside the workspace, so
                // this entry cannot drift from the toolbar's.
                workspace.insertSnippet(snippet, from: .systemMenu, pageDisplayed: page == .terminal)
            },
            showSnippets: {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            },
            openExecution: { workspace.execution.launch() },
            openPlaybooks: { workspace.playbooks.launch() },
            openBroadcast: { workspace.openBroadcast() },
            canBroadcast: workspace.broadcastCandidates().count >= 2
        )
    }

    private func leaveFocus() {
        layout.leaveFocus()
        workspace.terminal?.focus()
    }

    private func retry() { workspace.retry() }

    private func resumeExecution() { workspace.setGate(paused: false, reason: nil) }

    private func returnToTerminal() {
        page = .terminal
        if let session = workspace.terminal { workspace.selectTerminal(session) }
    }

    /// Returns to the exact pane that started a transfer. The pane object is
    /// the identity: a closed pane reports why instead of opening a new
    /// session under the same alias.
    private func locate(_ session: TerminalSession) {
        page = .terminal
        workspace.tabs.displayed = true
        guard workspace.tabs.containing(session) != nil else {
            workspace.noteAction("发起这次传输的窗格已关闭，任务结果保留在原连接上。")
            return
        }
        workspace.selectTerminal(session)
    }

    @ViewBuilder private var content: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                HostSidebar(workspace: workspace, action: $hostAction, open: open, layout: layout,
                            compact: density == .compact)
                    // A fixed width, not `idealWidth`: the drag writes this
                    // value on drop, so the layout must not also be trying to
                    // pull it back to a stored ideal on every frame.
                    .frame(width: sidebarDrag ?? layout.profile.width)
                    .frame(minWidth: LayoutLimits.sidebarWidth.lowerBound,
                           maxWidth: LayoutLimits.sidebarWidth.upperBound)
                sidebarDivider
            }
            main
            if approvalDocked {
                ApprovalPanel(workspace: workspace, layout: layout, openAudit: openAudit)
                    .frame(minWidth: 260, idealWidth: 320, maxWidth: 380)
            }
        }
        .overlay(alignment: .leading) {
            if sidebarOverlayShown {
                sidebarOverlay
            }
        }
    }

    /// The narrow-window sidebar. It floats over the main area instead of
    /// squeezing the terminal, and closing it is an overlay decision: the
    /// `side` preference keeps whatever the user last chose.
    private var sidebarOverlay: some View {
        HostSidebar(workspace: workspace, action: $hostAction, open: open, layout: layout,
                    compact: density == .compact)
            .frame(width: max(240, min(320, layout.profile.width)))
            .frame(maxHeight: .infinity)
            .background(.bar)
            .overlay(alignment: .trailing) { Divider() }
            .shadow(radius: 12, x: 4)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sidebar-overlay")
            .overlay(alignment: .topTrailing) {
                Button {
                    sidebarOverlayRequested = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(6)
                .help("收起主机浮层（不改变侧栏设置）")
                .accessibilityLabel("收起主机浮层")
                .accessibilityIdentifier("close-sidebar-overlay")
            }
    }

    /// The sidebar's edge. The drag is previewed locally and only committed on
    /// drop, matching the file drawer: a live resize must never reach the
    /// preference store frame by frame.
    private var sidebarDivider: some View {
        Rectangle().fill(.quaternary)
            .frame(width: 5)
            .contentShape(Rectangle())
            .overlay { Capsule().fill(.secondary).frame(width: 2, height: 24) }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($sidebarDrag) { value, drag, _ in
                    drag = SidebarResize.width(base: layout.profile.width, translation: value.translation.width)
                }
                .onEnded { value in
                    layout.setWidth(SidebarResize.width(base: layout.profile.width,
                                                        translation: value.translation.width))
                })
            .help("拖动调整主机侧栏宽度")
            .accessibilityElement()
            .accessibilityLabel("主机侧栏宽度")
            .accessibilityIdentifier("sidebar-divider")
            .accessibilityValue("\(Int(layout.profile.width)) pt")
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 16.0 : -16.0
                layout.setWidth(layout.profile.width + step)
            }
    }

    /// The main area plus, when the window is too narrow to dock them, the
    /// approval overlay on top of it.
    private var main: some View {
        ZStack(alignment: .topTrailing) {
            ZStack {
                TerminalPage(workspace: workspace, layout: layout, action: $hostAction, open: open,
                             search: searchHosts, newTab: newTab)
                    .opacity(page == .terminal ? 1 : 0)
                    .allowsHitTesting(page == .terminal)
                    .accessibilityHidden(page != .terminal)
                switch page {
                case .terminal: EmptyView()
                case .activity: pagePanel(ActivityView(review: workspace.review,
                                                       online: workspace.eventStreamOnline,
                                                       layout: layout, workspace: workspace), .activity)
                case .audit: pagePanel(AuditView(workspace: workspace, layout: layout,
                                                 prefill: auditPrefill,
                                                 consumePrefill: { auditPrefill = nil },
                                                 goToTerminal: returnToTerminal), .audit)
                case .credentials: pagePanel(CredentialsView(workspace: workspace, layout: layout), .creds)
                }
            }
            .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            if approvalOverlayShown || (autoOpened && !approvalDocked) {
                approvalOverlay
            }
        }
    }

    /// The narrow-window approval surface. It floats over the main area instead
    /// of taking a column, so the terminal keeps its readable width; closing it
    /// is an overlay decision and does not rewrite the `review` preference.
    private var approvalOverlay: some View {
        ApprovalPanel(workspace: workspace, layout: layout, openAudit: openAudit)
            .frame(width: min(340, max(260, windowWidth * 0.42)))
            .frame(maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .leading) { Divider() }
            .shadow(radius: 12, x: -4)
            // A container, so the panel's own id does not replace the ids of
            // the approval cards and controls inside it.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("approval-overlay")
            .overlay(alignment: .topLeading) {
                Button {
                    // Overlay only: the preference stays as the user left it.
                    autoOpened = false
                    overlayDismissed = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .padding(6)
                .help("收起审批浮层（不改变审批栏设置）")
                .accessibilityLabel("收起审批浮层")
                .accessibilityIdentifier("close-approval-overlay")
            }
    }

    private func openAudit(_ host: String, _ source: String?) {
        auditPrefill = AuditPrefill(host: host, source: source)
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
            return "这条记录无法确定执行目标：\n\(refusal)\n\n草稿和目标都会保持不变，也不会执行任何命令。"
        }
        var lines = ["新命令：", prefill.command, ""]
        lines.append("执行目标：\(prefill.target?.title ?? "需要重新选择")")
        if let current, let target = prefill.target, current != target {
            lines.append("（当前目标是「\(current.title)」，确认后才会切换）")
        }
        lines.append("")
        lines.append("原草稿会保留到这次确认之前，取消不会改变任何内容，也不会执行任何命令。")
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
                workspace.noteAction("这条通知来自上一个 daemon 实例，对应审批已无法确认。请刷新待办后重试。")
                return
            }
            // Pending *or* already decided: a decided request is still a real
            // record the user may want to look at, and the panel can show it under
            // its history. Only a request the client no longer holds at all is
            // "gone".
            let known = workspace.approvals.contains { $0.id == route.id }
                || workspace.review.resolved.contains { $0.id == route.id }
            guard known else {
                workspace.noteAction("这条通知对应的审批已不在待办中（可能已被处理或过期）。")
                return
            }
            // The approval sidebar is the only place a request can be shown, so
            // opening it is the whole navigation. It is a display decision for
            // this width, never a preference write.
            if approvalDocked {
                layout.set(.review, shown: true)
                overlayDismissed = false
            } else {
                overlayDismissed = false
                autoOpened = true
            }
            // Opening the panel is not locating. The request id goes with it, so
            // the panel can lift a filter, open the history disclosure and scroll
            // to the card — without this the tap only ever showed the top of the
            // list.
            workspace.locateRequest = LocateRequest(target: .approval(route.id),
                                                    revision: route.revision)
        case .activity:
            guard route.revision == nil || route.revision == workspace.hostRevision else {
                workspace.noteAction("这条通知来自上一个 daemon 实例，对应事件已无法定位。")
                return
            }
            page = .activity
            workspace.locateRequest = LocateRequest(target: .event(route.id),
                                                    revision: route.revision)
        }
    }

    /// A management page keeps the terminal alive underneath; the page toolbar
    /// is the region that folds, so the page title and content stay reachable.
    private func pagePanel<Content: View>(_ content: Content, _ region: LayoutRegion) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { page = .terminal } label: {
                    Label("返回终端", systemImage: "chevron.left").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .help("返回终端")
                .accessibilityIdentifier("page-back")
                Text(page.title).font(.headline)
                Spacer()
                RegionFoldButton(region: region, shown: layout.shown(region)) {
                    layout.set(region, shown: !layout.shown(region))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.bar)
            Divider()
            content
        }
        .background(.background)
    }

    private func updateNarrow() {
        // The window's own minimum is 950 pt, so a threshold at or below that
        // could never fire and the sidebar would squeeze the terminal at every
        // reachable size. Fold for display once the main area would drop below
        // roughly 600 pt with the sidebar docked; the preference is untouched.
        narrowOverride = windowWidth < 1_010
    }

    private func toggleSidebar() {
        layout.toggle(.side)
        // An explicit click is honoured even at a narrow width: the sidebar
        // opens as an overlay rather than squeezing the terminal.
        if layout.shown(.side) {
            narrowOverride = false
            sidebarOverlayRequested = windowPolicy.narrow
        } else {
            sidebarOverlayRequested = false
        }
    }

    private func toggleApprovals() {
        autoOpened = false
        layout.toggle(.review)
    }

    private func searchHosts() {
        if !layout.shown(.side) { layout.set(.side, shown: true) }
        narrowOverride = false
        Task { @MainActor in
            await Task.yield()
            workspace.searchFocus = UUID()
        }
    }

    private func open(_ host: String, _ newTab: Bool) {
        page = .terminal
        workspace.tabs.displayed = true
        workspace.openTerminal(for: host, newTab: newTab)
    }

    private func newTab() {
        if let current = workspace.terminal {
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

struct SettingsView: View {
    let workspace: Workspace
    /// Presents the Netcatty sheet from the import tab.
    @State private var netcattyOpen = false
    /// Mirrors the notifier's switch so the toggle has a binding, and so a
    /// refused permission snaps back instead of looking enabled.
    @State private var notificationsOn = false

    private var needsManagementUpdate: Bool {
        workspace.available && ![
            workspace.canWriteHosts, workspace.canImportHosts, workspace.canCheckFingerprint,
            workspace.canManageKeys, workspace.canCachePassphrase, workspace.canWriteGroups,
            workspace.canWriteProxies, workspace.canDeleteKeys, workspace.canImportTrust,
            workspace.canForgetSystemTrust, workspace.credentials.supported,
            workspace.credentials.canChangePassword,
        ].allSatisfy { $0 }
    }

    var body: some View {
        TabView {
            Form {
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                LabeledContent("本地 daemon", value: workspace.status)
                notificationSettings
                if needsManagementUpdate {
                    Label("使用缺少的管理功能前，请手动更新 daemon。重启 daemon 会中断活动终端、保持连接和转发，待审批请求也需先处理。",
                          systemImage: "info.circle")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("daemon-upgrade-guidance")
                }
                if let settings = try? DaemonSettings() {
                    LabeledContent("服务地址", value: settings.address)
                    LabeledContent("配置目录", value: settings.directory.path)
                }
            }
            .textSelection(.enabled)
            .padding(20)
            .tabItem { Label("诊断", systemImage: "info.circle") }
            SnippetsSettingsView(workspace: workspace)
                .tabItem { Label("命令片段", systemImage: "text.append") }
            // The second entry for the approval posture. It reads and writes the
            // same `workspace.approvalMode` the sidebar does, so the two cannot
            // disagree; only one of them is ever on screen at a time.
            if workspace.supports(.approvalMode) {
                ReviewSettingsView(workspace: workspace)
                    .tabItem { Label("审阅", systemImage: "checkmark.shield") }
            }
            // One tab for all three integration surfaces. It appears when the
            // daemon advertises any of them; each section then reports its own
            // capability, so a daemon missing one does not hide the others.
            if workspace.supports(.mcp) || workspace.supports(.cliPath)
                || workspace.supports(.skills) {
                AgentIntegrationSettingsView(workspace: workspace)
                    .tabItem { Label("Agent 集成", systemImage: "puzzlepiece.extension") }
            }
            if workspace.canManageKeys {
                ManagedKeysView(workspace: workspace)
                    .tabItem { Label("SSH 密钥", systemImage: "key") }
            }
            if workspace.canWriteGroups {
                ConnectionSettingsView(workspace: workspace, isProxy: false, revision: workspace.hostRevision)
                    .id("groups-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("主机分组", systemImage: "folder") }
            }
            if workspace.canWriteProxies {
                ConnectionSettingsView(workspace: workspace, isProxy: true, revision: workspace.hostRevision)
                    .id("proxies-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("代理", systemImage: "network") }
            }
            if workspace.canImportTrust || workspace.canForgetSystemTrust {
                TrustSettingsView(workspace: workspace, revision: workspace.hostRevision)
                    .id("trust-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("SSH 信任", systemImage: "checkmark.shield") }
            }
            // Only when this daemon declares `netcatty.import`. An old daemon
            // keeps the OpenSSH import above and simply does not gain this tab.
            if workspace.canImportNetcatty {
                Form {
                    Section {
                        Text("从 Netcatty 的备份文件导入主机、分组、密钥、命令片段与跳板关系。备份由本地服务解密，先预览，确认后才写入。")
                            .fixedSize(horizontal: false, vertical: true)
                        Button("选择 Netcatty 备份…") { netcattyOpen = true }
                            .accessibilityIdentifier("settings-netcatty-open")
                        Text("已存在的主机、密钥和片段不会覆盖。转发规则不会自动创建，导入结果里会列出需要重建的命令。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let message = workspace.actionError {
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(20)
                .sheet(isPresented: $netcattyOpen) {
                    NetcattyImportSheet(workspace: workspace, revision: workspace.hostRevision)
                }
                .tabItem { Label("导入", systemImage: "square.and.arrow.down.on.square") }
            }
        }
        .frame(width: 590, height: workspace.canManageKeys || workspace.canWriteGroups || workspace.canWriteProxies
               || workspace.canImportTrust || workspace.canForgetSystemTrust
               || workspace.canImportNetcatty ? 475 : 240)
    }

    /// The only place notifications are turned on.
    ///
    /// Off by default, and the system prompt is only reached from this switch —
    /// launching the app never asks. A refusal is explained here and the switch
    /// stays off, because the system will not prompt twice: the user has to
    /// allow it in System Settings and then come back.
    @ViewBuilder private var notificationSettings: some View {
        Section {
            Toggle("用 macOS 通知提示新的审批与异常", isOn: $notificationsOn)
                .accessibilityIdentifier("settings-notifications-toggle")
                .onChange(of: notificationsOn) { _, on in
                    guard on != workspace.notifier.enabled else { return }
                    Task {
                        await workspace.notifier.setEnabled(on)
                        // A refusal must not leave the switch looking on.
                        notificationsOn = workspace.notifier.enabled
                    }
                }
                .onAppear { notificationsOn = workspace.notifier.enabled }
            if let reason = workspace.notifier.refusalReason {
                Text(reason)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-notifications-refusal")
            } else {
                Text("通知只提示「有新的审批」或「出现异常」，正文不含命令或凭据，也没有批准、拒绝或执行按钮。点按只会打开对应页面，不会做出任何决定。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !workspace.notifier.isAttached {
                Text("当前会话没有可用的通知中心，无法投递系统通知；窗口内的待办与异常提示不受影响。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings-notifications-unavailable")
            }
        }
    }
}

private extension Optional {
    func map(_ transform: (Wrapped) -> Void) { if let self { transform(self) } }
}
