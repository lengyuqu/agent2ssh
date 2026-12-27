import SwiftUI

struct RemoteWorkflowPicker: View {
    let local: Workspace
    var onPresentationChange: (Bool) -> Void = { _ in }
    @State private var presented = false

    private var workflow: RemoteWorkflowStore { local.remoteWorkflow }

    var body: some View {
        HStack(spacing: 10) {
            if let alias = workflow.active?.remoteServiceName {
                Label(L("远程服务 · \(alias)"), systemImage: "server.rack")
                    .accessibilityIdentifier("remote-workflow-service")
            } else {
                Label(L("本地服务"), systemImage: "desktopcomputer")
                    .accessibilityIdentifier("remote-workflow-service")
            }
            Button(L("切换服务…")) {
                presented.toggle()
                if presented { Task { await workflow.refreshRegistry() } }
            }
            .accessibilityIdentifier("remote-workflow-picker")
            .popover(isPresented: $presented, arrowEdge: .bottom) {
                serviceList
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
        .onChange(of: presented) { _, open in onPresentationChange(open) }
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
                            Text(entry.alias)
                            Spacer(minLength: 12)
                            Text(entry.origin ?? "").foregroundStyle(.secondary)
                        }
                    }
                    .disabled(workflow.busy)
                    .accessibilityIdentifier("remote-workflow-select-\(entry.alias)")
                }
            }
            if let error = workflow.error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(12)
        .frame(minWidth: 330)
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
    @State private var page: Page = .terminal
    @State private var operationDetails: OperationDetailsDestination?
    @State private var auditPrefill: AuditPrefill?
    @State private var binaryFiles = BinaryFileWindowCoordinator()
    @State private var orderedSFTP = OrderedSFTPBatchWindowCoordinator()
    @State private var navigatingHosts = false
    @State private var managementLocation: RemoteManagementLocation?
    @State private var managementSource: NavigationModule?

    @State private var playbookRunID: UUID?
    @State private var playbookRunScope: RemotePaletteScope?
    @State private var playbookRunNavigation = UUID()
    @State private var sessionDraftActive = false

    private enum Page { case terminal, tasks, playbookRuns, sessions, containers, tunnels, audit, approvals, management }
    @State private var hostQuery = ""
    @State private var connectionConfirmation: RemoteConnectionPlan?
    @AppStorage(HostSortOrder.remoteWorkflowDefaultsKey) private var hostSortOrder: HostSortOrder = .defaultOrder
    @FocusState private var searching: Bool

    private var shownHosts: [Host] {
        let query = hostQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = query.isEmpty ? workspace.hosts : workspace.hosts.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.address.localizedCaseInsensitiveContains(query)
        }
        return hostSortOrder.sorted(matches, connectionRanks: workspace.remoteConnectionState.statuses.mapValues(\.rank))
    }

    var body: some View {
        let scope = navigationScope
        VStack(spacing: 0) {
            controls
            Divider()
            operationControls
            RelatedNavigation(source: navigationSource, workspace: workspace) { module in
                navigateModule(ModuleNavigationRequest(module: module, scope: scope))
            }
            Divider()
            BroadcastStatusBanner(workspace: workspace, model: workspace.broadcast)
            FileDraftRecoveryBanner(store: workspace.remoteEditors)
            HStack(spacing: 0) {
                hosts
                Divider()
                ZStack {
                    terminal
                        .opacity(page == .terminal ? 1 : 0)
                        .allowsHitTesting(page == .terminal)
                        .accessibilityHidden(page != .terminal)
                    selectedPage
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let notice = workspace.actionError ?? workspace.actionNotice {
                Divider()
                Text(notice).padding(6)
            }
        }
        .background(NativeAppColors.canvas)
        .modifier(FileDraftRecoveryPresentation(store: workspace.remoteEditors))
        .sheet(item: $operationDetails) { $0.view(in: workspace) }
        .confirmationDialog(L("插入多行片段「\(workspace.pendingSnippet?.snippet.name ?? "")」？"),
                            isPresented: Binding(get: { workspace.pendingSnippet != nil },
                                                 set: { if !$0 { workspace.cancelSnippet() } }),
                            presenting: workspace.pendingSnippet) { plan in
            Button(L("插入")) { workspace.confirmSnippet(plan, pageDisplayed: page == .terminal) }
            Button(L("取消"), role: .cancel) { workspace.cancelSnippet() }
        } message: { plan in
            Text(plan.previewText)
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
            navigatingHosts = false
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
                    workspace.noteAction(workspace.webdav.loadError
                                         ?? L("未能核对 WebDAV 服务和目标，请刷新后重新选择。"))
                }
            }
        }
    }

    private var navigationSource: NavigationModule {
        if navigatingHosts || searching { return .hosts }
        switch page {
        case .terminal:
            return workspace.terminal == nil || workspace.selected != workspace.terminal?.host ? .hosts : .terminal
        case .tasks, .playbookRuns: return .execute
        case .containers: return .containers
        case .sessions: return .residentSessions
        case .tunnels: return .tunnels
        case .audit: return .audit
        case .approvals: return .approvals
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
        guard workflow.active === workspace, !workflow.busy, !workflow.needsReselection,
              !navigationBlocked, !workspace.isCommandPaletteOpen, workspace.pendingSnippet == nil,
              ModuleNavigationInput.allowsNavigation(), module.isAvailable(in: workspace) else { return }
        guard request.scope.matches(workspace, module: module) else {
            workspace.noteAction(L("导航来源已变化，请重新选择。"))
            return
        }
        navigatingHosts = module == .hosts
        if revealMainWindow { revealWindowForNavigation() }
        switch module {
        case .approvals: page = .approvals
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
        case .proxies, .recordings, .keys, .sync, .config, .containers:
            if let destination = RemoteManagementDestination(module: module) {
                openRemoteManagement(destination)
            }
        case .dashboard, .activity, .topology:
            break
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

    private func navigatePalette(_ request: RemotePaletteRequest) {
        guard workflow.active === workspace, !workflow.busy, !workflow.needsReselection,
              workspace.isPresentedService, !navigationBlocked, !workspace.isCommandPaletteOpen,
              operationDetails == nil, !workspace.broadcastPresented, !workspace.remoteSnippetsPresented,
              workspace.pendingSnippet == nil, ModuleNavigationInput.allowsNavigation() else { return }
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
            page = .approvals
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
        case .file(let action, let host, let path):
            let operation: OrderedSFTPAction?
            switch action {
            case .properties: operation = .stat
            case .advanced: operation = .checksum
            case .batch, .read: operation = nil
            }
            orderedSFTP.openFromPalette(workspace: workspace, host: host.alias, operation: operation, path: path)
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

    private var controls: some View {
        HStack(spacing: 10) {
            Button(L("终端"), systemImage: "terminal") { page = .terminal }
                .accessibilityIdentifier("remote-workflow-terminal")
            Button(L("文件"), systemImage: "folder") {
                page = .terminal
                layout.set(.files, shown: !layout.visible(.files))
            }
            .disabled(!workspace.supportsTerminalFiles || workspace.terminal == nil)
            .accessibilityIdentifier("remote-workflow-files")
            Button(L("执行命令…"), systemImage: "play.rectangle") {
                workspace.execution.launch(host: workspace.selected ?? workspace.hosts.first?.name)
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(!workspace.available || (workspace.hosts.isEmpty && !workspace.supportsShared("remote.workflow.advanced")))
            .accessibilityIdentifier("remote-workflow-execution")
            Button(L("后台执行"), systemImage: "list.bullet.rectangle") { page = .tasks }
                .disabled(!workspace.hasSharedCapability("exec.tasks"))
                .accessibilityIdentifier("remote-workflow-tasks")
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
                .fixedSize()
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
            if workspace.remoteManagementSupported {
                Button(L("管理"), systemImage: "gearshape") { openRemoteManagement(.hosts) }
                    .accessibilityIdentifier("remote-workflow-management")
                    .disabled(!workspace.available || workflow.needsReselection)
            } else {
                Text(L("远程管理不可用")).font(.caption).foregroundStyle(.secondary)
                    .help(workspace.remoteManagementUnavailableMessage)
                    .accessibilityIdentifier("remote-workflow-management-unavailable")
            }
            Menu {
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
            } label: {
                Label(L("更多操作"), systemImage: "ellipsis.circle")
            }
            .fixedSize()
            .accessibilityIdentifier("remote-workflow-inspections")
            Spacer()
            Button(L("刷新"), systemImage: "arrow.clockwise") {
                Task { await workflow.refreshActive() }
            }
            .disabled(workflow.busy || workflow.needsReselection)
            .accessibilityIdentifier("remote-workflow-refresh-current")
        }
        .padding(8)
        .background(NativeAppColors.chrome)
    }

    @ViewBuilder private var selectedPage: some View {
        switch page {
        case .terminal: EmptyView()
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
                      consumePrefill: { auditPrefill = nil })
        case .management where workspace.remoteManagementSupported:
            RemoteManagementView(workspace: workspace, location: managementLocation,
                                 openAudit: { openRemoteManagement(.audit) },
                                 openRelatedHost: locateRelatedHost,
                                 sourceChanged: { managementSource = $0 })
        case .approvals where workspace.remoteOperationsSupported:
            ApprovalPanel(workspace: workspace, layout: layout, openAudit: { host, source in
                auditPrefill = AuditPrefill(host: host, source: source)
                page = .audit
            }, onFold: { page = .terminal })
        default:
            Text(workspace.remoteOperationsUnavailableMessage)
        }
    }

    @ViewBuilder private var operationControls: some View {
        if workspace.remoteOperationsSupported {
            HStack(spacing: 8) {
                Button(L("Playbooks"), systemImage: "text.book.closed") {
                    workspace.playbooks.launch(host: workspace.selected)
                }
                .accessibilityIdentifier("remote-workflow-playbooks")
                Button(L("命令片段"), systemImage: "text.badge.plus") { workspace.remoteSnippetsPresented = true }
                    .accessibilityIdentifier("remote-workflow-snippets")
                Button(L("广播"), systemImage: "megaphone") { workspace.openBroadcast() }
                    .disabled(workspace.broadcastCandidates().count < 2 && !workspace.broadcast.hasRunState)
                    .accessibilityIdentifier("remote-workflow-broadcast")
                Button(L("会话"), systemImage: "rectangle.stack") { page = .sessions }
                    .accessibilityIdentifier("remote-workflow-sessions")
                Button(L("隧道"), systemImage: "arrow.left.arrow.right") { page = .tunnels }
                    .accessibilityIdentifier("remote-workflow-tunnels")
                Button(L("审计"), systemImage: "list.bullet.rectangle") { page = .audit }
                    .accessibilityIdentifier("remote-workflow-audit")
                Button(workspace.approvals.isEmpty ? L("审批") : L("待审批 \(workspace.approvals.count)"),
                       systemImage: "checkmark.shield") { page = .approvals }
                    .accessibilityIdentifier("remote-workflow-approvals")
                if page == .approvals, RemoteManagementDestination.review.isAvailable(in: workspace) {
                    Button(L("审批策略"), systemImage: "list.clipboard") { openRemoteManagement(.review) }
                        .accessibilityIdentifier("remote-approval-open-policy")
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .padding(8)
            .disabled(!workspace.available)
        } else {
            Text(workspace.remoteOperationsUnavailableMessage)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .accessibilityIdentifier("remote-workflow-non-file-unavailable")
        }
    }

    private var hosts: some View {
        let connectionState = workspace.remoteConnectionState
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(L("搜索主机"), text: $hostQuery)
                    .focused($searching)
                    .accessibilityIdentifier("remote-workflow-host-search")
                HostSortMenu(order: $hostSortOrder, identifier: "remote-workflow-host-sort")
                Button(L("刷新连接状态"), systemImage: "arrow.clockwise") { workspace.refreshRemoteConnections() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .disabled(!workspace.available || !workspace.isPresentedService)
                    .help(L("刷新连接状态"))
                    .accessibilityIdentifier("remote-workflow-connections-refresh")
            }
            .padding(6)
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
            ScrollViewReader { reader in
                List(shownHosts) { host in
                    let filesTarget = IndependentFileHostTarget(workspace: workspace, alias: host.name, matching: host)
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Button {
                                workspace.selected = host.name
                                if workspace.remoteAllowsTerminal {
                                    page = .terminal
                                    workspace.openTerminal(for: host.name)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name)
                                        .fontWeight(workspace.selected == host.name ? .semibold : .regular)
                                    Text(host.address).font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!workspace.available)
                            .accessibilityIdentifier("remote-workflow-host-\(host.name)")
                            Text(connectionState.statuses[host.name]?.title ?? L("状态未知"))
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
                        Button(L("打开文件管理"), systemImage: "folder") {
                            workspace.fileBrowser.open(workspace, target: filesTarget)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help(L("打开文件管理"))
                        .disabled(workflow.busy)
                        .accessibilityIdentifier("remote-host-open-files-\(host.name)")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("remote-workflow-host-row-\(host.name)")
                    .id(host.name)
                }
                .onChange(of: workspace.hostReveal) { _, request in
                    guard let request, workspace.isPresentedService, request.alias == workspace.selected else { return }
                    page = .terminal
                    if !shownHosts.contains(where: { $0.name == request.alias }) { hostQuery = "" }
                    Task { @MainActor in
                        await Task.yield()
                        guard workspace.hostReveal == request, workspace.isPresentedService else { return }
                        reader.scrollTo(request.alias, anchor: .center)
                    }
                }
            }
            if !workspace.remoteAllowsTerminal {
                Text(L("此服务的命令范围允许受控执行。交互终端需要允许交互的登记及令牌。"))
                    .font(.caption).foregroundStyle(.secondary).padding(6)
            }
        }
        .frame(width: 205)
        .onChange(of: workspace.instanceToken) { _, _ in connectionConfirmation = nil }
        .onDisappear { connectionConfirmation = nil }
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
            ContentUnavailableView(L("请选择远程主机"), systemImage: "terminal")
        }
    }
}
