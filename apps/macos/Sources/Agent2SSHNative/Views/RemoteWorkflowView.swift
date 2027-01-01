import SwiftUI

struct RemoteWorkflowPicker: View {
    let local: Workspace
    var showFileButton: Bool = true
    var onPresentationChange: (Bool) -> Void = { _ in }
    var inHostSidebar = false
    @State private var presented = false

    private var workflow: RemoteWorkflowStore { local.remoteWorkflow }

    var body: some View {
        Group {
            if showFileButton {
                serviceBar
            } else if inHostSidebar {
                if workflow.hasRegisteredServices { sidebarControl }
            } else if workflow.hasRegisteredServices || workflow.error != nil {
                inlineControls
            } else {
                Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .onChange(of: workflow.hasRegisteredServices) { _, available in
            if !available { presented = false }
        }
        .onChange(of: presented) { _, open in onPresentationChange(open) }
        .onDisappear {
            if presented { onPresentationChange(false) }
        }
    }

    private var sidebarControl: some View {
        Button(action: toggleServices) {
            HStack(spacing: 6) {
                Label(L("本地服务"), systemImage: "desktopcomputer")
                    .lineLimit(1)
                    .accessibilityIdentifier("remote-workflow-service")
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .help(L("切换服务…"))
        .accessibilityLabel(L("本地服务 · 切换服务…"))
        .accessibilityIdentifier("remote-workflow-picker")
        .popover(isPresented: $presented, arrowEdge: .bottom) { serviceList }
    }

    private var inlineControls: some View {
        HStack(spacing: 4) {
            if workflow.hasRegisteredServices {
                let title = L("本地服务 · 切换服务…")
                Button(action: toggleServices) {
                    Image(systemName: "server.rack").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(title)
                .accessibilityLabel(title)
                .accessibilityIdentifier("remote-workflow-picker")
            }
            if let error = workflow.error {
                Button {
                    presented.toggle()
                } label: {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help(error)
                .accessibilityLabel(error)
                .accessibilityIdentifier("remote-workflow-error")
            }
        }
        .fixedSize()
        .popover(isPresented: $presented, arrowEdge: .bottom) { serviceList }
    }

    private var serviceBar: some View {
        HStack(spacing: 10) {
            if let alias = workflow.active?.remoteServiceName {
                Label(L("远程服务 · \(alias)"), systemImage: "server.rack")
                    .lineLimit(1).truncationMode(.middle).help(alias)
                    .accessibilityIdentifier("remote-workflow-service")
            } else if workflow.hasRegisteredServices {
                Label(L("本地服务"), systemImage: "desktopcomputer")
                    .accessibilityIdentifier("remote-workflow-service")
            }
            if workflow.hasRegisteredServices {
                Button(L("切换服务…"), action: toggleServices)
                .accessibilityIdentifier("remote-workflow-picker")
                .popover(isPresented: $presented, arrowEdge: .bottom) {
                    serviceList
                }
            }
            if workflow.active != nil {
                Button(L("返回本机")) {
                    workflow.returnToLocal(local, confirmLeaving: confirmLeaving)
                }
                .disabled(workflow.busy)
                .accessibilityIdentifier("remote-workflow-local")
            }
            Button(L("文件管理"), systemImage: "folder") {
                let selected = workflow.active ?? local
                selected.fileBrowser.open(selected)
            }
            .disabled(workflow.busy || workflow.needsReselection)
            .accessibilityIdentifier("open-independent-files")
            if let service = workflow.active, service.backgroundFileTransfers.transfer != nil {
                Button(L("后台文件传输"), systemImage: "tray.full") {
                    service.backgroundFileTransfers.show(service)
                }
                .disabled(workflow.busy || workflow.needsReselection)
                .accessibilityIdentifier("file-background-open")
            }
            if let error = workflow.error {
                Text(error).foregroundStyle(.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("remote-workflow-error")
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(NativeAppColors.chrome)
    }

    private func toggleServices() {
        presented.toggle()
        if presented { Task { await workflow.refreshRegistry() } }
    }

    private var serviceList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("远程服务")).font(.headline)
                Spacer()
                if workflow.busy { ProgressView().controlSize(.small) }
                Button(L("刷新服务"), systemImage: "arrow.clockwise") {
                    Task { await workflow.refreshRegistry() }
                }
                .disabled(workflow.busy)
                .accessibilityIdentifier("remote-workflow-refresh")
            }
            if let entries = workflow.registry?.entries {
                if entries.isEmpty {
                    Text(L("remotes.toml 中没有配置远程服务。")).foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    Button {
                        Task {
                            await workflow.select(entry, from: local, confirmLeaving: confirmLeaving)
                            if workflow.error == nil { presented = false }
                        }
                    } label: {
                        HStack {
                            Text(entry.alias).lineLimit(1).truncationMode(.middle).help(entry.alias)
                                .layoutPriority(1)
                            Spacer(minLength: 12)
                            if let origin = entry.origin {
                                Text(origin).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(origin)
                            }
                        }
                    }
                    .disabled(workflow.busy)
                    .accessibilityIdentifier("remote-workflow-select-\(entry.alias)")
                }
            }
            if let error = workflow.error {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("remote-workflow-error-detail")
            }
        }
        .padding(12)
        .frame(minWidth: 330, idealWidth: 420, maxWidth: 500)
    }

    private func confirmLeaving(_ workspace: Workspace) -> Bool {
        TerminalClosePrompt.confirm(workspace, quitting: false, closeLabel: L("切换服务"))
    }
}

struct RemoteWorkflowView: View {
    let workspace: Workspace
    let workflow: RemoteWorkflowStore
    @Bindable var layout: LayoutPreferences
    var navigationBlocked = false
    var revealWindowForNavigation: () -> Void = {}
    var notificationRoute: SystemNotifier.Route? = nil
    var consumeNotificationRoute: () -> Void = {}
    var reportNotificationIssue: (RegisteredNotificationIssue) -> Void = { _ in }
    @State private var notificationReview = ApprovalNotificationReview()
    @State private var readingNotification = false
    @State private var page: Page = .terminal
    @State private var lastActivity: Page = .dashboard
    @State private var showInspector = false
    @State private var inspectorSection = WorkbenchInspectorSection.approvals
    @State private var layoutOpen = false
    @State private var revealHosts = false
    @State private var operationDetails: OperationDetailsDestination?
    @State private var paletteForm: RemotePaletteForm?
    @State private var paletteTerminalRequest: UUID?
    @State private var auditPrefill: AuditPrefill?
    @State private var auditRelatedQuery = AuditRelatedQuery()
    @State private var binaryFiles = BinaryFileWindowCoordinator()
    @State private var orderedSFTP = OrderedSFTPBatchWindowCoordinator()
    @State private var navigatingHosts = false
    @State private var managementLocation: RemoteManagementLocation?
    @State private var viewingCredentials = false
    @State private var managementSource: NavigationModule?

    @State private var playbookRunID: UUID?
    @State private var playbookRunScope: RemotePaletteScope?
    @State private var playbookRunNavigation = UUID()
    @State private var sessionDraftActive = false

    private enum Page {
        case terminal, dashboard, activity, topology
        case tasks, playbookRuns, sessions, containers, tunnels, audit, management
    }
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            BroadcastStatusBanner(workspace: workspace, model: workspace.broadcast)
            FileDraftRecoveryBanner(store: workspace.remoteEditors)
            HStack(spacing: 0) {
                if layout.mode != .focus {
                    WorkbenchRail(page: railPage, mode: layout.mode, registered: workspace,
                                  managementSelected: page == .management && !viewingCredentials,
                                  openManagement: { openRemoteManagement(.hosts) })
                }
                if let service = workspace.remoteServiceName, layout.visible(.side) || revealHosts || searching || navigatingHosts {
                    RemoteHostSidebar(workspace: workspace, service: service, searching: $searching,
                                      openTerminalPage: { showTerminal() },
                                      onReveal: { request in
                        if request.openTerminal { page = .terminal }
                        else { navigatingHosts = true }
                    })
                    Divider()
                }
                ZStack {
                    terminal
                        .opacity(page == .terminal ? 1 : 0)
                        .allowsHitTesting(page == .terminal)
                        .accessibilityHidden(page != .terminal)
                    selectedPage
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .trailing) {
                    if showInspector, workspace.remoteOperationsSupported {
                        registeredInspector
                    }
                }
            }
            registeredFooter
        }
        .background(NativeAppColors.canvas)
        .modifier(FileDraftRecoveryPresentation(store: workspace.remoteEditors))
        .sheet(item: $operationDetails) { $0.view(in: workspace) }
        .sheet(item: $paletteForm) { form in
            form.view(workspace: workspace, layout: layout)
        }
        .confirmationDialog(L("插入多行片段「\(workspace.pendingSnippet?.snippet.name ?? "")」？"),
                            isPresented: Binding(get: { workspace.pendingSnippet != nil },
                                                 set: { if !$0 { workspace.cancelSnippet() } }),
                            presenting: workspace.pendingSnippet) { plan in
            Button(L("插入")) { workspace.confirmSnippet(plan, pageDisplayed: page == .terminal) }
            Button(L("取消"), role: .cancel) { workspace.cancelSnippet() }
        } message: { plan in
            Text(plan.previewText)
        }
        .onChange(of: notificationRoute, initial: true) { _, route in
            guard let route else { return }
            consumeNotificationRoute()
            openRegisteredNotification(route)
        }
        .onChange(of: workspace.isPresentedService) { _, presented in
            if !presented { notificationReview.cancel() }
        }
        .sheet(item: Binding(get: { notificationReview.plan },
                             set: { if $0 == nil { notificationReview.cancel() } })) { plan in
            ApprovalNotificationConfirmation(plan: plan, serviceName: plan.serviceName, confirm: {
                Task {
                    do {
                        try await notificationReview.confirm(plan.id, submit: workspace.confirmApprovalNotification)
                    } catch {
                        reportNotificationIssue(.verificationFailure(error))
                    }
                }
            }, cancel: notificationReview.cancel)
        }
        .onChange(of: workspace.remoteApprovalRecoveryRequested) { _, requested in
            if requested {
                managementLocation = nil
                page = .management
            }
        }
        .onChange(of: workspace.mainPageRequest) { _, request in
            guard request == .terminal else { return }
            workspace.mainPageRequest = nil
            page = .terminal
            workspace.terminal?.focus()
        }
        .onChange(of: page) { _, page in
            paletteTerminalRequest = nil
            navigatingHosts = false
            showInspector = false
            switch page {
            case .terminal, .audit, .management: break
            default: lastActivity = page
            }
            workspace.tabs.displayed = page == .terminal
            if page == .terminal { workspace.terminal?.focus() }
        }
        .sheet(isPresented: Binding(get: { workspace.broadcastPresented },
                                    set: { if !$0 { workspace.closeBroadcast() } })) {
            BroadcastSheet(workspace: workspace, model: workspace.broadcast)
        }
        .sheet(isPresented: Binding(get: { workspace.remoteSnippetsPresented },
                                    set: { workspace.remoteSnippetsPresented = $0 })) {
            VStack {
                if let service = workspace.remoteServiceName {
                    Text(L("远程服务 · \(service)")).font(.headline).padding(.top, 12)
                }
                SnippetsSettingsView(workspace: workspace)
                Button(L("关闭")) { workspace.remoteSnippetsPresented = false }.keyboardShortcut(.cancelAction).padding(8)
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await workflow.refreshActive()
            }
        }
        .onChange(of: layout.mode) { _, _ in
            revealHosts = false
            searching = false
            navigatingHosts = false
            showInspector = false
        }
        .onChange(of: navigationBlocked) { _, blocked in
            if blocked { paletteTerminalRequest = nil }
        }
        .focusedSceneValue(\.moduleNavigation, moduleNavigation)
        .onReceive(NotificationCenter.default.publisher(for: ModuleNavigationRequest.notification)) { notice in
            guard let request = notice.object as? ModuleNavigationRequest,
                  request.scope.workspace === workspace else { return }
            navigateModule(request, revealMainWindow: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: RemotePaletteRequest.notification)) { notice in
            guard let request = notice.object as? RemotePaletteRequest else { return }
            navigatePalette(request)
        }
        .onReceive(NotificationCenter.default.publisher(for: WebDavPaletteRequest.remoteNotification)) { notice in
            guard let request = notice.object as? WebDavPaletteRequest,
                  request.availability(in: workspace).isEnabled else { return }
            let origin = page
            Task {
                let prepared = await request.prepareRegistered(in: workspace) {
                    page == origin && openRemoteManagement(.settings(.webdav))
                }
                if !prepared, workspace.isPresentedService {
                    workspace.noteAction(workspace.webdav.dataset.error
                                         ?? L("未能核对 WebDAV 服务和目标，请刷新后重新选择。"))
                }
            }
        }
    }

    private var canOpenRegisteredNotification: Bool {
        !navigationBlocked && !workspace.isCommandPaletteOpen && operationDetails == nil &&
            paletteForm == nil && !workspace.broadcastPresented && !workspace.remoteSnippetsPresented &&
            workspace.pendingSnippet == nil && (page != .sessions || !sessionDraftActive) &&
            ModuleNavigationInput.allowsNavigation()
    }

    private func openRegisteredNotification(_ route: SystemNotifier.Route) {
        guard canOpenRegisteredNotification, !readingNotification, notificationReview.plan == nil,
              !notificationReview.submitting else {
            reportNotificationIssue(.busy)
            return
        }
        let origin = page
        readingNotification = true
        Task {
            defer { readingNotification = false }
            do {
                if route.decision != nil {
                    try await notificationReview.open {
                        let plan = try await workspace.prepareApprovalNotification(route)
                        try workspace.validateRegisteredNotification(route)
                        guard page == origin, canOpenRegisteredNotification else { throw RegisteredNotificationIssue.busy }
                        return plan
                    }
                } else {
                    let request = try await workspace.locateRegisteredNotification(route)
                    try workspace.validateRegisteredNotification(route)
                    guard page == origin, canOpenRegisteredNotification else { throw RegisteredNotificationIssue.busy }
                    if route.kind == .approval { revealInspector(.approvals) }
                    else { page = .activity }
                    workspace.locateRequest = request
                }
            } catch {
                reportNotificationIssue(.verificationFailure(error))
            }
        }
    }

    private var navigationSource: NavigationModule {
        if navigatingHosts || searching { return .hosts }
        switch page {
        case .terminal:
            return workspace.terminal == nil || workspace.selected != workspace.terminal?.host ? .hosts : .terminal
        case .dashboard: return .dashboard
        case .activity: return .activity
        case .topology: return .topology
        case .tasks, .playbookRuns: return .execute
        case .containers: return .containers
        case .sessions: return .residentSessions
        case .tunnels: return .tunnels
        case .audit: return .audit
        case .management: return managementSource ?? .hosts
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
        guard workflow.active === workspace else { return }
        if let blocker = ModuleNavigationInput.blocker(destination: request.destination) {
            workspace.noteNavigationBlock(blocker.message)
            return
        }
        guard !navigationBlocked, !workspace.isCommandPaletteOpen else {
            workspace.noteNavigationBlock(ModuleNavigationBlocker.popover.message)
            return
        }
        guard workspace.pendingSnippet == nil else {
            workspace.noteNavigationBlock(ModuleNavigationBlocker.modal.message)
            return
        }
        guard !workflow.busy else {
            workspace.noteAction(L("请等服务切换完成。"))
            return
        }
        guard !workflow.needsReselection else {
            workspace.noteAction(L("请重新选择服务。"))
            return
        }
        guard module.isAvailable(in: workspace) else {
            workspace.noteAction(L("当前服务不提供此模块"))
            return
        }
        guard request.scope.matches(workspace, module: module) else {
            workspace.noteAction(L("导航来源已变化，请重新选择。"))
            return
        }
        if [.dashboard, .activity, .topology].contains(module), page == .sessions, sessionDraftActive {
            workspace.noteAction(L("请先处理当前会话草稿，再切换观测页面。"))
            return
        }
        navigatingHosts = module == .hosts
        if revealMainWindow { revealWindowForNavigation() }
        switch module {
        case .approvals: revealInspector(.approvals)
        case .terminal:
            page = .terminal
            workspace.tabs.displayed = true
            workspace.terminal?.focus()
        case .execute:
            workspace.execution.launch(target: request.scope.host.map(SingleTarget.host) ?? .unselected)
        case .hosts:
            page = .terminal
            if let host = request.scope.host {
                workspace.navigateToInspectedHost(host, openTerminal: false)
            }
        case .files:
            if let host = request.scope.host { workspace.fileBrowser.open(workspace, host: host) }
            else { workspace.fileBrowser.open(workspace) }
        case .tunnels: page = .tunnels
        case .audit: page = .audit
        case .residentSessions:
            workspace.sessions.navigate(to: .resident(id: nil))
            page = .sessions
        case .dashboard: page = .dashboard
        case .activity: page = .activity
        case .topology: page = .topology
        case .proxies, .recordings, .keys, .sync, .config, .containers:
            if let destination = RemoteManagementDestination(module: module) {
                openRemoteManagement(destination)
            }
        }
    }

    @discardableResult
    func openRemoteManagement(_ destination: RemoteManagementDestination) -> Bool {
        guard workflow.active === workspace, !navigationBlocked, !workspace.isCommandPaletteOpen,
              operationDetails == nil, !workspace.broadcastPresented, !workspace.remoteSnippetsPresented,
              workspace.pendingSnippet == nil, ModuleNavigationInput.allowsNavigation(),
              destination.isAvailable(in: workspace) else { return false }
        guard page != .sessions || !sessionDraftActive else {
            workspace.noteAction(L("请先处理当前会话草稿，再打开管理页面。"))
            return false
        }
        if destination == .audit {
            page = .audit
            return true
        }
        managementLocation = RemoteManagementLocation(destination, workspace: workspace)
        page = .management
        return true
    }

    private func locateRelatedHost() {
        guard workspace.isPresentedService, workspace.selected == workspace.hostReveal?.alias else { return }
        page = .terminal
    }

    private var canNavigatePalette: Bool {
        workflow.active === workspace && workspace.isPresentedService && !navigationBlocked && !workspace.isCommandPaletteOpen
            && operationDetails == nil && paletteForm == nil
            && !workspace.broadcastPresented && !workspace.remoteSnippetsPresented
            && workspace.pendingSnippet == nil && ModuleNavigationInput.allowsNavigation()
    }

    private func navigateHostTerminal(_ operation: RemotePaletteRequest.HostTerminalAction,
                                      route: SharedHostRoute, request: RemotePaletteRequest) {
        let navigation = UUID()
        let origin = page
        paletteTerminalRequest = navigation
        Task {
            defer { if paletteTerminalRequest == navigation { paletteTerminalRequest = nil } }
            do {
                try await workspace.verifySharedHostRoutes([route], revision: request.scope.revision, strict: true)
                guard !Task.isCancelled, paletteTerminalRequest == navigation, canNavigatePalette,
                      page == origin, !(page == .sessions && sessionDraftActive) else { return }
                if let reason = request.availability(in: workspace).reason {
                    workspace.noteAction(reason)
                    return
                }
                switch operation {
                case .open:
                    guard workspace.navigateToInspectedHost(route.host.name, openTerminal: true,
                                                            expectedRoute: route) else { return }
                    page = .terminal
                case .focus(let id):
                    guard let pane = RemotePaletteModel.boundPane(id, route: route, in: workspace) else { return }
                    page = .terminal
                    workspace.tabs.displayed = true
                    workspace.selectTerminal(pane)
                    pane.focus()
                }
            } catch {
                guard !Task.isCancelled, paletteTerminalRequest == navigation, canNavigatePalette, page == origin else { return }
                workspace.noteAction(error.localizedDescription)
            }
        }
    }

    private func navigatePalette(_ request: RemotePaletteRequest) {
        guard canNavigatePalette else { return }
        paletteTerminalRequest = nil
        if let reason = request.availability(in: workspace).reason {
            workspace.noteAction(reason)
            return
        }
        if page == .sessions, sessionDraftActive {
            workspace.noteAction(L("请先处理当前会话草稿，再使用命令面板导航。"))
            return
        }

        switch request.action {
        case .module(.hosts):
            page = .terminal
            navigatingHosts = true
            searching = true
        case .module(let module):
            navigateModule(ModuleNavigationRequest(module: module, scope: navigationScope))
        case .host(.locate, let host):
            guard let route = host.route else { return }
            navigatingHosts = workspace.navigateToInspectedHost(host.alias, openTerminal: false, expectedRoute: route)
        case .hostTerminal(let operation, let host):
            guard let route = host.route else { return }
            navigateHostTerminal(operation, route: route, request: request)
        case .host(.remove, let host):
            paletteForm = .removeHost(host, request.scope)
        case .host(.execute, let host), .host(.backgroundTask, let host):
            let target = SingleTarget.host(host.alias)
            if let model = workspace.execution.model, model.mode == .single, model.singleTarget == target {
                workspace.execution.showWindow()
            } else {
                workspace.execution.launch(target: target)
            }
        case .host(.ping, let host):
            if let model = workspace.execution.model, model.mode == .ping, model.pingSelection == [host.alias] {
                workspace.execution.showWindow()
            } else {
                workspace.execution.launchForm(mode: .ping, host: nil)
                workspace.execution.model?.setPingSelection([host.alias])
            }
        case .host(.files, let host):
            let target = IndependentFileHostTarget(workspace: workspace, alias: host.alias)
            workspace.fileBrowser.open(workspace, target: target)
        case .terminal(let id, _):
            guard let session = workspace.tabs.sessions.first(where: { $0.id == id }) else { return }
            page = .terminal
            workspace.tabs.displayed = true
            workspace.selectTerminal(session)
            session.focus()
        case .approval(let approval, _):
            revealInspector(.approvals)
            workspace.locateRequest = LocateRequest(target: .approval(approval.id), revision: request.scope.revision)
        case .tasks(let id):
            page = .tasks
            workspace.mcpTaskLocation = id.map { McpTaskLocation(id: $0, revision: request.scope.revision) }
        case .transfers:
            workspace.sharedFiles.openTransferHistory(workspace: workspace)
        case .file(.properties, let host, let path) where RemotePaletteModel.canInspectProperties(host, in: workspace):
            operationDetails = .file(host: host.alias, path: path)
        case .file(.read, let host, let path):
            binaryFiles.openFromPalette(host: host.alias, path: path, workspace: workspace)
        case .file(.write, let host, let path):
            binaryFiles.openFromPalette(.write, host: host.alias, path: path, workspace: workspace)
        case .file(.list, let host, let path):
            workspace.fileBrowser.openFromPalette(workspace, host: host.alias, path: path, transfer: nil)
        case .file(.upload, let host, let path):
            workspace.fileBrowser.openFromPalette(workspace, host: host.alias, path: path, transfer: .upload)
        case .file(.download, let host, let path):
            workspace.fileBrowser.openFromPalette(workspace, host: host.alias, path: path, transfer: .download)
        case .file(let action, let host, let path):
            let operation: OrderedSFTPAction? = switch action {
            case .properties: .stat
            case .advanced: .checksum
            case .chmod: .chmod
            case .mkdir: .mkdir
            case .rename: .rename
            case .remove: .rm
            case .rmdir: .rmdir
            case .removeTree: .removeTree
            case .batch, .list, .upload, .download, .read, .write: nil
            }
            orderedSFTP.openFromPalette(workspace: workspace, host: host.alias, operation: operation, path: path)
        case .addHost:
            paletteForm = .addHost(request.scope)
        case .connection(let action, let host):
            paletteForm = .connection(action, host, request.scope)
        case .batch(let action, let host):
            workspace.execution.openBatchFromPalette(action, host: host?.alias)
        case .localExecution(let target):
            if let model = workspace.execution.model, model.mode == .single, model.singleTarget == target {
                workspace.execution.showWindow()
            } else {
                workspace.execution.launch(target: target)
            }
        case .risk(let host):
            operationDetails = .risk(command: nil, host: host?.alias)
        case .addTunnel(let host):
            paletteForm = .addTunnel(host, request.scope)
        case .tunnel(let operation, let rule):
            paletteForm = .tunnel(operation, rule, request.scope)
        case .snippetEditor(let operation, let snippet):
            paletteForm = .snippet(operation, snippet, request.scope)
        case .management(let destination):
            openRemoteManagement(destination)
        case .policy(let tab):
            if openRemoteManagement(.review) { workspace.approvalPolicies.tab = tab }
        case .auditExport:
            paletteForm = .auditExport(request.scope)
        case .monitor(let section):
            paletteForm = .monitor(section, request.scope)
        case .serviceRegistry(let action):
            paletteForm = .registry(action, request.scope)
        case .playbooks(let section, let name):
            workspace.playbooks.openFromPalette(section, name: name, scope: request.scope)
        case .playbookRuns(let id):
            playbookRunID = id
            playbookRunScope = request.scope
            playbookRunNavigation = UUID()
            page = .playbookRuns
        case .session(let target, _):
            workspace.sessions.navigate(to: target, paletteScope: request.scope)
            page = .sessions
        case .containerRuntime:
            page = .containers
        case .snippets:
            workspace.remoteSnippetsPresented = true
        case .snippet(let snippet, _):
            operationDetails = .snippet(snippet)
        case .unavailable:
            break
        }
    }

    private var activeModule: ConsolePage {
        switch page {
        case .terminal: return .terminal
        case .audit: return .audit
        case .management: return .credentials
        default: return .activity
        }
    }

    private var railPage: Binding<ConsolePage> {
        Binding(get: { activeModule }, set: { destination in
            guard canOpenRegisteredNotification, workspace.isPresentedService else { return }
            switch destination {
            case .terminal: showTerminal()
            case .audit: navigateModule(ModuleNavigationRequest(module: .audit, scope: navigationScope))
            case .credentials: openRemoteManagement(.settings(.credentials))
            case .activity:
                switch lastActivity {
                case .sessions where !workspace.remoteOperationsSupported, .tunnels where !workspace.remoteOperationsSupported: page = .dashboard
                case .tasks where !workspace.hasSharedCapability("exec.tasks"): page = .dashboard
                case .playbookRuns where !workspace.supportsShared("playbooks.runs"): page = .dashboard
                case .containers where !workspace.supportsShared("containers.discover"): page = .dashboard
                default: page = lastActivity
                }
            }
        })
    }

    private func showTerminal() {
        page = .terminal
        showInspector = false
        navigatingHosts = false
        revealHosts = false
        workspace.tabs.displayed = true
        workspace.terminal?.focus()
    }

    private func revealInspector(_ section: WorkbenchInspectorSection) {
        guard workspace.remoteOperationsSupported, workflow.active === workspace else { return }
        inspectorSection = section
        showInspector = true
    }

    private var registeredInspector: some View {
        WorkbenchInspector(workspace: workspace, layout: layout, section: $inspectorSection,
                           openAudit: { request in
                               guard request.isCurrent(in: workspace) else {
                                   workspace.noteAction(L("无法应用关联筛选。请返回原记录重新打开。"))
                                   return
                               }
                               guard canNavigatePalette, workspace.remoteOperationsSupported else { return }
                               guard !sessionDraftActive else {
                                   workspace.noteAction(L("请先处理当前会话草稿，再切换观测页面。"))
                                   return
                               }
                               auditPrefill = request
                               showInspector = false
                               page = .audit
                           }, close: {
                               showInspector = false
                               if page == .terminal { workspace.terminal?.focus() }
                           }, openJobs: {
                               guard !sessionDraftActive else {
                                   workspace.noteAction(L("请先处理当前会话草稿，再切换观测页面。"))
                                   return
                               }
                               showInspector = false
                               page = .tasks
                           }, localNavigation: AnyView(EmptyView()),
                           locateJob: locateInspectorTask)
            .frame(width: 320)
            .background {
                NativeAppColors.raised.shadow(color: .black.opacity(0.16), radius: 10, x: -3)
            }
            .overlay(alignment: .leading) { NativeAppColors.line.frame(width: 1).allowsHitTesting(false) }
    }

    private func locateInspectorTask(_ row: SharedTask, _ scope: SharedTaskServiceScope) {
        guard canNavigatePalette else { return }
        guard !sessionDraftActive else {
            workspace.noteAction(L("请先处理当前会话草稿，再切换观测页面。"))
            return
        }
        guard workspace.stageInspectorTask(row, from: scope) else {
            workspace.noteAction(L("任务定位来自上一个服务实例，请重新选择。"))
            return
        }
        showInspector = false
        page = .tasks
    }

    private var registeredFooter: some View {
        FootChrome(workspace: workspace, layout: layout,
                   retry: { Task { await workflow.refreshActive() } },
                   openTerminal: showTerminal, locate: { session in
                       guard workspace.isPresentedService, workspace.tabs.containing(session) != nil else { return }
                       showTerminal()
                       workspace.selectTerminal(session)
                   }, page: activeModule,
                   revealApprovals: { revealInspector(.approvals) },
                   showLayout: { layoutOpen.toggle() },
                   showTasks: {
                       if workspace.remoteOperationsSupported { revealInspector(.tasks) }
                       else if workspace.hasSharedCapability("exec.tasks") { page = .tasks }
                   })
            .popover(isPresented: $layoutOpen, arrowEdge: .top) { LayoutPalette(layout: layout) }
    }

    private var controls: some View {
        let scope = navigationScope
        return HStack(spacing: 8) {
            if layout.mode == .focus {
                Button(L("退出专注"), action: layout.toggleFocus).accessibilityIdentifier("exit-focus")
            }
            Button {
                if layout.visible(.side) { layout.set(.side, shown: false); revealHosts = false }
                else { revealHosts.toggle() }
                navigatingHosts = false
                searching = false
            } label: { Image(systemName: "sidebar.left") }
            .help(L("主机侧栏"))
            .accessibilityLabel(L("主机侧栏"))
            .accessibilityIdentifier("toggle-hosts")
            Button(L("文件"), systemImage: "folder") {
                page = .terminal
                layout.set(.files, shown: !layout.visible(.files))
            }
            .labelStyle(.iconOnly).help(L("文件"))
            .disabled(!workspace.supportsTerminalFiles || workspace.terminal == nil)
            .accessibilityIdentifier("remote-workflow-files")
            Button(L("执行命令…"), systemImage: "play.rectangle") {
                workspace.execution.launchFromConsole(terminalPageDisplayed: page == .terminal)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!workspace.isPresentedService || !workspace.available || (workspace.hosts.isEmpty && !workspace.supportsShared("remote.workflow.advanced")))
            .accessibilityIdentifier("remote-workflow-execution")
            activityMenu.fixedSize()
            if workspace.remoteOperationsSupported {
                Button(workspace.approvals.isEmpty ? L("审批") : L("待审批 \(workspace.approvals.count)"),
                       systemImage: "checkmark.shield") {
                    if showInspector && inspectorSection == .approvals {
                        showInspector = false
                        if page == .terminal { workspace.terminal?.focus() }
                    } else { revealInspector(.approvals) }
                }
                    .disabled(!workspace.available)
                    .accessibilityIdentifier("remote-workflow-approvals")
                if showInspector, inspectorSection == .approvals, RemoteManagementDestination.review.isAvailable(in: workspace) {
                    Button(L("审批策略"), systemImage: "list.clipboard") { openRemoteManagement(.review) }
                        .disabled(!workspace.available)
                        .accessibilityIdentifier("remote-approval-open-policy")
                }
            } else {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .help(workspace.remoteOperationsUnavailableMessage)
                    .accessibilityLabel(workspace.remoteOperationsUnavailableMessage)
                    .accessibilityIdentifier("remote-workflow-non-file-unavailable")
            }
            operationMenu.fixedSize()
            Spacer(minLength: 0)
            RelatedNavigation(source: navigationSource, workspace: workspace, inline: true,
                              excluding: [.terminal, .audit, .approvals, .activity]) { module in
                navigateModule(ModuleNavigationRequest(module: module, scope: scope))
            }
            Button(L("刷新"), systemImage: "arrow.clockwise") {
                Task { await workflow.refreshActive() }
            }
            .labelStyle(.iconOnly)
            .help(L("刷新"))
            .disabled(workflow.busy || workflow.needsReselection)
            .accessibilityIdentifier("remote-workflow-refresh-current")
        }
        .controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(NativeAppColors.chrome)
    }

    private var activityMenuTitle: String {
        switch page {
        case .dashboard: NavigationModule.dashboard.title
        case .activity: NavigationModule.activity.title
        case .topology: NavigationModule.topology.title
        case .tasks: L("后台执行")
        case .sessions: L("会话")
        case .tunnels: L("隧道")
        default: L("活动")
        }
    }

    private var activityMenu: some View {
        Menu(activityMenuTitle, systemImage: "waveform.path") {
            ForEach([NavigationModule.dashboard, .activity, .topology]) { module in
                Button(module.title, systemImage: module.icon) {
                    let request = ModuleNavigationRequest(module: module, scope: navigationScope)
                    ModuleNavigationInput.afterMenuTracking { navigateModule(request) }
                }
                .disabled(!module.isAvailable(in: workspace))
                .accessibilityIdentifier("remote-workflow-\(module.id)")
            }
            Divider()
            Button(L("后台执行"), systemImage: "list.bullet.rectangle") { page = .tasks }
                .disabled(!workspace.hasSharedCapability("exec.tasks"))
                .accessibilityIdentifier("remote-workflow-tasks")
            if workspace.remoteOperationsSupported {
                Button(L("会话"), systemImage: "rectangle.stack") { page = .sessions }
                    .disabled(!workspace.available)
                    .accessibilityIdentifier("remote-workflow-sessions")
                Button(L("隧道"), systemImage: "arrow.left.arrow.right") { page = .tunnels }
                    .disabled(!workspace.available)
                    .accessibilityIdentifier("remote-workflow-tunnels")
            }
        }
        .help(L("活动"))
        .accessibilityIdentifier("remote-workflow-activity-menu")
    }

    private var operationMenu: some View {
        Menu(L("更多操作"), systemImage: "ellipsis.circle") {
            if workspace.remoteOperationsSupported {
                Button(L("剧本"), systemImage: "text.book.closed") {
                    workspace.playbooks.launch(host: workspace.selected)
                }
                .disabled(!workspace.available)
                .accessibilityIdentifier("remote-workflow-playbooks")
                Button(L("命令片段"), systemImage: "text.badge.plus") { workspace.remoteSnippetsPresented = true }
                    .disabled(!workspace.available)
                    .accessibilityIdentifier("remote-workflow-snippets")
                Button(L("广播"), systemImage: "megaphone") { workspace.openBroadcast() }
                    .disabled(!workspace.available || (workspace.broadcastCandidates().count < 2 && !workspace.broadcast.hasRunState))
                    .accessibilityIdentifier("remote-workflow-broadcast")
                Divider()
            }
            if workspace.hasSharedCapability("remote.workflow.advanced") {
                Menu(L("高级文件"), systemImage: "doc.badge.gearshape") {
                    Button(L("读取 Base64 文件")) {
                        binaryFiles.open(.read, host: workspace.selected ?? workspace.hosts.first?.name,
                                         path: nil, workspace: workspace)
                    }
                    .accessibilityIdentifier("remote-workflow-binary-files")
                    Button(L("写入 Base64 文件")) {
                        binaryFiles.open(.write, host: workspace.selected ?? workspace.hosts.first?.name,
                                         path: nil, workspace: workspace)
                    }
                    .accessibilityIdentifier("remote-workflow-binary-write")
                    Button(L("有序文件批处理")) {
                        orderedSFTP.open(workspace: workspace, host: workspace.selected)
                    }
                    .accessibilityIdentifier("remote-workflow-ordered-sftp")
                }
                .accessibilityIdentifier("remote-workflow-advanced-files")
                .disabled(!workspace.available || workspace.hosts.isEmpty)
            }
            if workspace.hasSharedCapability("sftp.managed_transfers") {
                Button(L("文件传输"), systemImage: "arrow.up.arrow.down") {
                    workspace.sharedFiles.openTransferHistory(workspace: workspace)
                }
                .accessibilityIdentifier("remote-workflow-managed-transfers")
                .disabled(!workspace.available)
            }
            Button(L("命令风险检查")) {
                operationDetails = .risk(command: nil, host: workspace.selected)
            }
            .disabled(!workspace.available)
            .accessibilityIdentifier("remote-workflow-risk-check")
            Button(L("远端文件属性")) {
                operationDetails = .file(host: nil, path: nil)
            }
            .disabled(!McpPaletteCondition.fileProperties.availability(in: workspace).isEnabled)
            .accessibilityIdentifier("remote-workflow-file-properties")
        }
        .help(L("更多操作"))
        .accessibilityIdentifier("remote-workflow-inspections")
    }

    private func canNavigateRemoteOverview(_ route: OverviewRoute) -> Bool {
        guard workspace.isPresentedService, workspace.available else { return false }
        switch route {
        case .hosts, .topology: return true
        case .approvals: return NavigationModule.approvals.isAvailable(in: workspace)
        case .anomalies, .audit: return NavigationModule.audit.isAvailable(in: workspace)
        case .tunnels: return NavigationModule.tunnels.isAvailable(in: workspace)
        case .credentials: return workspace.remoteCredentialContext != nil
        case .diagnostics: return false
        }
    }

    private func navigateRemoteOverview(_ route: OverviewRoute, from scope: TopologyNavigationScope) {
        guard page == .dashboard, scope == TopologyNavigationScope(workspace),
              canNavigateRemoteOverview(route) else { return }
        let module: NavigationModule
        switch route {
        case .hosts:
            page = .terminal
            navigatingHosts = true
            searching = true
            return
        case .topology: module = .topology
        case .approvals: module = .approvals
        case .anomalies, .audit:
            auditPrefill = nil
            module = .audit
        case .tunnels: module = .tunnels
        case .credentials:
            openRemoteManagement(.settings(.credentials))
            return
        case .diagnostics: return
        }
        navigateModule(ModuleNavigationRequest(module: module, scope: .init(workspace)))
    }

    private func navigateRemoteTopology(_ destination: RemoteTopologyDestination,
                                        from scope: TopologyNavigationScope) -> TopologyNavigationIssue? {
        guard page == .topology, workspace.available, workspace.isPresentedService,
              scope.revision != nil, scope == TopologyNavigationScope(workspace),
              !navigationBlocked, !workspace.isCommandPaletteOpen, workspace.pendingSnippet == nil,
              ModuleNavigationInput.allowsNavigation() else { return .snapshotChanged }
        switch destination {
        case .host(let action, let alias, let expected):
            guard let current = workspace.sharedHostRoute(alias), RemoteEditorRoutePayload(route: current) == expected
            else { return .snapshotChanged }
            switch action {
            case .locate:
                guard workspace.navigateToInspectedHost(alias, openTerminal: false, expectedRoute: current)
                else { return .snapshotChanged }
                navigatingHosts = true
            case .terminal:
                guard workspace.canOpenRemoteTopologyTerminal(alias) else { return .destinationUnavailable }
                if let terminal = workspace.existingRemoteTopologyTerminal(for: current) {
                    workspace.selectTerminal(terminal)
                } else {
                    guard workspace.navigateToInspectedHost(alias, openTerminal: true, expectedRoute: current)
                    else { return .snapshotChanged }
                }
                page = .terminal
            case .execute:
                guard NavigationModule.execute.isAvailable(in: workspace) else { return .destinationUnavailable }
                workspace.execution.launch(target: .host(alias))
            }
        case .link(.activity):
            page = .activity
        case .link(.proxy(let proxy)):
            guard openRemoteManagement(.proxy(proxy)) else { return .proxyUnavailable }
        case .link(.tunnels(let target)):
            guard NavigationModule.tunnels.isAvailable(in: workspace),
                  target.matches(workspace.tunnels.rules) == Set(target.ruleIDs) else { return .tunnelsUnavailable }
            workspace.topology.showTunnels(target, from: scope)
            page = .tunnels
        }
        return nil
    }

    @ViewBuilder private var selectedPage: some View {
        switch page {
        case .terminal: EmptyView()
        case .dashboard:
            let scope = TopologyNavigationScope(workspace)
            OverviewView(workspace: workspace,
                         navigate: { navigateRemoteOverview($0, from: scope) },
                         canNavigate: canNavigateRemoteOverview,
                         refreshRemote: {
                             Task {
                                 await workflow.refreshActive()
                                 guard scope == TopologyNavigationScope(workspace),
                                       workspace.isPresentedService else { return }
                                 workspace.refreshOverview()
                             }
                         })
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("remote-workflow-dashboard-page")
        case .activity:
            registeredActivity
        case .topology:
            if workspace.available, workspace.isPresentedService {
                TopologyView(workspace: workspace, navigateRemote: navigateRemoteTopology)
                    .id(TopologyNavigationScope(workspace))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("remote-workflow-topology-page")
            } else {
                ContentUnavailableView(L("连接拓扑"), systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text(L("当前无法读取所选登记服务。")))
                    .accessibilityIdentifier("remote-topology-unavailable")
            }
        case .tasks:
            SharedTasksView(workspace: workspace, locateFromMCP: true)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("remote-workflow-task-list")
        case .playbookRuns where workspace.supportsShared("playbooks.runs"):
            BackgroundPlaybooksView(workspace: workspace, initialRun: playbookRunID, paletteScope: playbookRunScope)
                .id(playbookRunNavigation)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("remote-palette-playbook-runs")
        case .containers where workspace.supportsShared("containers.discover"):
            RemoteServiceContainersView(workspace: workspace)
        case .sessions where workspace.remoteOperationsSupported:
            SessionsView(workspace: workspace, layout: layout) { sessionDraftActive = $0 }
        case .tunnels where workspace.remoteOperationsSupported:
            TunnelsView(workspace: workspace, layout: layout)
        case .audit where workspace.remoteOperationsSupported:
            AuditView(workspace: workspace, layout: layout, prefill: auditPrefill,
                      consumePrefill: { auditPrefill = nil },
                      relatedQuery: $auditRelatedQuery)
        case .management where workspace.remoteManagementSupported:
            RemoteManagementView(workspace: workspace, location: managementLocation,
                                 openAudit: { openRemoteManagement(.audit) },
                                 openRelatedHost: locateRelatedHost,
                                 sourceChanged: { managementSource = $0 },
                                 credentialsChanged: { viewingCredentials = $0 })
        default:
            Text(workspace.remoteOperationsUnavailableMessage)
        }
    }

    private var registeredActivity: some View {
        Group {
            if workspace.isPresentedService, workspace.remoteEventsSupported {
                ActivityView(review: workspace.review, online: workspace.eventStreamOnline,
                             layout: layout, workspace: workspace, registeredEventsOnly: true)
                    .id(TopologyNavigationScope(workspace))
            } else {
                ContentUnavailableView(L("实时活动"), systemImage: "waveform.path",
                                       description: Text(workspace.available && workspace.isPresentedService
                                           ? L("当前登记的实时活动不可用。") : L("当前无法读取所选登记服务。")))
                    .accessibilityIdentifier("remote-activity-unavailable")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-workflow-activity-page")
    }

    @ViewBuilder private var terminal: some View {
        if workspace.tabs.currentTab != nil {
            TerminalPage(workspace: workspace, layout: layout, action: .constant(nil),
                         open: { workspace.openTerminal(for: $0, newTab: $1) },
                         search: { searching = true },
                         newTab: {
                if workspace.terminal?.recoveryIntent != nil {
                    searching = true
                } else if let host = workspace.terminal?.host ?? workspace.selected {
                    workspace.openTerminal(for: host, newTab: true)
                }
            })
        } else {
            ContentUnavailableView(L("请选择远程主机"), systemImage: "terminal",
                                   description: workspace.available && workspace.remoteAllowsTerminal
                                       ? Text(L("在主机列表中使用终端按钮。")) : nil)
        }
    }
}
