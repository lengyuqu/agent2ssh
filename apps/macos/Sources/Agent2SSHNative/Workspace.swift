import AppKit
import Foundation
import Observation

/// Settings window tabs. Kept on the workspace so onboarding and help entries
/// can open a specific page (for example 生成密钥 → SSH 密钥).
enum SettingsSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    var id: String { rawValue }
    case appearance
    case lifecycle
    case diagnostics
    case maintenance
    case snippets
    case configSync
    case recordings
    case connection
    case security
    case notifications
    case terminalRules
    case review
    case integrations
    case keys
    case groups
    case proxies
    case trust
    case about
    case netcatty
}

/// The four empty-sidebar situations, kept distinct so "no hosts yet" is
/// never shown for a daemon that is offline, still loading or failed to read.
enum HostSidebarState: Equatable, Sendable {
    case waitingService(String)
    case loading
    case failed(String)
    case empty
    case hosts

    static func resolve(available: Bool, status: String, hostsLoaded: Bool,
                        hostsReadError: String?, hostCount: Int) -> HostSidebarState {
        if !available { return .waitingService(status) }
        if let error = hostsReadError, !error.isEmpty { return .failed(error) }
        if !hostsLoaded { return .loading }
        return hostCount == 0 ? .empty : .hosts
    }
}

@MainActor @Observable
final class Workspace {
    var hosts: [Host] = [] {
        didSet { reconcileRecentSSHFailures() }
    }
    private(set) var remoteServiceName: String?
    private(set) var remoteAllowsTerminal = true
    private var remoteContainerProxy = false
    private(set) var remoteContainerPTY = false
    private(set) var containerTerminal: TerminalSession?

    var remoteContainerActions: Bool {
        remoteContainerProxy && remoteServiceManagementSupported && remoteServiceTransportTrusted &&
            daemonHealth?.supports("remote.workflow.container_actions") == true
    }

    func openContainerTerminal(_ target: ContainerDiscoveryTarget) {
        guard containerTerminal == nil, remoteContainerActions, remoteContainerPTY,
              let daemon, let revision, remoteServiceName != nil, remoteAllowsTerminal,
              containers.containers.contains(target), !target.isStopped else { return }
        let identity = ContainerCaptureTarget(target)
        let session = TerminalSession(target: .container(Host(name: identity.host, host: target.containerName)), number: 1)
        session.view.copyCenter = clipboard
        session.allowsClipboardOffers = false
        session.view.setAccessibilityLabel(L("容器终端") + " " + target.containerName)
        session.view.activatePane = { [weak session] in session?.focus() }
        containerTerminal = session
        session.start(on: daemon, revision: revision, container: identity)
    }

    func closeContainerTerminal() {
        containerTerminal?.close()
        containerTerminal = nil
    }
    private var remoteOperationsUpgradeRequired = false
    private(set) var remoteTaskRequests = 0
    let remoteWorkflow = RemoteWorkflowStore()
    @ObservationIgnored private var remoteRoutes: [String: SharedHostRoute] = [:]

    private(set) var hostGroups: [HostGroup] = []
    private(set) var hostCapabilities: Set<String> = []
    private(set) var hostRevision: UUID? {
        didSet {
            if oldValue != hostRevision { recentSSHFailures = RecentSSHFailures() }
        }
    }
    /// The daemon's local environments, cached at the workspace level (PM16).
    ///
    /// It lives here, not only on the execution model, because an audit record
    /// has to be mapped to a target *before* the workbench window exists — and
    /// mapping `local:probe` without the list is exactly how a named environment
    /// gets flattened into `local`.
    private(set) var localEnvironments = LocalEnvironmentCatalog.unavailable
    private(set) var localEnvironmentsLoaded = false
    @ObservationIgnored private var environmentRead = UUID()
    var supportsTerminalFiles: Bool { available && hostCapabilities.contains("sftp.terminal") }
    var canRemoveByName: Bool {
        canWriteHosts && hostCapabilities.contains("hosts.remove_by_name") && daemonHealth?.instanceId != nil
    }

    func canAddressForRemoval(_ host: Host) -> Bool { (remoteServiceName == nil && host.canDeleteOverHTTP) || canRemoveByName }

    var canWriteHosts: Bool { available && hostCapabilities.contains("hosts.write") }
    var canImportHosts: Bool { available && hostCapabilities.contains("hosts.import_path") }
    var canCheckFingerprint: Bool { available && hostCapabilities.contains("hosts.fingerprint") }
    var canEditCredentials: Bool {
        available && (remoteServiceName == nil || hostCapabilities.contains("remote.workflow.private_management"))
    }
    var canManageKeys: Bool { available && hostCapabilities.contains("keys.manage") }
    var canCachePassphrase: Bool { available && hostCapabilities.contains("passphrase-cache.write") }
    var canWriteGroups: Bool { available && hostCapabilities.contains("host-groups.write") }
    var canWriteProxies: Bool { available && hostCapabilities.contains("proxies.write") }
    var canDeleteKeys: Bool { available && hostCapabilities.contains("keys.delete") }
    var canImportTrust: Bool { available && hostCapabilities.contains("known-hosts.import") }
    var canForgetSystemTrust: Bool {
        remoteServiceName == nil && available && hostCapabilities.contains("known-hosts.system-forget")
    }
    let systemTrustDraft = SystemTrustDraft()

    @discardableResult
    func showSystemTrust(for target: LocalSystemTrustTarget) -> Bool {
        guard target.matches(self) else {
            noteAction(L("主机连接配置已变化，请重新选择目标。"))
            return false
        }
        if systemTrustDraft.previewHostRevision != hostRevision {
            systemTrustDraft.setPreview(nil)
        }
        systemTrustDraft.reveal(target)
        settingsSection = .trust
        return true
    }
    var selected: String? {
        didSet { if selected != nil { localTerminalSelected = false } }
    }
    private(set) var localTerminalSelected = false
    func selectLocalTerminalRow() {
        selected = nil
        localTerminalSelected = true
    }

    private func selectResource(for session: TerminalSession) {
        if session.isLocalShell { selectLocalTerminalRow() }
        else {
            localTerminalSelected = false
            selected = hosts.first(where: session.matches)?.name
        }
    }
    var searchFocus = UUID()

    // A child window may outlive the service that produced its inspection.
    // Keep presentation local to that exact workspace, even for equal aliases.
    @ObservationIgnored private weak var parentWorkflow: RemoteWorkflowStore?
    struct HostReveal: Equatable {
        let id = UUID()
        let alias: String
        let openTerminal: Bool
    }
    private(set) var hostReveal: HostReveal?
    @ObservationIgnored var hostReferenceRequest: UUID?
    @ObservationIgnored var presentedHostRevealID: UUID?

    var isPresentedService: Bool {
        if remoteServiceName == nil {
            return !remoteWorkflow.busy && remoteWorkflow.active == nil
        }
        guard let parentWorkflow else { return false }
        return parentWorkflow.active === self && !parentWorkflow.busy && !parentWorkflow.needsReselection
    }

    /// Callers revalidate their snapshot before this synchronous handoff.
    @discardableResult
    func navigateToInspectedHost(_ alias: String, openTerminal: Bool,
                                 expectedRoute: SharedHostRoute? = nil) -> Bool {
        guard isPresentedService, hosts.contains(where: { $0.name == alias }) else { return false }
        if let expectedRoute {
            guard let actual = sharedHostRoute(alias), actual.profiles == expectedRoute.profiles,
                  actual.proxies == expectedRoute.proxies else { return false }
        }
        if openTerminal {
            guard available, remoteAllowsTerminal, sharedHostRoute(alias) != nil else { return false }
            if expectedRoute != nil {
                guard daemon != nil, revision != nil, hasSharedCapability("terminal.bound_route") else { return false }
            }
            tabs.displayed = true
            // An older pane may have opened by alias without a route proof.
            self.openTerminal(for: alias, newTab: expectedRoute != nil, expectedRoute: expectedRoute)
        }
        selected = alias
        hostReveal = HostReveal(alias: alias, openTerminal: openTerminal)
        return true
    }
    /// Set by any entry point that starts a tunnel for a host; `MainWindow`
    /// presents it and clears it, so the host menu and the system menu share one
    /// sheet instead of each owning their own.
    var openTunnelEditor: TunnelEditorDraft?
    /// Set when a snippet needs a confirmation. `MainWindow` presents it, so the
    /// terminal toolbar and the macOS menu bar share one dialog instead of each
    /// deciding for itself whether a preview is needed — the drift that let the
    /// system menu bypass the multi-line confirmation.
    var pendingSnippet: SnippetPlan?
    var connections: [Connection] = []
    private(set) var connectionsLoaded = false
    private var remoteConnectionSnapshot = RemoteConnectionSnapshot()
    private var remoteConnectionAccessIssue: RemoteConnectionSnapshot.State? = .unsupported
    private var remoteConnectionProxySupported = false
    private var remoteConnectionControlProxySupported = false
    private(set) var remoteConnectionFeedback: [String: RemoteConnectionFeedback] = [:]
    private(set) var remoteConnectionSubmitting: Set<String> = []
    @ObservationIgnored private var remoteConnectionTask: Task<Void, Never>?

    var remoteConnectionState: RemoteConnectionSnapshot.State {
        guard available else { return .offline }
        guard isPresentedService else { return .unknown }
        return remoteConnectionAccessIssue ?? remoteConnectionSnapshot.state
    }

    private var remoteConnectionScope: RemoteConnectionSnapshot.Scope? {
        guard isPresentedService, available, remoteConnectionAccessIssue == nil,
              let service = remoteServiceName, let hostRevision else { return nil }
        let routes = hosts.reduce(into: [String: RemoteEditorRoutePayload]()) { routes, host in
            guard let route = sharedHostRoute(host.name), !host.changesConnection(from: route.host) else { return }
            routes[host.name] = RemoteEditorRoutePayload(route: route)
        }
        return .init(service: service, instance: instanceToken, revision: hostRevision, routes: routes)
    }

    func refreshRemoteConnections() {
        guard let scope = remoteConnectionScope, let daemon, daemon.remoteWorkflow?.alias == scope.service,
              let read = remoteConnectionSnapshot.begin(scope) else { return }
        remoteConnectionTask = Task { [weak self] in
            let result: Result<[Connection], any Error>
            do {
                result = .success(try await daemon.get([Connection].self, "/connections", revision: scope.revision,
                                                       timeout: 4))
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled else { return }
            let current = remoteConnectionScope
            guard remoteConnectionSnapshot.finish(read, current: current, result: result) else { return }
            remoteConnectionTask = nil
            if case .success(let rows) = result {
                connections = rows
                connectionsLoaded = true
            } else {
                connectionsLoaded = false
            }
        }
    }

    private func invalidateRemoteConnections() {
        remoteConnectionTask?.cancel()
        remoteConnectionTask = nil
        remoteConnectionSnapshot.invalidate()
        connectionsLoaded = false
    }

    var remoteConnectionControlIssue: String? {
        guard available, isPresentedService else { return L("服务离线，连接状态未知。") }
        if remoteConnectionAccessIssue == .permissionRequired {
            return L("管理连接需要完整登记和管理员令牌。")
        }
        guard remoteConnectionControlProxySupported, hasSharedCapability(RemoteConnectionAction.capability),
              remoteConnectionAccessIssue == nil else {
            return L("请更新两端 daemon 后管理保持连接。")
        }
        if gate?.paused == true { return L("执行已暂停") }
        return nil
    }

    func remoteConnectionPlan(_ action: RemoteConnectionAction, matching host: Host) -> RemoteConnectionPlan? {
        guard remoteConnectionControlIssue == nil,
              action.isAvailable(for: remoteConnectionState.statuses[host.name]),
              !remoteConnectionSubmitting.contains(host.name),
              let service = remoteServiceName, let hostRevision, let route = sharedHostRoute(host.name),
              !host.changesConnection(from: route.host) else { return nil }
        return .init(action: action, service: service, instance: instanceToken, revision: hostRevision, route: route)
    }

    private func isCurrentConnectionPlan(_ plan: RemoteConnectionPlan) -> Bool {
        isPresentedService && available
            && plan.matches(service: remoteServiceName, instance: instanceToken, revision: hostRevision,
                            route: sharedHostRoute(plan.host))
    }

    func submitRemoteConnection(_ plan: RemoteConnectionPlan) {
        let host = plan.host
        guard isPresentedService, remoteServiceName == plan.service, instanceToken == plan.instance,
              !remoteConnectionSubmitting.contains(host) else { return }
        guard isCurrentConnectionPlan(plan), remoteConnectionControlIssue == nil,
              plan.action.isAvailable(for: remoteConnectionState.statuses[host]),
              let daemon, daemon.remoteWorkflow?.alias == plan.service,
              revision == plan.revision else {
            remoteConnectionFeedback[host] = .refused(remoteConnectionControlIssue
                ?? L("主机连接配置已变化，请重新选择目标。"))
            refreshRemoteConnections()
            return
        }

        remoteConnectionSubmitting.insert(host)
        remoteConnectionFeedback[host] = .submitting
        let attempt = plan.action == .disconnect ? nil : beginRecentSSHAttempt(host)
        Task { [weak self] in
            guard let self else { return }
            var outcome = RecentSSHFailures.Outcome.ignored
            defer {
                remoteConnectionSubmitting.remove(host)
                finishRecentSSHAttempt(attempt, with: outcome, instance: plan.instance)
            }
            let feedback: RemoteConnectionFeedback
            do {
                try await verifySharedHostRoutes([plan.route], revision: plan.revision)
                guard isCurrentConnectionPlan(plan), remoteConnectionControlIssue == nil else {
                    throw DaemonError(message: remoteConnectionControlIssue
                        ?? L("主机连接配置已变化，请重新选择目标。"))
                }
                refresh([.approvals, .gate])
                let result = try await daemon.mutateDefinitive(Acknowledgment.self, plan.path,
                    method: "POST", body: plan.body, revision: plan.revision, timeout: 610)
                guard result.ok else {
                    throw DaemonError(message: L("服务未确认连接操作。"), kind: .resultUnknown)
                }
                feedback = .accepted(plan.action)
                if !Task.isCancelled { outcome = .connected }
            } catch {
                feedback = RemoteConnectionFeedback.failure(error)
                if !Task.isCancelled { outcome = RecentSSHFailures.retainedOutcome(error) }
            }
            guard instanceToken == plan.instance, hostRevision == plan.revision else { return }
            remoteConnectionFeedback[host] = feedback
            invalidateRemoteConnections()
            if isPresentedService { refresh([.connections, .approvals, .gate]) }
        }
    }

    /// Cached proxy list for the read-only overview and topology views.
    /// Read with the other snapshots; an old daemon without `/proxies` leaves
    /// it empty rather than failing the refresh.
    private(set) var proxies: [HostProxy] = [] {
        didSet { reconcileRecentSSHFailures() }
    }
    private(set) var proxiesLoaded = false
    @ObservationIgnored private var remoteSnapshotReadID = UUID()
    private(set) var remoteOverviewApprovalsLoaded = false

    var remoteObservationAddress: String? {
        guard let remoteServiceName else { return nil }
        return parentWorkflow?.registry?.entries.first { $0.alias == remoteServiceName }?.origin
    }

    var remoteOverviewAuditAvailable: Bool {
        remoteServiceName != nil && available && isPresentedService && remoteOperationsSupported
    }
    /// Activity page segment requested through navigation (palette, overview
    /// cards). The page still renders the same segments; this only selects one.
    var activitySection: TunnelSection = .events
    var sharedJobsSection: SharedJobsSection = .exec
    var mcpTaskLocation: McpTaskLocation?
    /// Requests the main window switch to an existing page (palette, sidebar
    /// menu). The window consumes it immediately; nothing new is navigated to.
    var mainPageRequest: ConsolePage?
    let review = ReviewStore()
    let approvalPolicies = ApprovalPolicyStore()
    let auditMaintenance = AuditMaintenanceController()
    let credentials = CredentialStore()
    let snippets = SnippetStore()
    let tunnels = TunnelStore()
    /// Daemon-owned persistent PTY sessions and resident shells. Its own store
    /// because their identity and lifetime are the daemon's, not this app's:
    /// nothing here is derived from a host alias.
    let sessions = SessionStore()
    /// System notifications for approvals and anomalies. Off until the user
    /// turns them on; nothing here can decide an approval.
    let notifier = SystemNotifier()
    /// The broadcast sheet's state. One instance so the toolbar and the system
    /// menu open the same sheet with the same target set.
    let broadcast: BroadcastModel
    /// Set while the broadcast sheet is up, so the view can present it.
    var broadcastPresented = false
    var remoteSnippetsPresented = false
    /// Mirrors MainWindow's command palette overlay so `⌘W` dismisses the
    /// palette before touching the terminal pane underneath.
    var isCommandPaletteOpen = false
    @ObservationIgnored var dismissCommandPalette: (() -> Void)?
    /// A tapped notification asking a panel to reveal one record.
    ///
    /// Set by the window's `locate(route)`, consumed by the panel that can show
    /// it. It carries an id, never an action: the receiving view only scrolls and
    /// highlights.
    var locateRequest: LocateRequest?
    /// What happened to the last locate request, so the window can say so.
    private(set) var locateNotice: String?

    // MARK: - Agent integration (PM11 · PM12 · PM13)

    /// The approval posture. One value, read and written through this property, so
    /// the approval sidebar and the settings page cannot disagree.
    private(set) var approvalMode = ApprovalModeState()
    /// The posture the user asked for and confirmed, while the write is in flight.
    /// Kept separate from `approvalMode.mode` so the UI shows "changing to X"
    /// rather than pretending X is already in force.
    private(set) var approvalModeTarget: ApprovalMode?
    /// Bumped whenever the connected daemon instance or connection lifetime
    /// changes. Views watch it to dismiss pending confirmations; plans also freeze
    /// the internal `generation` so model-layer execution rejects stale ones.
    private(set) var instanceToken = UUID()

    /// Settings → Agent 集成: MCP clients, CLI on PATH, Agent Skills. Its own store
    /// so the three sections keep three independent states, and so a failed read in
    /// one never blanks another.
    let integrations = AgentIntegrationStore()
    /// Settings → 同步与配置: local snapshots, templates, team export/import and
    /// SSH config sync (PM18).
    let configSync = ConfigSyncStore()
    /// Settings → 同步与配置 → WebDAV: the desktop encrypted backup (PM19).
    let webdav = WebDavStore()
    /// Settings → 录制: the opt-in recording switch and local recordings (PM20).
    let recordings = RecordingStore()
    /// The single read-only recording playback window (PM20).
    @ObservationIgnored let recordingPlayer = RecordingPlayerCoordinator()
    /// Activity → 容器: read-only container discovery (PM21).
    let containers = ContainerStore()
    /// Settings → 连接/安全/通知/终端: algorithm prefs, redaction rules,
    /// webhook and terminal highlight rules (PM22).
    let rules = RulesStore()
    /// The copy → `/redact/clipboard` → pasteboard pipeline shared by every
    /// terminal pane (PM22 E).
    let clipboard = ClipboardCopyCenter()
    /// Settings → 诊断: app.log tail, export and clear (PM23 A).
    let diagnostics = DiagnosticsLog()
    let recovery = NativeRecovery()
    /// Selected settings tab; onboarding and help entries can jump to one.
    var settingsSection: SettingsSection = .diagnostics
    var monitoringSection: ServiceMonitorSection = .current

    /// Whether the daemon advertises one of this batch's capabilities.
    func supports(_ capability: AgentCapability) -> Bool {
        available && hostCapabilities.contains(capability.rawValue)
    }
    var authenticating: Bool {
        quickTerminal.session?.isOpening == true || tabs.sessions.contains { $0.isOpening } || !openingConnections.isEmpty
    }
    private var openingConnections = Set<String>()
    var approvals: [Approval] {
        let managedIDs = privilegeTaskScope == nil ? [] : credentials.privilege.ownedApprovalIDs
        return review.pending.filter { !managedIDs.contains($0.id) }
    }

    var privilegeHostAdapter: (any HostPrivilegeAdapter)?
    var privilegeTaskAdapter: (any PrivilegeTaskAdapter)?

    private func privilegeScope(requiring capabilities: [String]) -> PrivilegeDesktopScope? {
        // The v1 desktop management boundary is the local daemon.
        guard remoteServiceName == nil, available, isPresentedService, let revision = hostRevision,
              let health = daemonHealth, let instance = health.instanceId, !instance.isEmpty,
              capabilities.allSatisfy(health.supports) else { return nil }
        return .init(workspace: instanceToken, revision: revision, daemonInstanceID: instance)
    }

    var hostContextRefresh = UUID()
    var hostContextSyncRefresh = UUID()
    func hostContextDidChange() {
        hostContextRefresh = UUID()
        if let revision { noteLocalWebDavChange(revision: revision) }
    }

    var hostContextScope: HostContextScope? {
        guard remoteServiceName == nil, available, isPresentedService,
              let revision = hostRevision, let health = daemonHealth,
              let instance = health.instanceId, !instance.isEmpty else { return nil }
        let context = health.supports(HostContextScope.contextCapability)
        let memory = health.supports(HostContextScope.memoryCapability)
        guard context || memory else { return nil }
        return .init(workspace: instanceToken, revision: revision, instance: instance,
                     context: context, memory: memory)
    }

    func hostContextAPI(for scope: HostContextScope) -> HostContextAPI? {
        guard scope == hostContextScope, let daemon else { return nil }
        return .init(daemon: daemon, scope: scope)
    }

    var privilegeHostScope: PrivilegeDesktopScope? {
        guard privilegeHostAdapter != nil, canWriteHosts, canEditCredentials,
              daemonHealth?.instanceId.flatMap(UUID.init(uuidString:)) != nil else { return nil }
        return privilegeScope(requiring: [PrivilegeCapability.hosts])
    }

    var privilegeTaskScope: PrivilegeDesktopScope? {
        guard privilegeTaskAdapter != nil,
              daemonHealth?.privilegeMethods?.contains(where: {
                  PrivilegeOperationPlan.Identity.Method(rawValue: $0) != nil
              }) == true else { return nil }
        return privilegeScope(requiring: [PrivilegeCapability.execute, PrivilegeCapability.prompts])
    }

    var privilegePendingCount: Int {
        let model = credentials.privilege
        guard let scope = privilegeTaskScope, model.scope == scope, model.isCurrent else { return 0 }
        let now = Date.now
        return model.rows.filter { row in
            if let approval = row.pendingApproval(in: scope) {
                return approval.expiresAt > now && model.feedback(for: approval) == nil
            }
            if let prompt = row.pendingPrompt(in: scope) {
                return row.deadline(for: prompt) > now && model.feedback(for: prompt) == nil
            }
            return false
        }.count
    }

    var reviewPendingCount: Int { approvals.count + privilegePendingCount }

    func observePrivilegeTasks(in scope: PrivilegeDesktopScope?) async {
        let model = credentials.privilege
        guard privilegeTaskScope == scope, !Task.isCancelled else { return }
        model.bind(scope)
        guard let scope, let adapter = privilegeTaskAdapter else { return }
        while !Task.isCancelled, privilegeTaskScope == scope, privilegeTaskAdapter === adapter {
            let updated = await model.refresh(in: scope, adapter: adapter) {
                self.privilegeTaskScope == scope && self.privilegeTaskAdapter === adapter
            }
            if updated {
                for row in model.rows {
                    guard !Task.isCancelled, privilegeTaskScope == scope else { return }
                    if let prompt = row.pendingPrompt(in: scope), row.deadline(for: prompt) > .now,
                       model.feedback(for: prompt) == nil {
                        await notifier.notifyPrivilegeTask(row.id, scope: scope)
                    } else if let approval = row.pendingApproval(in: scope), approval.expiresAt > .now,
                              model.feedback(for: approval) == nil {
                        await notifier.notifyPrivilegeTask(row.id, scope: scope, waitingApproval: true)
                    }
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    func locatePrivilegeTask(_ route: SystemNotifier.Route) async -> Bool {
        guard route.kind == .privilege, let scope = privilegeTaskScope, let adapter = privilegeTaskAdapter,
              route.revision == scope.revision, route.daemonInstanceID == scope.daemonInstanceID else { return false }
        let model = credentials.privilege
        guard await model.refresh(in: scope, adapter: adapter, stillCurrent: {
            self.privilegeTaskScope == scope && self.privilegeTaskAdapter === adapter
        }) else { return false }
        return model.locate(route.id, in: scope)
    }
    let approvalFeedback: ApprovalDecisionFeedback
    @ObservationIgnored private var remoteApprovalFeedbackIssues: [String: ApprovalDecisionFeedback.IssueStore] = [:]

    func approvalFeedbackContext(page: String, activity: TunnelSection? = nil) -> ApprovalFeedbackContext {
        ApprovalFeedbackContext(page: page, activity: activity, selectedHost: selected,
                                terminal: terminal?.id, workspaceInstance: instanceToken)
    }
    private(set) var decisions = Set<String>()
    private var uncertainDecisionIDs = Set<String>()
    var uncertainApprovals: Set<String> {
        uncertainDecisionIDs.union(approvalFeedback.unconfirmedRequests(service: remoteServiceName, revision: hostRevision))
    }
    private(set) var checkingApprovals = Set<String>()
    private(set) var connectionRequests = Set<String>()
    private(set) var gateChanging = false
    private(set) var gate: Gate?
    let tabs = TerminalTabs()
    let quickTerminal = QuickTerminalWindow()
    let workRecovery = WorkRecovery()
    var recoveredSnippet: SnippetWorkDraft?
    @ObservationIgnored let execution = ExecutionCoordinator()
    @ObservationIgnored let sharedFiles = SharedFileWindows()
    @ObservationIgnored let fileBrowser = IndependentFilesWindow()
    @ObservationIgnored let backgroundFileTransfers = BackgroundFileTransfers()
    var browserRecoveryScope: StreamRecoveryScope? { streamRecoveryScope }
    /// F27: remote text editor drafts owned by Workspace, so pane switches,
    /// collapsed drawers and main-window hiding never drop unsaved drafts.
    @ObservationIgnored let remoteEditors = RemoteEditorStore()
    @ObservationIgnored let managedFileBatches = ManagedFileBatches()
    let directoryQueueRecovery = DirectoryQueueRecovery()

    var directoryQueueInstance: String? { daemonHealth?.instanceId }

    var matchesDirectoryQueueProfile: Bool {
        if remoteServiceName != nil { return true }
        guard let profile = directoryQueueRecovery.profile else { return true }
        guard let path = daemonConfigDir else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == profile.path
    }
    /// The single Playbooks window (PM14). One coordinator, so the menu, a host's
    /// context menu and any future entry point all focus the same window instead
    /// of opening a second editor over the same playbook.
    @ObservationIgnored let playbooks = PlaybooksCoordinator()
    /// The single read-only connection topology window (PM24).
    @ObservationIgnored let topology = TopologyCoordinator()
    /// Last time the daemon was reachable, so an offline overview can show when
    /// its last snapshot was taken.
    private(set) var lastOnlineAt: Date?
    var terminal: TerminalSession? { tabs.current }
    private(set) var available = false
    private(set) var daemonHealth: Health?
    private var remoteSessionUsageProxy = false
    private var remoteEventProxy = false
    private var registeredNotificationAccessEpoch = UUID()
    @ObservationIgnored private weak var registeredNotifier: SystemNotifier?
    @ObservationIgnored private var remoteEventTask: Task<Void, Never>?
    private(set) var eventStreamOnline = false
    private var systemConnectionRecovery: SystemConnectionRecovery<Section>?
    var systemConnectionRecoveryTitle: String? { systemConnectionRecovery?.title }
    var systemConnectionNeedsCheck: Bool {
        systemConnectionRecovery.map { $0.phase != .verified } ?? false
    }
    private(set) var status = L("正在查找本地 daemon…")
    /// The last successful `/health` this window bound to. Diagnostics shows
    /// its version/PID/config dir even when an old daemon omits capabilities.
    var daemonVersion: String? { available ? daemonHealth?.version : nil }
    var daemonPID: Int? { available ? daemonHealth?.pid : nil }
    var daemonConfigDir: String? { available ? daemonHealth?.configDir : nil }
    /// True only after a `/hosts` read succeeded. A failed read or a daemon
    /// that is still loading is never mistaken for "no hosts yet".
    private(set) var hostsLoaded = false
    private(set) var hostsReadError: String?
    /// First-use onboarding appears only when a successful host read returned
    /// an empty list while the daemon is online.
    var hostSidebarState: HostSidebarState {
        HostSidebarState.resolve(available: available, status: status, hostsLoaded: hostsLoaded,
                                 hostsReadError: hostsReadError, hostCount: hosts.count)
    }
    var isFirstUse: Bool { hostSidebarState == .empty }
    /// Read-only daemon lifecycle feedback for the diagnostics page.
    private(set) var lifecycleBusy = false
    private(set) var lifecycleNotice: String?
    private(set) var lifecycleError: String?
    /// Actual local daemon address derived from the same environment the
    /// daemon client uses. The console URL never carries a token.
    var daemonAddress: String { (try? DaemonSettings())?.address ?? "127.0.0.1:7722" }
    var consoleURL: URL? { DiagnosticsReport.consoleURL() }
    var consoleAddress: String? { consoleURL?.absoluteString }
    private(set) var syncedAt: Date?
    private(set) var eventError: String?
    private(set) var refreshError: String?
    private(set) var actionError: String?
    private(set) var actionNotice: String?
    private(set) var navigationBlock: String?
    @ObservationIgnored private var navigationExpiry: Task<Void, Never>?

    func noteNavigationBlock(_ message: String) {
        navigationExpiry?.cancel()
        navigationBlock = message
        navigationExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.navigationBlock = nil
        }
    }

    func clearNavigationBlock() {
        navigationExpiry?.cancel()
        navigationBlock = nil
    }

    private(set) var discovering = false

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var lifecycleID: UUID?
    var hasActiveLifecycleForTest: Bool { lifecycle != nil }
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var auditTask: Task<Void, Never>?
    @ObservationIgnored let overviewAudit = OverviewAuditStore()
    @ObservationIgnored private var pendingRefresh = Set<Section>()
    @ObservationIgnored private var readErrors = [Section: String]()
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var auditRequested = false
    @ObservationIgnored private var gateAwaitingSnapshot = false

    private enum Section: CaseIterable { case approvals, gate, hosts, connections, groups, proxies }

    init(daemon: Daemon? = nil, broadcast: BroadcastModel = BroadcastModel(),
         approvalFeedback: ApprovalDecisionFeedback = ApprovalDecisionFeedback()) {
        self.daemon = daemon
        self.broadcast = broadcast
        self.approvalFeedback = approvalFeedback
        if daemon?.remoteWorkflow == nil {
            privilegeHostAdapter = LocalHostPrivilegeAdapter(workspace: self)
        }
        execution.attach(self)
        remoteEditors.attach(self)
        playbooks.attach(self)
        topology.attach(self)
        recordingPlayer.attach(self)
        configSync.onConfigChanged = { [weak self] in self?.configDidChange() }
        webdav.onConfigChanged = { [weak self] in self?.configDidChange() }
        webdav.dataset.onLocalChange = { [weak self] in self?.webDavDatasetDidChange() }
        tunnels.onConfigurationChanged = { [weak self] revision in
            self?.noteLocalWebDavChange(revision: revision)
        }
        rules.onHighlightRulesChanged = { [weak self] in self?.applyHighlightRulesToTerminals() }
        clipboard.redact = { [weak self] text in
            guard let self else {
                throw DaemonError(message: L("本地服务不可用：复制脱敏未执行。"), kind: .diagnostic)
            }
            return try await self.redactClipboard(text)
        }
        containers.bindLauncher(ContainerTerminalLauncher.forBundle())
    }

    /// Test/render seeding for the read-only overview and topology models.
    /// Never used by the shipped client: it sets the same fields a real daemon
    /// refresh would populate, without opening any connection or network call.
    func seedForTest(hosts: [Host] = [], connections: [Connection] = [], proxies: [HostProxy] = [],
                     approvals: [Approval] = [], gate: Gate? = nil, online: Bool = true,
                     hostsLoaded: Bool = true, streamOnline: Bool = false,
                     version: String = "0.6.0", capabilities: Set<String> = [],
                     rules: [ForwardRule] = [], stats: [ForwardStats] = [],
                     tunnelCapability: TunnelCapability = .live,
                     recoveryIdentity: (profile: String, instance: String)? = nil,
                     privilegeMethods: [String]? = nil) {
        self.hosts = hosts
        self.connections = connections
        self.connectionsLoaded = online
        self.proxies = proxies
        self.proxiesLoaded = true
        review.replaceApprovals(approvals)
        self.gate = gate
        hostCapabilities = capabilities
        self.hostsLoaded = hostsLoaded
        hostsReadError = nil
        eventStreamOnline = streamOnline
        if online {
            available = true
            hostRevision = UUID()
            daemonHealth = Health(ok: true, version: version, pid: 4242,
                                  configDir: recoveryIdentity?.profile ?? "/tmp/agent2ssh-seed",
                                  capabilities: Array(capabilities), revision: recoveryIdentity.map { _ in UUID() },
                                  instanceId: recoveryIdentity?.instance, privilegeMethods: privilegeMethods)
            revision = daemonHealth?.revision
            lastOnlineAt = .now
            syncedAt = .now
        } else {
            available = false
            daemonHealth = nil
        }
        if !rules.isEmpty || tunnelCapability != .unsupported {
            tunnels.seedForTest(rules: rules, capability: tunnelCapability, stats: stats)
        }
    }

    /// In-memory registered-service fixture for navigation and confirmation tests.
    func seedRegisteredPresentationForTest(alias: String, workflow: RemoteWorkflowStore,
                                           settingsAllowed: Bool, trustedTransport: Bool,
                                           terminalAllowed: Bool = true) {
        remoteAllowsTerminal = terminalAllowed
        remoteRoutes = hosts.reduce(into: [:]) { routes, host in
            routes[host.name] = SharedHostRoute(alias: host.name, hosts: hosts, proxies: proxies)
        }
        remoteServiceName = alias
        parentWorkflow = workflow
        extendedSettingsProxy = hasSharedCapability("remote.workflow.extended_settings")
        remoteServiceSettingsAllowed = settingsAllowed
        remoteServiceSettingsTrusted = settingsAllowed && trustedTransport
        workflow.seedActiveForTest(self)
    }

    @ObservationIgnored private var streamRecoveryScope: StreamRecoveryScope?

    var remoteFileServiceBinding: String? {
        daemon?.remoteWorkflow.map { RemoteTextEncoding.sha256Hex(Data($0.prefix.utf8)) }
    }

    var remoteMetricsSupported: Bool {
        remoteServiceName != nil && isPresentedService && available && remoteOperationsSupported
    }

    func paletteMonitorBinding(_ scope: RemotePaletteScope) -> ServiceMonitorBinding? {
        guard scope.matches(self), remoteMetricsSupported, let health = daemonHealth,
              let (daemon, revision) = try? executionService() else { return nil }
        return ServiceMonitorBinding(daemon: daemon, health: health, revision: revision, localRevision: revision)
    }

    func paletteHealthCollectionOptions(_ scope: RemotePaletteScope, service: ServiceMonitorService) throws
        -> HealthCollectionOptions {
        guard let alias = remoteServiceName, service == .remote(alias), let binding = paletteMonitorBinding(scope),
              let route = binding.daemon.remoteWorkflow else { throw HealthCollectionIssue.changed }
        guard binding.health.supports(ServiceMonitorAPI.healthCollectionCapability) else {
            throw HealthCollectionIssue.unsupported
        }
        let targets = hosts.compactMap { sharedHostRoute($0.name).map(HealthCollectionOptions.Target.init) }
            .sorted { $0.id < $1.id }
        return HealthCollectionOptions(service: service, binding: binding, registry: route.registry, targets: targets)
    }

    func verifyPaletteMonitorService(_ scope: RemotePaletteScope) async throws {
        guard scope.matches(self), let (daemon, revision) = try? executionService() else {
            throw ServiceMonitorIssue.changed
        }
        _ = try await daemon.verifyReviewBinding(revision: revision)
        guard !Task.isCancelled, scope.matches(self) else { throw ServiceMonitorIssue.changed }
    }

    func monitorLocalBinding() -> ServiceMonitorBinding? {
        guard remoteServiceName == nil, let health = daemonHealth,
              let (daemon, revision) = try? executionService() else { return nil }
        return ServiceMonitorBinding(daemon: daemon, health: health, revision: revision, localRevision: revision)
    }

    func remoteWorkspace(alias: String, registry: String) async throws -> Workspace {
        let (local, revision) = try executionService()
        guard remoteServiceName == nil, hostCapabilities.contains("remote.workflow") else {
            throw DaemonError(message: L("本地 daemon 需要更新后才能连接远程工作流。"))
        }
        let (client, binding) = try await local.bindRemoteWorkflow(alias: alias, registry: registry,
                                                                   revision: revision)
        let origin = remoteWorkflow.registry?.entries.first { $0.alias == alias }?.origin ?? registry
        let recoverySource = [alias, origin, binding.health.configDir].joined(separator: "\u{0}")
        let issues = remoteApprovalFeedbackIssues[recoverySource] ?? ApprovalDecisionFeedback.IssueStore()
        remoteApprovalFeedbackIssues[recoverySource] = issues
        let workspace = Workspace(daemon: client, approvalFeedback: ApprovalDecisionFeedback(issueStore: issues))
        workspace.remoteEditors.inheritRecovery(remoteEditors.recovery)
        workspace.remoteServiceName = alias
        workspace.parentWorkflow = remoteWorkflow
        workspace.webDavDatasetIdentity = "remote\u{0}" + recoverySource
        workspace.status = L("远程服务 · \(alias)")
        workspace.remoteAllowsTerminal = binding.terminal
        workspace.remoteSessionUsageProxy = hostCapabilities.contains("remote.workflow.session_usage")
        workspace.extendedSettingsProxy = hostCapabilities.contains("remote.workflow.extended_settings")
        workspace.remoteEventProxy = hostCapabilities.contains("remote.workflow.events")
        workspace.registeredNotifier = notifier
        workspace.remoteContainerPTY = binding.containerTerminal == true
        workspace.remoteContainerProxy = hostCapabilities.contains("remote.workflow.container_actions")
        workspace.remoteApprovalRewriteProxy = hostCapabilities.contains("remote.workflow.approval_rewrite")
        workspace.remoteConnectionProxySupported = hostCapabilities.contains("remote.workflow.management")
        workspace.remoteConnectionControlProxySupported = hostCapabilities.contains(RemoteConnectionAction.capability)
        try workspace.adoptRemote(binding)
        workspace.configureWorkRecovery(profile: workRecovery.profile, remoteKey: recoverySource)
        if let profile = workRecovery.profile {
            workspace.streamRecoveryScope = StreamRecoveryScope(
                profile: profile, service: RemoteTextEncoding.sha256Hex(Data(recoverySource.utf8)))
        }
        return workspace
    }

    private func adoptRemote(_ binding: RemoteWorkflowBinding) throws {
        let safeCapabilities = Set([
            "sftp.terminal.read", "redact.clipboard", "exec.tasks",
            "exec.multi_grouped", "exec.multi_tasks", "exec.multi_task_receipts",
            "exec.tasks.batch_lookup",
        ])
        var capabilities = Set(binding.health.capabilities ?? []).intersection(safeCapabilities)
        if binding.terminalBoundRoute == true { capabilities.insert("terminal.bound_route") }
        if binding.files {
            capabilities.insert("sftp.terminal")
            capabilities.formUnion(binding.fileExtensions ?? [])
        }
        try adoptRemoteInventory(RemoteWorkflowInventory(hosts: binding.hosts, routes: binding.routes))
        hostCapabilities = capabilities
        hostRevision = binding.health.revision
        revision = binding.health.revision
        daemonHealth = binding.health
        remoteApprovalRecoveryOrigin = binding.management == true ? binding.approvalRecoveryOrigin : nil
        available = true
        syncedAt = .now
        lastOnlineAt = .now
        remoteOperationsUpgradeRequired = binding.nonFile == nil ||
            binding.health.capabilities?.contains("remote.workflow.non_file") != true
        configureRemoteOperations(binding.nonFile == true)
        configureRemoteManagement(binding.management, sensitive: binding.privateManagement == true, health: binding.health)
        remoteExchangeTreeAllowed = binding.managedExchangeTree == true
        remoteBatchPreviewAllowed = binding.managedBatchPreview == true
        configureAdvancedWorkflow(binding.advanced == true)
        configureRemoteServiceManagement(binding.serviceManagement == true,
                                         trusted: binding.trustedServiceManagement == true, health: binding.health)
        configureRemoteServiceSettings(binding.serviceSettings == true,
                                       trusted: binding.trustedServiceManagement == true, health: binding.health,
                                       webDavDataset: binding.webdavDatasetV2 == true)
    }

    private var remoteExchangeTreeAllowed = false
    private var remoteBatchPreviewAllowed = false
    private var remoteApprovalRewriteProxy = false

    private func configureAdvancedWorkflow(_ permitted: Bool) {
        let capabilities = Set(daemonHealth?.capabilities ?? [])
        let filesAndExecution: Set<String> = [
            "remote.workflow.advanced", "sftp.content", "sftp.content.bound_route",
            "sftp.batch", "sftp.batch.bound_route", "sftp.batch.stop_on_error",
        ]
        let transfers: Set<String> = ["sftp.managed_transfers", "sftp.managed_exchange",
                                      ManagedFileCopyLocation.sameHostCapability]
        let tree = "sftp.managed_exchange_tree"
        let preview = ManagedFilePlanner.previewCapability
        var refreshed = hostCapabilities.subtracting(filesAndExecution.union(transfers).union([tree, preview]))
        if permitted, capabilities.contains("remote.workflow.advanced") {
            refreshed.formUnion(capabilities.intersection(filesAndExecution))
            if capabilities.contains("remote.workflow.managed_transfers") {
                refreshed.formUnion(capabilities.intersection(transfers))
                if remoteExchangeTreeAllowed, capabilities.contains(tree) { refreshed.insert(tree) }
                if remoteBatchPreviewAllowed, capabilities.contains(preview) { refreshed.insert(preview) }
            }
        }
        if refreshed != hostCapabilities { hostCapabilities = refreshed }
    }

    var canUseIndependentFileTools: Bool {
        remoteServiceName == nil ? remoteWorkflow.active == nil : supportsShared("remote.workflow.advanced")

    }

    private(set) var remoteServiceTransportTrusted = false
    var remoteApprovalRecoveryRequested = false
    private var remoteApprovalRecoveryOrigin: String?

    private func configureRemoteServiceManagement(_ allowed: Bool, trusted: Bool, health: Health) {
        let capabilities: Set<String> = ["remote.workflow.service_management", "containers.discover",
                                         "containers.capture-target", "netcatty.import", "netcatty.incremental"]
        var updated = hostCapabilities.subtracting(capabilities)
        if allowed, health.supports("remote.workflow.service_management") {
            updated.formUnion(capabilities.intersection(health.capabilities ?? []))
        }
        if hostCapabilities != updated { hostCapabilities = updated }
        remoteServiceTransportTrusted = allowed && trusted
        if updated.contains("remote.workflow.service_management"), let revision {
            containers.bind(self, revision: revision, capabilities: updated)
        } else {
            containers.reset()
        }
    }

    private var extendedSettingsProxy = false
    private var remoteServiceSettingsAllowed = false

    private var extendedSettingsNegotiated: Bool {
        remoteServiceSettingsTrusted && extendedSettingsProxy &&
            daemonHealth?.supports("remote.workflow.extended_settings") == true
    }

    var supportsExtendedSettings: Bool {
        remoteServiceSettingsAvailable && isPresentedService && extendedSettingsNegotiated
    }

    private(set) var remoteServiceSettingsTrusted = false

    var remoteServiceSettingsAvailable: Bool {
        remoteServiceName != nil && available && remoteServiceSettingsAllowed
    }

    private var webDavDatasetIdentity: String?

    private func configureRemoteServiceSettings(_ allowed: Bool, trusted: Bool, health: Health,
                                                webDavDataset: Bool) {
        let warmHighlights = !remoteServiceSettingsTrusted
        remoteServiceSettingsAllowed = allowed && health.supports("remote.workflow.service_settings")
        remoteServiceSettingsTrusted = remoteServiceSettingsAllowed && trusted
        let settingsRevision = remoteServiceSettingsAllowed ? revision : nil
        let trustedRevision = remoteServiceSettingsTrusted ? revision : nil
        // The stores belong to this Workspace. A service switch stops this
        // workspace and invalidates its drafts, confirmations and replays.
        let capabilities = Set(health.capabilities ?? [])
        let allowedConfig: Set<String> = extendedSettingsNegotiated
            ? ["config.snapshots", "config.templates", "remote.workflow.extended_settings"]
            : ["config.snapshots"]
        configSync.bind(self, revision: settingsRevision, capabilities: capabilities.intersection(allowedConfig))
        configureRemoteCredentials(health: health)
        webdav.bind(self, revision: trustedRevision, capabilities: capabilities, requiresExpectedTarget: true)
        let datasetRevision = webDavDataset && health.supports(DaemonWebDavDatasetAPI.capability) ? trustedRevision : nil
        let datasetService = datasetRevision.flatMap { revision in
            daemon.map { DaemonWebDavDatasetAPI(daemon: $0, revision: revision) }
        }
        webdav.bindDataset(datasetService, revision: datasetRevision, identity: webDavDatasetIdentity,
                            isLocal: false) { [weak self] in
            self?.isPresentedService == true && self?.remoteServiceSettingsTrusted == true
        }
        recordings.bind(self, revision: trustedRevision)
        rules.bind(self, revision: settingsRevision, capabilities: capabilities)
        if remoteServiceSettingsTrusted && warmHighlights {
            Task { [weak self] in await self?.rules.loadHighlightRulesForRendering() }
        }
    }

    func settingsConfirmation(_ message: String) -> String {
        guard let service = remoteServiceName else { return message }
        return L("所选远程服务：\(service)") + "\n\n" + message
    }

    private func settingsRequestTimeout(_ timeout: TimeInterval) -> TimeInterval {
        remoteServiceName == nil ? timeout : max(timeout + 10, 55)
    }

    private func settingsMutation<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, daemon: Daemon, method: String,
        body: (any Encodable & Sendable)? = nil, query: [URLQueryItem] = [],
        revision: UUID, timeout: TimeInterval
    ) async throws -> T {
        do {
            return try await daemon.mutateDefinitive(type, path, method: method, body: body, query: query,
                                                    revision: revision, timeout: settingsRequestTimeout(timeout))
        } catch var error as DaemonError where error.code == "remote_service_receipt_unknown" {
            error.kind = .resultUnknown
            throw error
        }
    }

    var remoteManagementSupported: Bool { hostCapabilities.contains("remote.workflow.management") }

    var canReadRegisteredHostGroups: Bool {
        remoteServiceName != nil && available && isPresentedService && remoteManagementSupported
    }

    func refreshRegisteredHostGroups() {
        guard canReadRegisteredHostGroups else { return }
        refresh([.groups])
    }

    var remoteManagementUnavailableMessage: String {
        if daemonHealth?.supports("remote.workflow.management") != true {
            return L("请更新远程服务后使用远程管理。")
        }
        return L("远程管理需要完整登记和管理员令牌，并要求两端 daemon 支持远程管理。")
    }

    private func configureRemoteManagement(_ allowed: Bool?, sensitive: Bool, health: Health) {
        let capabilities: Set<String> = [
            "remote.workflow.management", "hosts.write", "hosts.remove_by_name", "hosts.import_path",
            "hosts.fingerprint", "host-groups.write", "proxies.write", "known-hosts.import",
            "approval.mode", "approval.policy_editor",
        ]
        let privateCapabilities: Set<String> = ["remote.workflow.private_management", "keys.manage", "keys.delete"]
        let advertised = Set(health.capabilities ?? [])
        let previouslyManaged = remoteManagementSupported
        var next = hostCapabilities.subtracting(capabilities.union(privateCapabilities))
        next.remove(RemoteConnectionAction.capability)
        if allowed == true {
            next.formUnion(advertised.intersection(capabilities))
            if remoteConnectionControlProxySupported && advertised.contains(RemoteConnectionAction.capability) {
                next.insert(RemoteConnectionAction.capability)
            }
            if sensitive && advertised.contains("remote.workflow.private_management") {
                next.formUnion(advertised.intersection(privateCapabilities))
            }
        }
        if next != hostCapabilities { hostCapabilities = next }
        if previouslyManaged && !remoteManagementSupported {
            invalidateRemoteSnapshotReads()
            proxies = []
            proxiesLoaded = false
            if remoteOperationsSupported { refresh([.approvals, .gate]) }
        }
        let connectionIssue = RemoteConnectionSnapshot.State.accessIssue(
            proxySupported: remoteConnectionProxySupported,
            peerSupported: advertised.contains("remote.workflow.management"), permitted: allowed)
        if connectionIssue != remoteConnectionAccessIssue {
            invalidateRemoteConnections()
            remoteConnectionAccessIssue = connectionIssue
        }
        guard remoteManagementSupported else { return }
        refresh([.groups, .proxies])
    }

    var remoteOperationsSupported: Bool { hostCapabilities.contains("remote.workflow.non_file") }

    var remoteOperationsUnavailableMessage: String {
        if remoteOperationsUpgradeRequired {
            return L("请更新连接两端的 daemon 后使用远程自动化、会话和审阅。")
        }
        return L("当前远程登记或令牌的访问范围受限；自动化、会话和审阅需要完整服务访问权限。")
    }

    private func configureRemoteOperations(_ allowed: Bool) {
        let optionalCapabilities: Set<String> = [
            "remote.workflow.non_file", "playbooks.runtime_variables", "playbooks.runs",
            "playbooks.run_receipts", "playbooks.write", "playbooks.documents_checked",
            "playbooks.run_expected", "playbooks.dry_run_expected", "snippets.params",
            "forwards.stats", "forwards.control", "forwards.control.save_current",
            "local-environments.list", "local-environments.shells", "approval.notification_instance",
        ]
        if allowed && remoteSessionUsageProxy && daemonHealth?.supports("sessions.usage") == true {
            hostCapabilities.insert("sessions.usage")
        } else {
            hostCapabilities.remove("sessions.usage")
        }
        let previous = remoteOperationsSupported
        if allowed, let daemon, let revision {
            hostCapabilities.formUnion(Set(daemonHealth?.capabilities ?? []).intersection(optionalCapabilities))
            snippets.bind(daemon, revision: revision)
            if !previous { snippets.reload() }
            sessions.bind(daemon, revision: revision)
            tunnels.bind(daemon, revision: revision, capabilities: hostCapabilities)
            broadcast.bind(daemon, revision: revision)
            refresh([.approvals, .gate])
        } else if previous {
            registeredNotificationAccessEpoch = UUID()
            hostCapabilities.subtract(optionalCapabilities)
            invalidateRemoteSnapshotReads()
            snippets.reset()
            sessions.reset()
            tunnels.reset()
            broadcast.shutdown()
            review.reset()
            overviewAudit.reset()
            topology.clearReveal()
            remoteOverviewApprovalsLoaded = false
            gate = nil
        }
    }

    func refreshRemoteWorkflow() async throws {
        guard remoteServiceName != nil, let daemon, let revision else { return }
        let current = try await daemon.get(Health.self, "/health", revision: revision)
        guard self.revision == revision, !Task.isCancelled else { throw CancellationError() }
        guard current.instanceId == daemonHealth?.instanceId else {
            throw DaemonError(message: L("远程服务身份已变化。请重新选择。"), code: "remote_instance_changed")
        }
        let inventory = try await daemon.get(RemoteWorkflowInventory.self, "/access", revision: revision)
        guard self.revision == revision, !Task.isCancelled else { throw CancellationError() }
        try adoptRemoteInventory(inventory)
        var updated = current
        updated.revision = revision
        daemonHealth = updated
        available = true
        configureRemoteOperations(inventory.nonFile == true)
        updateRemoteEventStream()
        configureAdvancedWorkflow(inventory.advanced == true)
        configureRemoteManagement(inventory.management, sensitive: inventory.privateManagement == true, health: current)
        configureRemoteServiceManagement(inventory.serviceManagement == true,
                                         trusted: inventory.trustedServiceManagement == true, health: current)
        configureRemoteServiceSettings(inventory.serviceSettings == true,
                                       trusted: inventory.trustedServiceManagement == true, health: current,
                                       webDavDataset: inventory.webdavDatasetV2 == true)
        syncedAt = .now
        lastOnlineAt = .now
    }

    private func adoptRemoteInventory(_ inventory: RemoteWorkflowInventory) throws {
        let latestRoutes = try inventory.hostRoutes()
        let live = tabs.live + [quickTerminal.session].compactMap { $0 }
        for session in live where !session.isClosed {
            let before = remoteRoutes[session.host].map(RemoteEditorRoutePayload.init)
            let after = latestRoutes[session.host].map(RemoteEditorRoutePayload.init)
            if !inventory.hosts.contains(where: session.matches) || before != after {
                session.close()
                noteError(L("「\(session.host)」的远程 SSH 路由或访问范围已变化，请重新连接。"))
            }
        }
        if remoteRoutes.mapValues(RemoteEditorRoutePayload.init) != latestRoutes.mapValues(RemoteEditorRoutePayload.init) {
            invalidateRemoteConnections()
        }
        remoteRoutes = latestRoutes
        hosts = inventory.hosts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let selected, !hosts.contains(where: { $0.name == selected }) { self.selected = nil }
        hostsLoaded = true
    }

    var remoteEventsSupported: Bool {
        remoteServiceName != nil && available && remoteEventProxy && remoteOperationsSupported
    }

    // Each peer keeps its own review store. The shared notifier carries the
    // selected registration with any action needing attention.
    func updateRemoteEventStream() {
        guard remoteEventsSupported, let daemon, daemon.remoteWorkflow != nil,
              parentWorkflow?.active === self else {
            stopRemoteEventStream()
            return
        }
        guard remoteEventTask == nil else { return }
        remoteEventTask = Task { [weak self] in
            var delay = 500
            while !Task.isCancelled, self?.remoteEventsSupported == true {
                do {
                    let bytes = try await daemon.eventBytes()
                    defer { bytes.task.cancel() }
                    var parser = EventStreamParser()
                    for try await byte in bytes {
                        guard !Task.isCancelled else { return }
                        if let event = try parser.consume(byte) {
                            guard let self, self.remoteEventsSupported,
                                  self.parentWorkflow?.active === self else { return }
                            if event.eventType == "stream_connected" { delay = 500 }
                            self.recordRemoteEvent(event)
                        }
                    }
                    throw DaemonError(message: L("事件流已断开。"))
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    if self.eventStreamOnline { self.review.markGap() }
                    self.eventStreamOnline = false
                    self.eventError = error.localizedDescription
                }
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                delay = min(delay * 2, 8_000)
            }
        }
    }

    private func recordRemoteEvent(_ event: DaemonEvent) {
        guard review.record(event) else { return }
        if let scope = registeredNotificationScope, isPresentedService, remoteEventsSupported,
           let registeredNotifier, ActivityAttention.needsAttention(event) {
            let supportsActions = canReviewApprovalNotifications
            let routeHash = event.data?.host.flatMap { registeredNotificationHostHash($0) }
            Task { [weak self] in
                guard let self, self.registeredNotificationScope == scope, self.isPresentedService,
                      self.remoteEventsSupported else { return }
                await registeredNotifier.notifyRegisteredActivity(event, scope: scope, supportsActions: supportsActions,
                                                                  hostRouteHash: routeHash)
            }
        }
        switch event.eventType {
        case "stream_connected":
            eventStreamOnline = true
            eventError = nil
            refresh([.approvals, .gate])
        case "event_bus_lagged", "approval_requested", "approval_responded", "gate_changed":
            refresh([.approvals, .gate])
        default: break
        }
    }

    var registeredNotificationScope: RegisteredNotificationScope? {
        guard let service = remoteServiceName, let route = daemon?.remoteWorkflow, route.alias == service,
              let hostRevision else { return nil }
        return RegisteredNotificationScope(service: service, registry: route.registry, daemonInstance: route.instance,
                                           workspaceInstance: instanceToken, hostRevision: hostRevision,
                                           accessEpoch: registeredNotificationAccessEpoch)
    }

    func validateRegisteredNotification(_ route: SystemNotifier.Route) throws {
        try RegisteredNotificationSession.requireUnlocked()
        guard let scope = route.registeredScope else { throw RegisteredNotificationIssue.changedService }
        try scope.requireCurrent(registeredNotificationScope, presented: isPresentedService,
                                 available: available, permitted: remoteEventsSupported)
        if let hash = route.registeredHostRouteHash,
           route.host.flatMap({ registeredNotificationHostHash($0) }) != hash {
            throw RegisteredNotificationIssue.changedAccess
        }
    }

    private func registeredNotificationHostHash(_ alias: String) -> String? {
        sharedHostRoute(alias).map { FileDraftRecord.routeSHA256($0) }
    }

    private func verifyRegisteredNotification(_ route: SystemNotifier.Route) async throws -> Health {
        try validateRegisteredNotification(route)
        guard let daemon, let revision, revision == route.revision else {
            throw RegisteredNotificationIssue.changedService
        }
        let health: Health
        do {
            health = try await daemon.verifyReviewBinding(revision: revision)
            let inventory = try await daemon.get(RemoteWorkflowInventory.self, "/access", revision: revision)
            guard inventory.nonFile == true else { throw RegisteredNotificationIssue.changedAccess }
            if let alias = route.host, let hash = route.registeredHostRouteHash {
                guard let hostRoute = try inventory.hostRoutes()[alias],
                      FileDraftRecord.routeSHA256(hostRoute) == hash else {
                    throw RegisteredNotificationIssue.changedAccess
                }
            }
        } catch {
            throw RegisteredNotificationIssue.verificationFailure(error)
        }
        try Task.checkCancellation()
        try validateRegisteredNotification(route)
        return health
    }

    func locateRegisteredNotification(_ route: SystemNotifier.Route) async throws -> LocateRequest {
        let target: LocateRequest.Target
        switch route.kind {
        case .approval:
            let (_, _, rows) = try await registeredNotificationApproval(route)
            review.replaceApprovals(rows)
            target = .approval(route.id)
        case .activity:
            _ = try await verifyRegisteredNotification(route)
            guard review.activity.contains(where: { item in
                guard case let .event(event) = item else { return false }
                return event.id == route.id && event.data?.host == route.host
            }) else { throw RegisteredNotificationIssue.gone }
            target = .event(route.id)
        case .privilege:
            throw RegisteredNotificationIssue.changedAccess
        }
        return LocateRequest(target: target, revision: route.revision)
    }

    private func registeredNotificationApproval(_ route: SystemNotifier.Route) async throws
        -> (Approval, String, [Approval]) {
        let health = try await verifyRegisteredNotification(route)
        guard let daemon, let revision, revision == route.revision else {
            throw RegisteredNotificationIssue.changedService
        }
        let rows: [Approval]
        do {
            rows = try await daemon.get([Approval].self, "/approvals", revision: revision)
        } catch {
            throw RegisteredNotificationIssue.verificationFailure(error)
        }
        try Task.checkCancellation()
        try validateRegisteredNotification(route)
        guard let instance = health.instanceId,
              UUID(uuidString: instance) == route.registeredScope?.daemonInstance else {
            throw RegisteredNotificationIssue.changedService
        }
        if route.decision != nil && (!canReviewApprovalNotifications || !health.supports("approval.notification_instance")) {
            throw RegisteredNotificationIssue.changedAccess
        }
        // Local decision tombstones may know a request has resolved even while
        // a snapshot read was in flight. Compare the exact current pending row.
        let requests = rows.map { $0.withStatus(review.status(of: $0)) }
        let request = try RegisteredNotificationApproval.pending(
            route: route, in: requests, busy: decisions.union(checkingApprovals), uncertain: uncertainApprovals
        )
        return (request, instance, rows)
    }

    private func stopRemoteEventStream() {
        remoteEventTask?.cancel()
        remoteEventTask = nil
        if eventStreamOnline { review.markGap() }
        eventStreamOnline = false
        eventError = nil
    }

    func markRemoteOffline(preserveTerminals: Bool) {
        guard remoteServiceName != nil else { return }
        available = false
        credentials.reset()
        stopRemoteEventStream()
        invalidateRemoteConnections()
        connections.removeAll()
        invalidateRemoteSnapshotReads()
        remoteOverviewApprovalsLoaded = false
        proxies = []
        proxiesLoaded = false
        gate = nil
        overviewAudit.reset()
        topology.clearReveal()
        tunnels.invalidateSnapshot()
        if !preserveTerminals {
            quickTerminal.session?.close()
            tabs.endAll()
        }
    }

    func start() {
        guard remoteServiceName == nil, lifecycle == nil else { return }
        let id = UUID()
        lifecycleID = id
        lifecycle = Task { [weak self] in await self?.run(lifecycleID: id, skipInitialPrepare: false) }
        ensurePeriodicRefresh()
    }

    private func ensurePeriodicRefresh() {
        guard periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    private func ensureEventStreamRunning() {
        if lifecycle != nil && !eventStreamOnline {
            lifecycle?.cancel()
            lifecycle = nil
            lifecycleID = nil
        }
        guard lifecycle == nil else { return }
        let id = UUID()
        lifecycleID = id
        let revalidate = systemConnectionNeedsCheck
        lifecycle = Task { [weak self] in
            await self?.run(lifecycleID: id, skipInitialPrepare: true, revalidate: revalidate)
        }
        ensurePeriodicRefresh()
    }

    func recoverSystemConnection(_ trigger: SystemConnectionTrigger) {
        // A deliberate daemon stop clears the periodic lifecycle. A wake must
        // not start it again or use the startup path that can start a daemon.
        guard periodicTask != nil, daemon != nil, !discovering, !lifecycleBusy else { return }
        systemConnectionRecovery = SystemConnectionRecovery(trigger: trigger)
        if eventStreamOnline { review.markGap() }
        eventStreamOnline = false
        eventError = nil
        lifecycle?.cancel()
        let id = UUID()
        lifecycleID = id
        lifecycle = Task { [weak self] in
            await self?.run(lifecycleID: id, skipInitialPrepare: true, revalidate: true)
        }
        for session in tabs.live { session.probeAfterSystemChange() }
        quickTerminal.session?.probeAfterSystemChange()
        if let remote = remoteWorkflow.active {
            for session in remote.tabs.live { session.probeAfterSystemChange() }
            remote.quickTerminal.session?.probeAfterSystemChange()
            remote.containerTerminal?.probeAfterSystemChange()
            Task { [weak self] in await self?.remoteWorkflow.refreshActive() }
        }
    }

    func retry() {
        if available {
            if !eventStreamOnline { ensureEventStreamRunning() }
            refresh()
        } else if !discovering {
            lifecycle?.cancel()
            lifecycle = nil
            lifecycleID = nil
            periodicTask?.cancel()
            periodicTask = nil
            start()
        }
    }

    /// Retry only discovery and reads. A write whose outcome is unknown is
    /// reconciled by the user against refreshed state, with no stored arguments.
    func retryNativeRecovery(_ kind: NativeRecovery.Kind) async {
        if available {
            if kind == .serviceUnavailable || kind == .eventStreamDisconnected {
                ensureEventStreamRunning()
            }
            refresh()
        } else {
            await rediscoverDaemon()
        }
    }

    /// Diagnostics → 重新发现: look for a running daemon without starting one.
    func rediscoverDaemon() async {
        guard !lifecycleBusy else { return }
        if available {
            refresh()
            lifecycleNotice = L("本地 daemon 已在线（\(daemonVersion ?? L("版本未知"))，PID \(daemonPID.map(String.init) ?? "—")），已刷新状态。")
            lifecycleError = nil
            return
        }
        lifecycleBusy = true
        lifecycleNotice = nil
        lifecycleError = nil
        defer { lifecycleBusy = false }
        do {
            let daemon: Daemon
            if let existing = self.daemon {
                daemon = existing
            } else {
                daemon = Daemon(settings: try DaemonSettings())
                self.daemon = daemon
            }
            let health = try await daemon.prepare(allowStart: false)
            guard !Task.isCancelled else { return }
            updateDaemon(health)
            lifecycleNotice = L("已发现本地 daemon \(health.version)（PID \(health.pid)），并已刷新状态。")
            ensureEventStreamRunning()
        } catch {
            recovery.capture(.serviceUnavailable, status: (error as? DaemonError)?.status)
            lifecycleError = L("未发现可用的本地 daemon：\(error.localizedDescription)")
        }
    }

    /// Diagnostics → 启动本地服务: explicitly ask the daemon CLI to start a
    /// local daemon if none is running.
    func startLocalDaemon() async {
        guard !lifecycleBusy else { return }
        if available {
            lifecycleNotice = L("本地 daemon 已在线（\(daemonVersion ?? L("版本未知"))），无需再次启动。")
            lifecycleError = nil
            return
        }
        lifecycleBusy = true
        lifecycleNotice = nil
        lifecycleError = nil
        defer { lifecycleBusy = false }
        do {
            let daemon: Daemon
            if let existing = self.daemon {
                daemon = existing
            } else {
                daemon = Daemon(settings: try DaemonSettings())
                self.daemon = daemon
            }
            let health = try await daemon.prepare(allowStart: true)
            guard !Task.isCancelled else { return }
            updateDaemon(health)
            lifecycleNotice = L("已启动并连接到本地 daemon \(health.version)（PID \(health.pid)）。")
            ensureEventStreamRunning()
        } catch {
            recovery.capture(.serviceUnavailable, status: (error as? DaemonError)?.status)
            lifecycleError = L("启动本地服务失败：\(error.localizedDescription)")
        }
    }

    /// Reconcile the observed result without starting a second process.
    func reconcileLocalDaemonLifecycle(previousPID: Int, receipt: LocalDaemonReceipt) async {
        switch receipt.outcome {
        case .refused, .unknown: return
        case .stopped, .stoppedStartFailed, .restarted: break
        }
        if daemonPID == previousPID {
            available = false
            daemonHealth = nil
            eventStreamOnline = false
            hostsLoaded = false
            invalidateInFlight()
            tabs.endAll()
        }
        if receipt.status?.binding != nil, !available {
            await rediscoverDaemon()
        } else if !available {
            // Only a confirmed, intentional stop ends rediscovery. Unexpected
            // disconnections still use the normal retry loop and gap recovery.
            if receipt.outcome == .stopped {
                lifecycle?.cancel()
                lifecycle = nil
                lifecycleID = nil
                periodicTask?.cancel()
                periodicTask = nil
                eventError = nil
                systemConnectionRecovery = nil
                lifecycleError = nil
                recovery.resolved(.serviceUnavailable)
                recovery.resolved(.eventStreamDisconnected)
            }
            status = receipt.outcome.message
        }
    }

    func stop() {
        hostReveal = nil
        backgroundFileTransfers.stop()
        fileBrowser.close()
        quickTerminal.close()
        closeContainerTerminal()
        systemConnectionRecovery = nil
        if remoteServiceName != nil {
            stopRemoteEventStream()
            playbooks.closeWindow()
            available = false
            revision = nil
            hostRevision = nil
            invalidateRemoteConnections()
            connections.removeAll()
            remoteOverviewApprovalsLoaded = false
            overviewAudit.reset()
            topology.clearReveal()
        }
        lifecycle?.cancel()
        lifecycle = nil
        lifecycleID = nil
        periodicTask?.cancel()
        periodicTask = nil
        laggedTask?.cancel()
        laggedTask = nil
        invalidateInFlight()
        broadcast.shutdown()
        sessions.reset()
        tabs.endAll()
        snippets.reset()
        tunnels.reset()
        execution.shutdown()
        managedFileBatches.stopScheduling()
        sharedFiles.shutdown()
        remoteEditors.shutdown()
        recordingPlayer.shutdown()
        recordings.reset()
        containers.reset()
        rules.reset()
        clipboard.invalidateAllPending()
        diagnostics.invalidatePending()
        if let daemon { Task { await daemon.cancel() } }
    }

    private func run(lifecycleID: UUID, skipInitialPrepare: Bool, revalidate: Bool = false) async {
        defer {
            if self.lifecycleID == lifecycleID {
                self.lifecycle = nil
                self.lifecycleID = nil
            }
        }
        let daemon: Daemon
        if skipInitialPrepare {
            guard let existing = self.daemon else { return }
            daemon = existing
            discovering = false
        } else {
            discovering = true
            status = L("正在查找本地 daemon…")
            do {
                if let existing = self.daemon {
                    daemon = existing
                } else {
                    daemon = Daemon(settings: try DaemonSettings())
                    self.daemon = daemon
                }
                let health = try await daemon.prepare(allowStart: true)
                guard !Task.isCancelled else { return }
                updateDaemon(health)
            } catch {
                guard !Task.isCancelled else { return }
                recovery.capture(.serviceUnavailable, status: (error as? DaemonError)?.status)
                status = error.localizedDescription
                daemonHealth = nil
                discovering = false
                return
            }
            discovering = false
        }
        var delay = 500
        var prepareBeforeStream = revalidate
        while !Task.isCancelled {
            let ready = prepareBeforeStream ? await revalidateDaemon(daemon) : true
            if ready && !Task.isCancelled {
                do {
                    let bytes = try await daemon.eventBytes()
                    defer { bytes.task.cancel() }
                    var parser = EventStreamParser()
                    for try await byte in bytes {
                        guard !Task.isCancelled else { return }
                        if let event = try parser.consume(byte) {
                            if event.eventType == "stream_connected" { delay = 500 }
                            accept(event)
                        }
                    }
                    throw DaemonError(message: L("事件流已断开。"))
                } catch {
                    guard !Task.isCancelled else { return }
                    if eventStreamOnline { review.markGap() }
                    eventStreamOnline = false
                    eventError = error.localizedDescription
                    systemConnectionRecovery?.reconnect()
                    recovery.capture(.eventStreamDisconnected, status: (error as? DaemonError)?.status)
                }
            }
            prepareBeforeStream = true
            try? await Task.sleep(for: .milliseconds(delay))
            delay = min(delay * 2, 8_000)
        }
    }

    private func revalidateDaemon(_ daemon: Daemon) async -> Bool {
        do {
            let health = try await daemon.prepare()
            guard !Task.isCancelled else { return false }
            updateDaemon(health)
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            if available {
                available = false
                daemonHealth = nil
                // The next snapshot must establish the current inventory
                // before onboarding can appear.
                hostsLoaded = false
                hostsReadError = nil
                invalidateInFlight()
                tabs.endAll()
            }
            recovery.capture(.serviceUnavailable, status: (error as? DaemonError)?.status)
            status = error.localizedDescription
            return false
        }
    }

    private func invalidateInFlight() {
        quickTerminal.session?.close()
        let message = L("服务连接已变化。正在处理的操作结果待确认，请刷新核对。")
        if tasks.keys.contains(where: { !approvalFeedback.isSubmitting($0) }) {
            actionError = message
        }
        if !tasks.isEmpty { recovery.capture(.writeOutcomeUnknown) }
        approvalFeedback.invalidate(message: message)
        generation = UUID()
        instanceToken = UUID()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        uncertainDecisionIDs.formUnion(decisions)
        decisions.removeAll()
        checkingApprovals.removeAll()
        connectionRequests.removeAll()
        openingConnections.removeAll()
        credentials.reset()
        // A lost connection invalidates the integration view too: the paths and the
        // in-flight writes belonged to that instance.
        integrations.bind(nil, revision: nil, capabilities: [])
        configSync.reset()
        webdav.reset()
        recordings.reset()
        containers.reset()
        recordingPlayer.shutdown()
        rules.reset()
        clipboard.invalidateAllPending()
        diagnostics.invalidatePending()
        gateChanging = false
        gateAwaitingSnapshot = false
        refreshTask?.cancel()
        refreshTask = nil
        auditTask?.cancel()
        auditTask = nil
        overviewAudit.cancel()
        localEnvironments = .unavailable
        localEnvironmentsLoaded = false
        execution.model?.adopt(.unavailable)
        review.cancelAuditRequest()
        pendingRefresh.removeAll()
        readErrors.removeAll()
    }

    private func updateDaemon(_ health: Health) {
        hostCapabilities = Set(health.capabilities ?? [])
        hostRevision = health.revision
        if revision != health.revision {
            if revision != nil {
                invalidateInFlight()
                tabs.endAll()
                review.reset()
                // Notification identifiers are per instance: the same approval
                // id in a new daemon is a different request, so the dedup and
                // route memory must not survive the restart.
                notifier.resetDelivery()
                uncertainDecisionIDs.removeAll()
                hosts.removeAll()
                hostGroups.removeAll()
                selected = nil
                connections.removeAll()
                connectionsLoaded = false
                proxies.removeAll()
                proxiesLoaded = false
                gate = nil
                syncedAt = nil
                actionNotice = nil
                hostsLoaded = false
                hostsReadError = nil
            }
            revision = health.revision
        }
        if let daemon { credentials.bind(daemon, health: health) }
        // Snippets are daemon-owned; binding here is what makes the settings
        // page and the terminal menu reflect the instance actually in use.
        // Without a revision the request could not be bound to this instance,
        // so the store stays unbound and the UI reports the capability gap.
        if let daemon, let revision {
            snippets.bind(daemon, revision: revision)
            if !snippets.loaded { snippets.reload() }
        } else {
            snippets.reset()
        }
        // Tunnels are daemon-owned too. The capability decides whether live
        // statistics are trustworthy; the rules themselves are read either way,
        // so an older daemon still lists and can still start/stop them.
        if let daemon, let revision {
            tunnels.bind(daemon, revision: revision, capabilities: hostCapabilities)
            if !tunnels.loaded { tunnels.reload() }
        } else if let daemon {
            // A daemon whose `/health` carries no revision predates the instance
            // binding every request is checked against. The tunnel routes still
            // exist on it, so the store is bound without that guard and the
            // capability check decides what can be shown.
            tunnels.bind(daemon, revision: nil, capabilities: hostCapabilities)
            if !tunnels.loaded { tunnels.reload() }
        } else {
            tunnels.reset()
        }
        // Sessions bind by instance only. `/health` declares no capability for
        // them, and inventing one (or borrowing the SFTP marker) would hide a
        // working route on a daemon that simply never advertised it. The store
        // degrades from the actual responses instead.
        if let daemon, let revision {
            sessions.bind(daemon, revision: revision)
            // The broadcast sheet is bound to the same instance as the live
            // terminals: a daemon change invalidates any preview at once while
            // keeping an in-flight run so its unknown result can be reported.
            broadcast.bind(daemon, revision: revision)
        } else {
            sessions.reset()
            broadcast.daemonRevisionChanged(nil)
        }
        recovery.resolved(.serviceUnavailable)
        available = true
        lastOnlineAt = .now
        daemonHealth = health
        status = L("daemon \(health.version) · 本地 HTTP 身份未绑定")
        // Bound *before* the reads below: `supports(_:)` consults `available`, so a
        // caller that checks a capability before this line would see the daemon as
        // ready while the store was still bound to nothing.
        integrations.bind(daemon, revision: revision, capabilities: hostCapabilities)
        if let revision {
            configSync.bind(self, revision: revision, capabilities: hostCapabilities)
            let instance = instanceToken
            webdav.bind(self, revision: revision, capabilities: hostCapabilities,
                        autoBackupDirectory: remoteServiceName == nil ? health.configDir : nil) { [weak self] in
                guard let self else { return false }
                return self.instanceToken == instance && self.isCurrentLocalWebDavBinding(revision: revision)
            }
            let datasetService = health.supports(DaemonWebDavDatasetAPI.capability)
                ? daemon.map { DaemonWebDavDatasetAPI(daemon: $0, revision: revision) } : nil
            webdav.bindDataset(datasetService, revision: revision,
                                identity: "local\u{0}" + health.configDir, isLocal: true) { [weak self] in
                guard let self else { return false }
                return self.instanceToken == instance && self.isCurrentLocalWebDavBinding(revision: revision)
            }
            recordings.bind(self, revision: revision)
            containers.bind(self, revision: revision, capabilities: hostCapabilities)
            rules.bind(self, revision: revision, capabilities: hostCapabilities)
        } else {
            configSync.bind(nil, revision: nil, capabilities: [])
            webdav.bind(nil, revision: nil, capabilities: [])
            webdav.bindDataset(nil, revision: nil, identity: nil, isLocal: false)
            recordings.bind(nil, revision: nil)
            containers.bind(nil, revision: nil, capabilities: [])
            rules.bind(nil, revision: nil, capabilities: [])
        }
        refresh()
        // Warm the P3 stores once per binding so a reconnect re-populates
        // them even if their settings view is not mounted, and so highlight
        // rules reach existing terminals without opening Settings.
        Task { [weak self] in
            guard let self else { return }
            await self.configSync.loadIfNeeded()
            await self.webdav.loadIfNeeded()
            await self.recordings.loadIfNeeded()
            await self.rules.loadHighlightRulesForRendering()
        }
        // The posture lives in the daemon's policy file, so it must be re-read on
        // every (re)connect: a restart may have changed it, and a previous
        // instance's value must never be presented as the current one.
        if supports(.approvalMode) {
            Task { [weak self] in await self?.refreshApprovalMode() }
        } else {
            approvalMode = ApprovalModeState()
        }
        // The local-environment catalog is instance-scoped like everything else,
        // and it is also the hot-reload path for `environments.toml`.
        Task { [weak self] in await self?.refreshLocalEnvironments() }
    }

    func accept(_ event: DaemonEvent) {
        guard review.record(event) else { return }
        // Notifications are a nudge, never a trigger: this only posts, it never
        // reads a session, refreshes output or decides anything.
        //
        // `approval_requested` goes through the same call as everything else;
        // the notifier is what knows that its `data.id` is an approval request
        // rather than an event id, and routes on that.
        switch event.eventType {
        case "approval_requested", "approval_responded", "anomaly_detected",
             "event_bus_lagged", "gate_changed":
            let revision = hostRevision
            let actions = canReviewApprovalNotifications
            Task { [notifier] in
                await notifier.notifyActivity(event, revision: revision, supportsActions: actions)
            }
        default:
            break
        }
        switch event.eventType {
        case "stream_connected":
            recovery.resolved(.eventStreamDisconnected)
            eventStreamOnline = true
            eventError = nil
            systemConnectionRecovery?.begin(Set(Section.allCases))
            refresh()
        case "approval_requested", "approval_responded":
            refresh([.approvals])
        case "gate_changed":
            refresh([.gate])
        case "event_bus_lagged":
            // The gap is already recorded by `review.record`, and its count is
            // the only fact the frame carries. What is missing is *state*: the
            // events that were dropped may have been the ones that would have
            // told us about a new approval, a settled one, or a gate change.
            // So the snapshot is re-read rather than the frames re-requested —
            // a补查 is a read, never a replay of writes.
            noteLaggedGap(event)
        default:
            break
        }
    }

    /// How many lagged notices are waiting to be coalesced.
    @ObservationIgnored private var laggedPending = 0
    @ObservationIgnored private var laggedTask: Task<Void, Never>?
    /// A burst of lagged frames is one event of interest, not N: the daemon's
    /// broadcaster lags in batches, so the补查 runs once after the burst settles
    /// instead of once per frame. No new subscription is opened — this reuses
    /// the snapshot path the periodic refresh already owns.
    private func noteLaggedGap(_ event: DaemonEvent) {
        laggedPending += 1
        // The gap record already carries the count; the补查 note is about what
        // the user is told happened next.
        actionNotice = L("事件流出现缺口（丢弃 \(event.skipped.map(String.init) ?? L("数量未知")) 个事件），已重新读取待办与执行开关状态。")
        guard laggedTask == nil else { return }
        laggedTask = Task { [weak self] in
            // A short settle window: a burst of lagged frames arrives within a
            // few milliseconds, and one refresh covers all of them.
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.laggedTask = nil
            self.laggedPending = 0
            // Only state that a dropped event could have changed. Hosts and
            // connections are not affected by an event-bus gap and re-reading
            // them would be traffic for nothing.
            self.refresh([.approvals, .gate])
        }
    }

    func refresh() {
        guard remoteServiceName == nil else { return }
        credentials.refresh()
        refresh(Set(Section.allCases))
        if auditRequested { queryAudit(review.auditQuery) }
    }

    func refreshOverview() {
        if remoteServiceName != nil, !isPresentedService { return }
        credentials.refresh()
        if remoteServiceName == nil || remoteOperationsSupported { refresh([.approvals, .gate]) }
        refreshTopology()
        refreshOverviewAudit()
    }

    func refreshTopology() {
        if remoteServiceName == nil {
            refresh([.hosts, .connections, .proxies])
        } else {
            guard available, isPresentedService else { return }
            refreshRemoteConnections()
            if remoteManagementSupported { refresh([.proxies]) }
            if remoteOperationsSupported, tunnels.capability != .unsupported, !tunnels.loading { tunnels.reload() }
            return
        }
        if tunnels.capability != .unsupported, !tunnels.loaded { tunnels.reload() }
        if tunnels.capability == .live { tunnels.refreshStats() }
    }

    func fetchOverviewAudit(_ window: OverviewAuditWindow, revision: UUID) async throws -> OverviewAuditSample {
        let allowed = remoteServiceName == nil ? available : remoteOverviewAuditAvailable
        let (daemon, revision) = try managementService(allowed, revision: revision)
        let generation = self.generation
        let remoteReadID = remoteSnapshotReadID
        let sample = try await OverviewAuditAPI.fetch(daemon: daemon, revision: revision, window: window)
        guard generation == self.generation, revision == self.revision, !Task.isCancelled,
              remoteServiceName == nil || (remoteReadID == remoteSnapshotReadID && remoteOverviewAuditAvailable)
        else { throw CancellationError() }
        return sample
    }

    private func refresh(_ sections: Set<Section>) {
        guard available, let daemon, let revision else { return }
        var sections = sections
        if remoteServiceName != nil, sections.remove(.connections) != nil {
            if sections.contains(.hosts) {
                invalidateRemoteConnections()
            } else {
                refreshRemoteConnections()
            }
        }
        guard !sections.isEmpty else { return }
        pendingRefresh.formUnion(sections)
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self, generation, remoteSnapshotReadID] in
            await self?.readSnapshots(from: daemon, revision: revision, generation: generation,
                                      remoteReadID: remoteSnapshotReadID)
        }
    }

    private func invalidateRemoteSnapshotReads() {
        remoteSnapshotReadID = UUID()
        refreshTask?.cancel()
        refreshTask = nil
        pendingRefresh.removeAll()
        readErrors.removeAll()
    }

    private func canReadSnapshot(_ section: Section) -> Bool {
        guard remoteServiceName != nil else { return true }
        guard available else { return false }
        switch section {
        case .groups, .proxies: return remoteManagementSupported
        case .approvals, .gate: return remoteOperationsSupported
        case .hosts, .connections: return true
        }
    }

    private func readSnapshots(from daemon: Daemon, revision: UUID, generation: UUID, remoteReadID: UUID) async {
        var current: Bool { self.generation == generation && remoteSnapshotReadID == remoteReadID }
        defer { if current { refreshTask = nil } }
        while !pendingRefresh.isEmpty, current, !Task.isCancelled {
            let requested = pendingRefresh
            let recoveryPass = systemConnectionRecovery?.pass
            pendingRefresh.removeAll()
            for section in Section.allCases where requested.contains(section) {
                guard current, !Task.isCancelled else { return }
                guard canReadSnapshot(section) else { continue }
                do {
                    switch section {
                    case .hosts:
                        if remoteServiceName != nil {
                            _ = try await readHosts(from: daemon, revision: revision)
                            break
                        }
                        let result = try await daemon.get([Host].self, "/hosts", revision: revision)
                        guard current, !Task.isCancelled else { return }
                        guard canReadSnapshot(section) else { continue }
                        if !pendingRefresh.contains(section) {
                            hosts = result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                            if let selected, !hosts.contains(where: { $0.name == selected }) { self.selected = nil }
                            hostsLoaded = true
                            hostsReadError = nil
                        }
                    case .groups:
                        if remoteServiceName != nil {
                            // Registered inventory always has the group ids. Names are
                            // optional and may be unavailable on an older or scoped peer.
                            guard canReadRegisteredHostGroups else {
                                hostGroups = []
                                break
                            }
                            let groups = try? await daemon.get([HostGroup].self, "/host-groups", revision: revision)
                            guard generation == self.generation else { return }
                            if !pendingRefresh.contains(section) {
                                hostGroups = canReadRegisteredHostGroups ? groups ?? [] : []
                            }
                        } else if canWriteHosts {
                            let groups = try await daemon.get([HostGroup].self, "/host-groups", revision: revision)
                            guard current, !Task.isCancelled else { return }
                            guard canReadSnapshot(section) else { continue }
                            if !pendingRefresh.contains(section) { hostGroups = groups }
                        } else {
                            hostGroups = []
                        }
                    case .connections:
                        let result = try await daemon.get([Connection].self, "/connections", revision: revision)
                        guard current, !Task.isCancelled else { return }
                        guard canReadSnapshot(section) else { continue }
                        if !pendingRefresh.contains(section) {
                            connections = result
                            connectionsLoaded = true
                        }
                    case .proxies:
                        do {
                            let result = try await daemon.get([HostProxy].self, "/proxies", revision: revision)
                            guard current, !Task.isCancelled else { return }
                            guard canReadSnapshot(section) else { continue }
                            if !pendingRefresh.contains(section) {
                                proxies = result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                                proxiesLoaded = true
                            }
                        } catch let error as DaemonError where error.status == 404 {
                            // A daemon predating the proxy route has no proxies
                            // to show; this is not a refresh failure.
                            guard current, !Task.isCancelled else { return }
                            guard canReadSnapshot(section) else { continue }
                            proxies = []
                            proxiesLoaded = true
                        }
                    case .approvals:
                        let result = try await daemon.get([Approval].self, "/approvals", revision: revision)
                        guard current, !Task.isCancelled else { return }
                        guard canReadSnapshot(section) else { continue }
                        if !pendingRefresh.contains(section) {
                            review.replaceApprovals(result)
                            if remoteServiceName != nil { remoteOverviewApprovalsLoaded = true }
                            approvalFeedback.reconcile(service: remoteServiceName, revision: revision,
                                                       rechecked: checkingApprovals, rows: result)
                            uncertainDecisionIDs.subtract(checkingApprovals)
                            uncertainDecisionIDs.formIntersection(Set(review.pending.map(\.id)))
                            checkingApprovals.removeAll()
                        }
                    case .gate:
                        let result = try await daemon.get(Gate.self, "/gate", revision: revision)
                        guard current, !Task.isCancelled else { return }
                        guard canReadSnapshot(section) else { continue }
                        if !pendingRefresh.contains(section) {
                            gate = result
                            if gateAwaitingSnapshot {
                                gateAwaitingSnapshot = false
                                gateChanging = false
                            }
                        }
                    }
                    readErrors.removeValue(forKey: section)
                    if !pendingRefresh.contains(section) {
                        systemConnectionRecovery?.record(section, pass: recoveryPass, succeeded: true)
                    }
                } catch {
                    guard current, !Task.isCancelled else { return }
                    guard canReadSnapshot(section) else { continue }
                    systemConnectionRecovery?.record(section, pass: recoveryPass, succeeded: false)
                    readErrors[section] = error.localizedDescription
                    recovery.capture(.snapshotReadFailed, status: (error as? DaemonError)?.status)
                    if section == .hosts { hostsReadError = error.localizedDescription }
                    if section == .connections { connectionsLoaded = false }
                    if section == .approvals {
                        checkingApprovals.removeAll()
                        if remoteServiceName != nil { remoteOverviewApprovalsLoaded = false }
                    }
                }
            }
            refreshError = Section.allCases.compactMap { readErrors[$0] }.first
            if readErrors.isEmpty, pendingRefresh.isEmpty {
                syncedAt = .now
                recovery.resolved(.snapshotReadFailed)
            }
        }
    }

    var canMaintainAudit: Bool {
        guard available, daemonConfigDir != nil else { return false }
        if remoteServiceName != nil { return remoteManagementSupported }
        return (try? DaemonSettings()).map { FileManager.default.isExecutableFile(atPath: $0.cli.path) } ?? false
    }

    func auditMaintenancePlan(_ action: AuditMaintenanceAction) -> AuditMaintenancePlan? {
        guard canMaintainAudit, let revision, let directory = daemonConfigDir else { return nil }
        let path: String
        if remoteServiceName != nil {
            guard !directory.isEmpty else { return nil }
            path = directory
        } else {
            guard let canonical = AuditMaintenancePlan.canonicalDirectory(directory) else { return nil }
            path = canonical
        }
        return AuditMaintenancePlan(action: action, configDirectory: path, revision: revision,
                                    workspaceInstance: instanceToken, remoteService: remoteServiceName)
    }

    func confirmAuditMaintenance(_ plan: AuditMaintenancePlan) async throws -> AuditMaintenanceReply {
        guard available, let daemon, revision == plan.revision,
              instanceToken == plan.workspaceInstance, plan.remoteService == remoteServiceName,
              canMaintainAudit else {
            throw DaemonError(message: L("审计配置已变化，请重新核对。"))
        }
        do {
            let result = try await daemon.maintainAudit(plan)
            auditMaintenanceChanged(plan)
            return result
        } catch let error as DaemonError where error.kind == .resultUnknown {
            auditMaintenanceChanged(plan)
            throw error
        }
    }

    private func auditMaintenanceChanged(_ plan: AuditMaintenancePlan) {
        if instanceToken == plan.workspaceInstance {
            queryAudit(review.auditQuery)
            overviewAudit.maintenanceChanged()
        }
        NotificationCenter.default.post(name: .auditMaintenanceDidChange, object: self)
    }

    func queryAudit(_ query: AuditQuery) {
        guard let request = query.resolved() else { return }
        auditRequested = true
        review.applyAuditQuery(query)
        auditTask?.cancel()
        review.cancelAuditRequest()
        guard available, let daemon, let revision else { return }
        let token = review.beginAuditRequest()
        auditTask = Task { [weak self, generation] in
            guard let self else { return }
            let result: Result<AuditService.Rows, any Error>
            do {
                result = .success(try await AuditService.fetchRows(daemon: daemon, revision: revision, query: request))
            } catch {
                result = .failure(error)
            }
            guard generation == self.generation, !Task.isCancelled else { return }
            self.review.finishAuditRequest(token, query: request, result: result)
        }
    }

    /// Daemon-side audit export for the applied server filters. The returned
    /// bytes are the daemon's own JSONL/CSV output (already redacted at write
    /// time); permission and capability failures surface as typed failures.
    func exportAudit(_ query: AuditQuery, format: AuditExportFormat) async throws -> Data {
        guard let request = query.resolved() else { throw AuditExportFailure.superseded }
        guard available, let daemon, let revision else { throw AuditExportFailure.daemonUnavailable }
        let generation = self.generation
        do {
            let data = try await AuditService.export(daemon: daemon, revision: revision,
                                                     query: request, format: format)
            guard generation == self.generation, revision == self.revision else {
                throw AuditExportFailure.daemonChanged
            }
            return data
        } catch let failure as AuditExportFailure {
            throw failure
        } catch {
            if generation != self.generation || revision != self.revision {
                throw AuditExportFailure.daemonChanged
            }
            if let daemon = error as? DaemonError, daemon.status == nil,
               daemon.message == L("daemon 实例已变化，请刷新。") {
                throw AuditExportFailure.daemonChanged
            }
            throw AuditExportFailure.classify(error)
        }
    }

    private var recentSSHFailures = RecentSSHFailures()

    private func reconcileRecentSSHFailures() {
        recentSSHFailures.reconcile(hosts: Set(hosts.map(\.name))) { [self] alias in
            sharedHostRoute(alias).map(FileDraftRecord.routeSHA256)
        }
    }

    func recentSSHFailures(at now: Date) -> [RecentSSHFailure] {
        guard isPresentedService else { return [] }
        let failures = recentSSHFailures.recent(at: now)
        guard available, hostsLoaded else { return failures }
        return failures.filter { failure in
            sharedHostRoute(failure.host).map(FileDraftRecord.routeSHA256) == failure.route
        }
    }

    func recentSSHFailureRoute(_ failure: RecentSSHFailure) -> SharedHostRoute? {
        guard available, hostsLoaded, isPresentedService, hostRevision != nil,
              recentSSHFailures.recent(at: .now).contains(failure),
              let route = sharedHostRoute(failure.host),
              FileDraftRecord.routeSHA256(route) == failure.route else { return nil }
        return route
    }

    func locateRecentSSHFailure(_ failure: RecentSSHFailure) async throws {
        guard let route = recentSSHFailureRoute(failure), let hostRevision else { throw recentSSHRouteChanged }
        let instance = instanceToken
        try await verifySharedHostRoutes([route], revision: hostRevision, strict: true)
        try Task.checkCancellation()
        guard instance == instanceToken, recentSSHFailureRoute(failure) != nil,
              navigateToInspectedHost(failure.host, openTerminal: false, expectedRoute: route)
        else { throw recentSSHRouteChanged }
    }

    var canRecheckRecentSSHFailure: Bool { supportsShared("remote.workflow.advanced") }

    func recheckRecentSSHFailure(_ failure: RecentSSHFailure) async throws -> Bool {
        guard canRecheckRecentSSHFailure, let route = recentSSHFailureRoute(failure),
              let hostRevision else { throw recentSSHRouteChanged }
        let instance = instanceToken
        try await verifySharedHostRoutes([route], revision: hostRevision, strict: true)
        try Task.checkCancellation()
        guard instance == instanceToken, recentSSHFailureRoute(failure) != nil,
              let attempt = beginRecentSSHAttempt(failure.host) else { throw recentSSHRouteChanged }
        var outcome = RecentSSHFailures.Outcome.ignored
        defer { finishRecentSSHAttempt(attempt, with: outcome, instance: instance) }
        let request = PingRequest(hosts: [failure.host], timeoutSecs: 10,
                                  expectedRoutes: [RemoteEditorRoutePayload(route: route)])
        let results = try await pingHosts(request, timeout: 20)
        try Task.checkCancellation()
        guard instance == instanceToken, isPresentedService, available,
              sharedHostRoute(failure.host).map(FileDraftRecord.routeSHA256) == attempt.route
        else { throw recentSSHRouteChanged }
        guard results.count == 1, let result = results.first, result.host == failure.host else {
            throw DaemonError(message: L("服务未返回该主机的 SSH 检查结果。"))
        }
        if result.reachable {
            outcome = .connected
        } else if let reason = RecentSSHFailures.failure(raw: result.error, traceID: result.traceId) {
            outcome = .failed(reason)
        } else {
            throw DaemonError(message: L("服务未返回该主机的 SSH 检查结果。"))
        }
        return result.reachable
    }

    private var recentSSHRouteChanged: DaemonError {
        DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
    }

    private func beginRecentSSHAttempt(_ host: String) -> RecentSSHFailures.Attempt? {
        guard available, isPresentedService, hostRevision != nil, let route = sharedHostRoute(host) else { return nil }
        return recentSSHFailures.begin(host: host, route: FileDraftRecord.routeSHA256(route))
    }

    private func finishRecentSSHAttempt(_ attempt: RecentSSHFailures.Attempt?, with outcome: RecentSSHFailures.Outcome,
                                        instance: UUID) {
        guard instance == instanceToken, let attempt else { return }
        let route = sharedHostRoute(attempt.host)
        let current = available && hostsLoaded &&
            route.map(FileDraftRecord.routeSHA256) == attempt.route
        recentSSHFailures.finish(attempt, with: current ? outcome : .ignored)
    }

    func reconnectRetained(_ host: String) {
        guard supportsShared("connections.reconnect"), let daemon, let revision,
              connectionRequests.insert(host).inserted else { return }
        openingConnections.insert(host)
        let attempt = beginRecentSSHAttempt(host)
        let instance = instanceToken
        perform {
            let alias = DaemonSettings.pathSegment(host)
            let result = try await daemon.post(Acknowledgment.self, "/connections/\(alias)/reconnect",
                                               revision: revision, timeout: 600)
            try Self.acknowledge(result)
        } finished: { error in
            self.finishRecentSSHAttempt(attempt, with: RecentSSHFailures.retainedOutcome(error), instance: instance)
            self.connectionRequests.remove(host)
            self.openingConnections.remove(host)
            self.refresh([.connections, .approvals, .gate])
        }
    }

    func retain(_ host: String, connect: Bool) {
        guard available, let daemon, let revision, connectionRequests.insert(host).inserted else { return }
        if connect { openingConnections.insert(host) }
        let attempt = connect ? beginRecentSSHAttempt(host) : nil
        let instance = instanceToken
        perform {
            let alias = DaemonSettings.pathSegment(host)
            let result = try await daemon.post(Acknowledgment.self, "/connections/\(alias)/\(connect ? "connect" : "disconnect")",
                                               revision: revision, timeout: 600)
            try Self.acknowledge(result)
        } finished: { error in
            self.finishRecentSSHAttempt(attempt, with: RecentSSHFailures.retainedOutcome(error), instance: instance)
            self.connectionRequests.remove(host)
            self.openingConnections.remove(host)
            self.refresh([.connections, .approvals, .gate])
        }
    }

    /// Decide an approval through the daemon, returning whether it was accepted.
    ///
    /// This is the same route the sidebar's `respond(to:approve:)` posts to, in a
    /// form a test can await and assert on. It exists because the sidebar path is
    /// deliberately fire-and-forget: it moves local state optimistically and
    /// re-syncs the list, which is right for a person clicking and unhelpful for
    /// a caller that needs to know the decision landed.
    @discardableResult
    func decideApproval(_ id: String, approve: Bool) async throws -> Bool {
        guard !credentials.privilege.ownedApprovalIDs.contains(id) else {
            throw DaemonError(message: L("请在任务的审批卡中确认此操作。"), kind: .diagnostic)
        }
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        let result = try await daemon.post(
            Acknowledgment.self, "/approvals/\(DaemonSettings.pathSegment(id))/\(approve ? "approve" : "reject")",
            revision: revision)
        try Self.acknowledge(result)
        review.markDecided(id, status: approve ? "approved" : "rejected")
        return result.ok
    }

    @discardableResult
    func respond(to id: String, approve: Bool) -> Bool {
        respond(to: id, approve: approve, confirmed: nil)
    }

    @discardableResult
    private func respond(to id: String, approve: Bool, confirmed: ApprovalNotificationPlan?,
                         presentation: UUID? = nil) -> Bool {
        guard available, let daemon, let revision, !uncertainApprovals.contains(id), !checkingApprovals.contains(id),
              !credentials.privilege.ownedApprovalIDs.contains(id),
              confirmed == nil || confirmed?.revision == revision,
              let request = confirmed?.request ?? review.pending.first(where: { $0.id == id }),
              let expiresAt = request.expiresAt, expiresAt > .now,
              decisions.insert(id).inserted else { return false }
        let origin = ApprovalDecisionFeedback.Origin(service: remoteServiceName, revision: revision, request: request)
        let submission = approvalFeedback.begin(origin: origin, decision: approve ? .approve : .reject,
                                                 presentation: presentation)
        perform(approval: submission) {
            if let route = confirmed?.registeredNotification { try self.validateRegisteredNotification(route) }
            let result = try await daemon.submitApproval(id, approve: approve, revision: revision,
                                                        expectedInstance: confirmed?.daemonInstance)
            try Self.acknowledge(result)
        } finished: { error in
            self.decisions.remove(id)
            if let error {
                if (error as? DaemonError)?.kind == .resultUnknown {
                    self.uncertainDecisionIDs.insert(id)
                    self.approvalFeedback.finish(submission, outcome: .unknown(error.localizedDescription))
                } else {
                    self.checkingApprovals.insert(id)
                    self.approvalFeedback.finish(submission, outcome: .failed(error.localizedDescription))
                }
            } else {
                self.review.markDecided(id, status: approve ? "approved" : "rejected")
                self.approvalFeedback.finish(submission, outcome: .accepted)
            }
            self.refresh([.approvals])
            if self.auditRequested { self.queryAudit(self.review.auditQuery) }
        }
        return true
    }

    func canLocateApprovalFeedback(_ entry: ApprovalDecisionFeedback.Entry) -> Bool {
        let origin = entry.origin
        return remoteServiceName == origin.service && revision == origin.revision &&
            review.approvals.contains(where: origin.matches)
    }

    func locateApprovalFeedback(_ entry: ApprovalDecisionFeedback.Entry) {
        guard canLocateApprovalFeedback(entry) else { return }
        locateRequest = LocateRequest(target: .approval(entry.origin.requestID), revision: entry.origin.revision)
    }

    func canRecheckApprovalFeedback(_ entry: ApprovalDecisionFeedback.Entry) -> Bool {
        let origin = entry.origin
        guard case .unknown = entry.outcome, available, remoteServiceName == origin.service,
              revision == origin.revision, !checkingApprovals.contains(origin.requestID),
              !decisions.contains(origin.requestID) else { return false }
        return review.approvals.first { $0.id == origin.requestID }.map(origin.matches) ?? true
    }

    func recheckApprovalFeedback(_ entry: ApprovalDecisionFeedback.Entry) {
        guard canRecheckApprovalFeedback(entry) else { return }
        recheckApproval(entry.origin.requestID)
    }

    var approvalRewriteSupported: Bool {
        canReviewApprovalNotifications && (remoteServiceName == nil ||
            (remoteOperationsSupported && remoteApprovalRewriteProxy &&
             daemonHealth?.supports("remote.workflow.approval_rewrite") == true))
    }

    func approvalRewritePlan(_ request: Approval) -> ApprovalRewritePlan? {
        guard !credentials.privilege.ownedApprovalIDs.contains(request.id),
              approvalRewriteSupported, let revision, let instance = daemonHealth?.instanceId,
              request.context?.rewritable == true, review.pending.contains(request),
              approvalReviewEligibility(request.id).isReady else { return nil }
        return ApprovalRewritePlan(request: request, workspaceInstance: instanceToken,
                                   revision: revision, daemonInstance: instance, serviceName: remoteServiceName)
    }

    private func approvalReviewEligibility(_ id: String, now: Date = .now) -> ApprovalEligibility {
        let row = review.approvals.first { $0.id == id }.map { $0.withStatus(review.status(of: $0)) }
        return ApprovalEligibility.of(id: id, in: row.map { [$0] } ?? [],
                                      busy: decisions.union(checkingApprovals),
                                      uncertain: uncertainApprovals, now: now)
    }

    private func owns(_ plan: ApprovalRewritePlan) -> Bool {
        instanceToken == plan.workspaceInstance && revision == plan.revision &&
            daemonHealth?.instanceId == plan.daemonInstance && remoteServiceName == plan.serviceName
    }

    func canRecheckApprovalRewrite(_ plan: ApprovalRewritePlan) -> Bool {
        owns(plan) && available && uncertainApprovals.contains(plan.request.id) &&
            !checkingApprovals.contains(plan.request.id)
    }

    func approvalRewriteRefusal(_ plan: ApprovalRewritePlan, now: Date = .now) -> String? {
        guard owns(plan) else { return L("审批所属服务已变化，请重新打开该请求。") }
        guard approvalRewriteSupported else { return L("当前服务无法提交审批改写。") }
        let eligibility = approvalReviewEligibility(plan.request.id, now: now)
        guard eligibility.isReady else { return eligibility.message }
        guard review.pending.contains(plan.request) else {
            return L("审批内容或状态已变化，请重新核对。")
        }
        return nil
    }

    func submitApprovalRewrite(_ plan: ApprovalRewritePlan, draft: String) async throws {
        guard let command = plan.replacement(draft) else {
            throw DaemonError(message: L("请输入不同于原文的非空命令。"))
        }
        if let refusal = approvalRewriteRefusal(plan) { throw DaemonError(message: refusal) }
        guard let daemon else { throw DaemonError(message: L("当前服务无法提交审批改写。")) }
        let id = plan.request.id
        guard decisions.insert(id).inserted else { throw DaemonError(message: ApprovalEligibility.busy.message) }
        defer {
            if owns(plan) {
                decisions.remove(id)
                refreshApprovals()
                if auditRequested { queryAudit(review.auditQuery) }
            }
        }

        let (health, rows) = try await notificationApprovalSnapshot(revision: plan.revision)
        let eligibility = ApprovalEligibility.of(id: id, in: rows)
        guard eligibility.isReady else { throw DaemonError(message: eligibility.message) }
        guard owns(plan), approvalRewriteSupported,
              let current = rows.first(where: { $0.id == id }), let instance = health.instanceId,
              plan.matches(current, workspaceInstance: instanceToken, revision: plan.revision,
                           daemonInstance: instance) else {
            throw DaemonError(message: L("审批内容或状态已变化，请重新核对。"))
        }

        do {
            let result = try await daemon.submitApproval(id, approve: true, revision: plan.revision,
                                                         expectedInstance: plan.daemonInstance,
                                                         rewrite: ApprovalRewriteBody(command: command))
            guard owns(plan), result.ok else {
                throw DaemonError(message: L("服务未确认审批改写。"), kind: .resultUnknown)
            }
            review.markDecided(id, status: "approved_rewritten")
            noteAction(L("已提交批准决定，执行结果可在审计中查看。"))
        } catch let error as DaemonError where error.kind == .resultUnknown {
            if owns(plan) {
                uncertainDecisionIDs.insert(id)
                recovery.capture(.writeOutcomeUnknown, status: error.status)
            }
            throw error
        }
    }

    /// Resolve an approval's target within this workbench's service.
    private func approvalPrefillTarget(_ request: Approval) -> SingleTarget? {
        guard available else { return nil }
        let catalog = execution.model?.localEnvironments ?? localEnvironments
        let mapping = AuditTargetMapping.of(host: request.host, hosts: hosts, environments: catalog)
        guard let target = mapping.target, target.hostField == request.host else { return nil }
        if remoteServiceName != nil {
            if target.isLocal, !supportsShared("remote.workflow.advanced") { return nil }
            if case .host(let alias) = target, sharedHostRoute(alias) == nil { return nil }
        }
        return target
    }

    /// Keep the user's draft byte-for-byte. Whitespace-only drafts carry the
    /// original request, including any whitespace the requester supplied.
    static func carriedApprovalCommand(_ request: Approval, draft: String?) -> String {
        guard let draft, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return request.command
        }
        return draft
    }

    private func approvalDraftIsCurrent(_ request: Approval, plan: ApprovalRewritePlan?) -> Bool {
        guard available, review.pending.contains(request),
              approvalReviewEligibility(request.id).isReady else { return false }
        return plan.map { $0.request == request && owns($0) } ?? true
    }

    func approvalExecutionPrefill(_ request: Approval, draft: String? = nil,
                                  plan: ApprovalRewritePlan? = nil) async
        -> (target: SingleTarget, command: String)? {
        let instance = instanceToken
        let frozenRevision = revision
        guard approvalDraftIsCurrent(request, plan: plan) else { return nil }
        if request.host.hasPrefix("local:") { await refreshLocalEnvironments() }
        // Tests can seed an in-memory workbench with no connection. A connected
        // workspace also checks that the exact request still belongs to the daemon.
        if daemon != nil {
            guard let (_, rows) = try? await notificationApprovalSnapshot(revision: frozenRevision),
                  rows.contains(request) else { return nil }
        }
        guard !Task.isCancelled, instanceToken == instance, revision == frozenRevision,
              approvalDraftIsCurrent(request, plan: plan),
              let target = approvalPrefillTarget(request) else { return nil }
        return (target, Self.carriedApprovalCommand(request, draft: draft))
    }

    func openApprovalInExecution(_ request: Approval, draft: String?, plan: ApprovalRewritePlan?,
                                 sourceIsOpen: () -> Bool) async -> Bool {
        guard let prefill = await approvalExecutionPrefill(request, draft: draft, plan: plan),
              !Task.isCancelled, sourceIsOpen() else { return false }
        execution.launch(target: prefill.target, command: prefill.command)
        return true
    }

    func copyApprovalCommand(_ request: Approval, draft: String? = nil, plan: ApprovalRewritePlan? = nil,
                             sourceID: UUID, sourceIsOpen: @escaping () -> Bool = { true }) async
        -> ClipboardCopyResult {
        let instance = instanceToken
        let frozenRevision = revision
        let isCurrent = {
            !Task.isCancelled && sourceIsOpen() && self.instanceToken == instance &&
                self.revision == frozenRevision && self.approvalDraftIsCurrent(request, plan: plan)
        }
        guard isCurrent() else { return .failed(L("审批内容或状态已变化，请重新核对。")) }
        let result = await clipboard.copy(text: Self.carriedApprovalCommand(request, draft: draft),
                                          sourceId: sourceID) { redacted in
            guard isCurrent() else { return false }
            return self.clipboard.writeClipboard(redacted)
        }
        return isCurrent() ? result : .superseded
    }

    var canReviewApprovalNotifications: Bool {
        available && hostCapabilities.contains("approval.notification_instance") && daemonHealth?.instanceId != nil
    }

    /// A click on the banner itself refreshes and reveals the exact record.
    /// It can locate recent history as well as the current pending cards.
    func refreshNotificationApproval(id: String, revision frozen: UUID?) async throws {
        let (_, rows) = try await notificationApprovalSnapshot(revision: frozen)
        guard rows.contains(where: { $0.id == id }) else {
            throw DaemonError(message: L("这条通知对应的审批已不在待办中（可能已被处理或过期）。"))
        }
        review.replaceApprovals(rows)
    }

    func prepareApprovalListDecision(_ request: Approval,
                                     decision: ApprovalNotificationDecision) async throws -> ApprovalNotificationPlan {
        guard let revision, review.pending.contains(request) else {
            throw DaemonError(message: L("审批内容或状态已变化，请重新核对。"))
        }
        let route = SystemNotifier.Route(kind: .approval, id: request.id, host: request.host,
                                         revision: revision, decision: decision)
        let plan = try await prepareApprovalNotification(route)
        guard plan.request == request else {
            throw DaemonError(message: L("审批内容或状态已变化，请重新核对。"))
        }
        return plan
    }

    func prepareApprovalNotification(_ route: SystemNotifier.Route) async throws -> ApprovalNotificationPlan {
        guard let decision = route.decision, let revision = route.revision else {
            throw DaemonError(message: L("无法确认通知对应的 daemon 实例。"))
        }
        let workspaceInstance = instanceToken
        let request: Approval
        let instance: String
        if route.registeredScope != nil {
            (request, instance, _) = try await registeredNotificationApproval(route)
        } else {
            (request, instance) = try await verifyNotificationApproval(id: route.id, revision: revision)
        }
        return ApprovalNotificationPlan(request: request, revision: revision, daemonInstance: instance,
                                        workspaceInstance: workspaceInstance, serviceName: remoteServiceName,
                                        decision: decision, registeredNotification: route.registeredScope == nil ? nil : route)
    }

    func confirmApprovalNotification(_ confirmed: ApprovalNotificationPlan) async throws {
        try await confirmApprovalReview(confirmed) { true }
    }

    func confirmApprovalReview(_ confirmed: ApprovalNotificationPlan, sourceIsOpen: () -> Bool) async throws {
        guard confirmed.workspaceInstance == instanceToken, confirmed.serviceName == remoteServiceName else {
            throw DaemonError(message: L("审批所属服务已变化，请重新打开该请求。"))
        }
        let presentation = approvalFeedback.presentation
        let fresh: Approval
        let instance: String
        if let route = confirmed.registeredNotification {
            (fresh, instance, _) = try await registeredNotificationApproval(route)
        } else {
            (fresh, instance) = try await verifyNotificationApproval(id: confirmed.request.id,
                                                                    revision: confirmed.revision)
        }
        try Task.checkCancellation()
        guard sourceIsOpen(), confirmed.workspaceInstance == instanceToken,
              confirmed.matches(fresh, revision: confirmed.revision, daemonInstance: instance),
              respond(to: fresh.id, approve: confirmed.decision.approve, confirmed: confirmed,
                      presentation: presentation) else {
            throw DaemonError(message: L("审批内容或状态已变化，请重新核对。"))
        }
    }

    private func notificationApprovalSnapshot(revision frozen: UUID?) async throws -> (Health, [Approval]) {
        guard available, let daemon, let revision, revision == frozen else {
            throw DaemonError(message: L("无法确认通知对应的 daemon 实例。"))
        }
        let token = instanceToken
        let health = try await daemon.verifyReviewBinding(revision: revision)
        let rows = try await daemon.get([Approval].self, "/approvals", revision: revision)
        guard available, revision == self.revision, token == instanceToken else {
            throw DaemonError(message: L("无法确认通知对应的 daemon 实例。"))
        }
        return (health, rows)
    }

    private func verifyNotificationApproval(id: String, revision: UUID) async throws -> (Approval, String) {
        let (health, rows) = try await notificationApprovalSnapshot(revision: revision)
        guard canReviewApprovalNotifications, let instance = health.instanceId else {
            throw DaemonError(message: L("当前 daemon 支持在审批栏处理请求。"))
        }
        let fresh = rows.map { row in row.withStatus(review.status(of: row)) }
        let eligibility = ApprovalEligibility.of(id: id, in: fresh,
                                                  busy: decisions.union(checkingApprovals),
                                                  uncertain: uncertainApprovals)
        guard eligibility.isReady, let request = fresh.first(where: { $0.id == id }) else {
            throw DaemonError(message: eligibility.message)
        }
        return (request, instance)
    }

    func refreshApprovals() { refresh([.approvals]) }

    /// The daemon's current approvals, read directly.
    ///
    /// Not the event-fed list: a caller that has to prove *which* card belongs to
    /// its own request cannot rely on a cache filled by an asynchronous stream.
    func approvalsSnapshot() async throws -> [Approval] {
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return try await daemon.get([Approval].self, "/approvals", revision: revision)
    }

    /// The daemon's current approvals, read fresh for a batch step, carrying the
    /// instance they came from.
    ///
    /// Deliberately a direct read rather than the cached list: a batch must
    /// decide against what is pending *now*, and a cached snapshot is exactly
    /// what let a stale plan act on an already-decided request. The revision is
    /// returned alongside the rows so the caller compares it against the frozen
    /// plan instead of trusting whichever instance answered.
    func approvalSnapshot() async -> Result<ApprovalSnapshot, any Error> {
        guard available, let daemon, let revision else {
            return .failure(DaemonError(message: L("本地服务不可用。")))
        }
        do {
            let rows = try await daemon.get([Approval].self, "/approvals", revision: revision)
            // Read again after the await: the stream can have moved the
            // workspace to another instance while the request was in flight,
            // and then these rows belong to the old one.
            return .success(ApprovalSnapshot(revision: self.revision, rows: rows))
        } catch {
            return .failure(error)
        }
    }

    /// One rejection, awaited, bound to the instance the plan was confirmed
    /// against. The batch needs the real result before deciding whether to
    /// continue, so this cannot reuse the fire-and-forget `respond`.
    ///
    /// `revision` is the frozen one. Passing it in (rather than reading the
    /// workspace's current one) is what makes "the instance changed" detectable:
    /// if the two differ, the frozen ids no longer mean what the user saw and
    /// nothing is sent.
    ///
    /// The eligibility checks are the single-card path's own, shared through
    /// `ApprovalEligibility`, so a request whose reply was lost, one already
    /// being decided here, and one another client settled are all refused the
    /// same way a batch step refuses them.
    func rejectApproval(_ id: String, revision frozen: UUID) async -> Result<Void, any Error> {
        guard available, let daemon, let revision else {
            return .failure(DaemonError(message: L("本地服务不可用。")))
        }
        guard revision == frozen else {
            return .failure(ApprovalInstanceChanged())
        }
        guard !uncertainApprovals.contains(id) else {
            return .failure(DaemonError(message: L("上次结果待确认，请先核对再决定。")))
        }
        guard !decisions.contains(id), !checkingApprovals.contains(id) else {
            return .failure(DaemonError(message: L("该审批正在处理中。")))
        }
        guard let request = review.pending.first(where: { $0.id == id }),
              let expiresAt = request.expiresAt, expiresAt > .now else {
            return .failure(DaemonError(message: L("该审批已过期或不在待办中。")))
        }
        decisions.insert(id)
        defer { decisions.remove(id) }
        do {
            let result = try await daemon.post(
                Acknowledgment.self,
                "/approvals/\(DaemonSettings.pathSegment(id))/reject",
                revision: revision)
            // Checked again after the write's reply: an instance change during
            // the POST means this client cannot claim what the result means.
            guard revision == self.revision else {
                uncertainDecisionIDs.insert(id)
                return .failure(ApprovalInstanceChanged(
                    L("daemon 实例在提交期间变化，拒绝结果待确认。")))
            }
            try Self.acknowledge(result)
            review.markDecided(id, status: "rejected")
            refresh([.approvals])
            if auditRequested { queryAudit(review.auditQuery) }
            return .success(())
        } catch let error as DaemonError where error.kind == .resultUnknown {
            uncertainDecisionIDs.insert(id)
            return .failure(error)
        } catch {
            return .failure(error)
        }
    }

    /// A short, user-facing explanation for an action the window could not
    /// complete. It never replaces an error, and it clears on the next action.
    func noteAction(_ message: String) {
        actionError = nil
        actionNotice = message
    }

    /// A failure notice shown in the bottom strip (for example a refused
    /// clipboard copy). Cleared by the next action.
    func noteError(_ message: String) {
        actionNotice = nil
        actionError = message
    }

    // MARK: - Approval posture (PM11)

    /// Read the daemon's current posture.
    ///
    /// A read never writes: an unreadable or unknown value is reported as such and
    /// left alone. An unknown mode string is kept verbatim so the UI can say
    /// "unknown" instead of showing a mode the daemon did not send.
    var approvalPolicyTarget: ApprovalPolicyTarget? {
        guard available, remoteServiceName == nil || remoteManagementSupported,
              let health = daemonHealth else { return nil }
        return ApprovalPolicyTarget(generation: instanceToken, directory: health.configDir,
                                    editorSupported: health.supports("approval.policy_editor"),
                                    recoveryOrigin: remoteApprovalRecoveryOrigin)
    }

    var approvalPolicyClient: ApprovalPolicyClient? {
        guard let target = approvalPolicyTarget, let daemon, let revision else { return nil }
        let serverInstance = daemonHealth?.instanceId
        return ApprovalPolicyClient(
            target: target,
            isCurrent: { [weak self] in self?.approvalPolicyTarget == target },
            read: {
                if target.editorSupported {
                    return try await daemon.get(ApprovalPolicySnapshot.self, "/approval/policies/editor",
                                                revision: revision)
                }
                let policies = try await daemon.get([ApprovalPolicy].self, "/approval/policies", revision: revision)
                return ApprovalPolicySnapshot(source: nil, revision: nil, rules: policies.map {
                    ApprovalPolicyRule(policy: $0)
                })
            },
            write: { edit in
                guard target.editorSupported else { throw DaemonError(message: L("此版本仅可查看审批策略。")) }
                return try await daemon.mutate(ApprovalPolicySnapshot.self, "/approval/policies/editor",
                                               method: "PUT", body: edit, revision: revision,
                                               approvalInstance: serverInstance)
            },
            preview: { request in
                guard target.editorSupported else { throw DaemonError(message: L("此版本仅可查看审批策略。")) }
                return try await daemon.mutateDefinitive(ApprovalPolicyPreview.self, "/approval/policies/preview",
                                                         method: "POST", body: request, revision: revision,
                                                         approvalInstance: serverInstance)
            })
    }

    func refreshApprovalMode() async {
        guard available, let daemon, let revision, supports(.approvalMode) else { return }
        do {
            let value = try await daemon.get(ApprovalModeResponse.self, "/approval/mode",
                                             revision: revision)
            guard revision == self.revision else { return }
            var next = ApprovalModeState()
            next.readAt = .now
            if let known = ApprovalMode(rawValue: value.mode) {
                next.mode = known
            } else {
                next.unknownMode = value.mode
            }
            // A successful read is what clears "结果待确认".
            approvalMode = next
        } catch {
            guard revision == self.revision else { return }
            approvalMode.error = error.localizedDescription
        }
    }

    /// Freeze a confirmation plan for `target` against the current daemon
    /// instance. Only a target that genuinely needs confirmation gets a plan.
    func makeApprovalModePlan(for target: ApprovalMode) -> ApprovalModePlan? {
        guard available, let revision, supports(.approvalMode),
              approvalMode.isKnown, !approvalMode.writing else { return nil }
        let current = approvalMode.mode ?? .ask
        guard current.requiresConfirmation(to: target) else { return nil }
        return ApprovalModePlan(id: UUID(), target: target,
                                fromMode: approvalMode.mode,
                                fromUnknownMode: approvalMode.unknownMode,
                                requiresConfirmation: true,
                                revision: revision, generation: generation)
    }

    /// Execute a frozen confirmation plan. Refuses before sending a request when
    /// the instance/revision/generation or the observed posture changed.
    @discardableResult
    func confirmApprovalMode(_ plan: ApprovalModePlan) async -> ApprovalModePlanOutcome {
        guard plan.requiresConfirmation else {
            let message = L("操作已失效：该切换没有可验证的确认信息，未发送请求。请重新选择模式。")
            approvalMode.error = message
            noteAction(message)
            return .rejected(message)
        }
        guard available, let revision, supports(.approvalMode) else {
            let message = L("操作已失效：daemon 未连接或当前实例不支持切换审批模式，未发送请求。请刷新后重试。")
            approvalMode.error = message
            noteAction(message)
            return .rejected(message)
        }
        guard plan.revision == revision, plan.generation == generation else {
            let message = L("操作已失效：daemon 实例已变化，切换未发送。请重新读取状态后再次选择。")
            approvalMode.error = message
            noteAction(message)
            return .rejected(message)
        }
        guard approvalMode.mode == plan.fromMode,
              approvalMode.unknownMode == plan.fromUnknownMode,
              !approvalMode.writing else {
            let message = L("审批模式状态已在确认期间变化，旧确认已失效，未发送请求。请重新读取后再选择。")
            await refreshApprovalMode()
            approvalMode.error = message
            noteAction(message)
            return .rejected(message)
        }
        let current = approvalMode.mode ?? .ask
        guard current.requiresConfirmation(to: plan.target) else {
            let message = L("审批模式状态已变化，旧确认已失效，未发送请求。请重新读取后再选择。")
            await refreshApprovalMode()
            approvalMode.error = message
            noteAction(message)
            return .rejected(message)
        }
        return await applyApprovalMode(plan.target, frozenRevision: revision,
                                       frozenGeneration: generation)
    }

    /// Switch the posture. `target` is the value the user confirmed.
    ///
    /// The whole write is bound to the revision it started on: the frozen target
    /// and the frozen instance travel together, so a late reply from an old daemon
    /// cannot claim the new one's state. A lost reply becomes `uncertain` and is
    /// **not** retried — the panel offers a re-read instead.
    func setApprovalMode(_ target: ApprovalMode) async {
        _ = await applyApprovalMode(target, frozenRevision: nil, frozenGeneration: nil)
    }

    private func applyApprovalMode(_ target: ApprovalMode, frozenRevision: UUID?,
                                   frozenGeneration: UUID?) async -> ApprovalModePlanOutcome {
        guard available, let daemon, let revision, supports(.approvalMode) else {
            let message = L("操作未发送：daemon 未连接或当前实例不支持切换审批模式。")
            if frozenRevision != nil {
                approvalMode.error = message
                noteAction(message)
            }
            return .rejected(message)
        }
        if let frozenRevision, let frozenGeneration {
            guard frozenRevision == revision, frozenGeneration == generation else {
                let message = L("操作已失效：daemon 实例已变化，切换未发送。请重新读取状态后再次选择。")
                approvalMode.error = message
                noteAction(message)
                return .rejected(message)
            }
        }
        guard !approvalMode.writing else {
            let message = L("已有审批模式切换正在进行，请稍候。")
            if frozenRevision != nil {
                approvalMode.error = message
                noteAction(message)
            }
            return .rejected(message)
        }
        let startedRevision = revision
        let startedGeneration = generation
        approvalModeTarget = target
        approvalMode.writing = true
        approvalMode.error = nil
        defer {
            if startedGeneration == generation {
                approvalMode.writing = false
                approvalModeTarget = nil
            }
        }
        do {
            // `PUT`, not `POST`: the route is registered as `get(...).put(...)`,
            // so a POST answers 405 and the mode would never change.
            let response = try await daemon.mutate(
                ApprovalModeResponse.self, "/approval/mode", method: "PUT",
                body: ApprovalModeUpdate(mode: target.wireValue), revision: startedRevision)
            guard startedGeneration == generation, startedRevision == self.revision else {
                return .rejected(L("切换结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            // The daemon answers with what it persisted, not with what was asked
            // for — so this is already a read-back. A different value than the one
            // requested is reported as-is rather than being overwritten.
            var next = ApprovalModeState()
            next.readAt = .now
            if let known = ApprovalMode(rawValue: response.mode) {
                next.mode = known
            } else {
                next.unknownMode = response.mode
            }
            approvalMode = next
            noteAction(L("审批模式已切换为「\(next.displayTitle)」。"))
            return .applied
        } catch let error as DaemonError where error.kind == .resultUnknown {
            guard startedGeneration == generation, startedRevision == self.revision else {
                return .rejected(L("切换结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            // The write may have landed. Never resend; ask the user to re-read.
            approvalMode.uncertain = true
            let message = L("切换结果待确认：\(error.localizedDescription)")
            approvalMode.error = message
            noteAction(L("审批模式切换结果待确认，请刷新核对。未自动重发。"))
            return .unknown(message)
        } catch {
            guard startedGeneration == generation, startedRevision == self.revision else {
                return .rejected(L("切换结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            approvalMode.error = error.localizedDescription
            // A failed write leaves the previous value in place and says so.
            noteAction(L("审批模式未改变：\(error.localizedDescription)"))
            return .failed(error.localizedDescription)
        }
    }

    /// Report the result of a locate request.
    ///
    /// A successful reveal says nothing — the scroll and the highlight are the
    /// feedback. A failure explains itself, because "nothing happened" and "the
    /// record is gone" look identical otherwise.
    func finishLocate(_ outcome: LocateRequest.Outcome) {
        locateRequest = nil
        locateNotice = outcome.message
        if let message = outcome.message { noteAction(message) }
    }

    /// The single insertion entry point. Every surface calls this and nothing
    /// else, so the preview rule cannot differ between the toolbar and the menu
    /// bar.
    ///
    /// A multi-line snippet does not send: it parks the plan in
    /// `pendingSnippet` for `MainWindow` to confirm. Everything else goes
    /// straight through `deliverSnippet`, which re-checks the target and returns
    /// what the terminal actually did.
    @discardableResult
    func insertSnippet(_ snippet: Snippet, from entryPoint: SnippetEntryPoint,
                       pageDisplayed: Bool) -> SnippetInsertionOutcome {
        guard let plan = planSnippet(snippet, from: entryPoint, pageDisplayed: pageDisplayed) else {
            return .emptySnippet
        }
        if plan.needsPreview {
            // Nothing is sent yet. The confirmation is the window's, so the two
            // menus produce the same dialog and the same outcome.
            pendingSnippet = plan
            return .cancelled
        }
        return deliverSnippet(plan, pageDisplayed: pageDisplayed)
    }

    /// Confirms a parked plan. Called only from the window's dialog.
    @discardableResult
    func confirmSnippet(_ plan: SnippetPlan, pageDisplayed: Bool) -> SnippetInsertionOutcome {
        pendingSnippet = nil
        return deliverSnippet(plan, pageDisplayed: pageDisplayed)
    }

    /// Dismisses a parked plan. Zero bytes are sent; the notice says so, because
    /// "nothing happened" is the reassurance a cancel needs.
    func cancelSnippet() {
        pendingSnippet = nil
        noteAction(SnippetInsertionOutcome.cancelled.message)
    }

    // MARK: - Audit insertion (a frozen target, not "whatever is active now")

    /// The generation of the newest confirmed audit insertion.
    ///
    /// A second confirmation bumps this, so a slower first delivery can tell it
    /// has been superseded instead of landing after the newer one.
    private(set) var auditInsertionGeneration = 0
    /// The plan waiting for the terminal page and focus, if any.
    private(set) var pendingAuditInsertion: AuditInsertionPlan?

    /// Freeze a confirmed audit insertion. Nothing is sent here.
    ///
    /// Returns the plan the caller should carry; the pane identity, terminal id,
    /// host, instance and text are all captured now and never re-derived.
    func beginAuditInsertion(pane: TerminalSession, command: String,
                             entryId: String) -> AuditInsertionPlan {
        auditInsertionGeneration += 1
        let plan = AuditInsertionPlan(
            paneId: pane.id, terminalId: pane.terminalId, host: pane.host,
            revision: hostRevision, command: command, entryId: entryId,
            paneTitle: pane.title, generation: auditInsertionGeneration)
        pendingAuditInsertion = plan
        return plan
    }

    /// Drop a plan without sending anything.
    func cancelAuditInsertion(reason: String? = nil) {
        pendingAuditInsertion = nil
        if let reason { noteAction(reason) }
    }

    /// Why a frozen plan can no longer be delivered, checked against live state.
    ///
    /// Deliberately does *not* look at `tabs.current`: the whole defect was
    /// judging the target by what happened to be active. The frozen pane is
    /// resolved by identity and judged on its own state.
    func auditInsertionInvalidity(_ plan: AuditInsertionPlan,
                                  generation: Int) -> AuditInsertionPlan.Invalidity? {
        // A newer confirmation wins outright; the older one is not retried.
        guard generation == auditInsertionGeneration else { return .superseded }
        guard let session = tabs.sessions.first(where: { $0.id == plan.paneId }) else {
            return .paneGone
        }
        if session.isClosed { return .paneClosed }
        if session.host != plan.host { return .hostChanged(session.host) }
        // A reconnect under the same host is a different shell: the confirmed
        // session is gone even though the pane object survived.
        if let frozen = plan.terminalId, session.terminalId != frozen {
            return .terminalReplaced
        }
        if let revision = plan.revision, revision != hostRevision { return .instanceChanged }
        if !tabs.displayed { return .pageHidden }
        if !session.isAttached || !session.visible { return .notConnected }
        if session.view.isComposing { return .composing }
        if !session.view.holdsFirstResponder || !NSApp.isActive { return .notFocused }
        return nil
    }

    /// Deliver a frozen plan, if the frozen target is still the right one.
    ///
    /// The text goes through the same `TerminalSession.insertSnippet` call as
    /// every other snippet entry point, so Ghostty's paste protection, the input
    /// queue limit and the no-trailing-newline rule all still apply. A refusal
    /// is reported, never retried into another pane.
    @discardableResult
    func deliverAuditInsertion(_ plan: AuditInsertionPlan) -> SnippetInsertionOutcome {
        if let invalid = auditInsertionInvalidity(plan, generation: plan.generation) {
            pendingAuditInsertion = nil
            return record(.init(auditInvalidity: invalid), plan: plan)
        }
        guard let session = tabs.sessions.first(where: { $0.id == plan.paneId }) else {
            pendingAuditInsertion = nil
            return record(.targetClosed, plan: plan)
        }
        guard let insertion = plan.insertion else {
            pendingAuditInsertion = nil
            return record(.emptySnippet, plan: plan)
        }
        // A multi-line command parks for confirmation, exactly as it does from
        // the toolbar — but the parked plan carries the frozen pane, so the
        // dialog cannot deliver it anywhere else.
        if insertion.needsPreview {
            pendingSnippet = SnippetPlan(
                snippet: Snippet(name: L("审计命令"), command: plan.command, description: nil),
                insertion: insertion, entryPoint: .other,
                target: plan.paneId, host: plan.host,
                composing: session.view.isComposing)
            pendingAuditInsertion = nil
            return .cancelled
        }
        let outcome = session.insertSnippet(insertion, pageDisplayed: tabs.displayed)
        pendingAuditInsertion = nil
        return record(outcome, plan: plan)
    }

    /// One notice per audit insertion, from one place.
    @discardableResult
    private func record(_ outcome: SnippetInsertionOutcome,
                        plan: AuditInsertionPlan) -> SnippetInsertionOutcome {
        switch outcome {
        case .inserted:
            noteAction(L("已插入到「\(plan.paneTitle)」的输入行，未回车执行。"))
        case .cancelled:
            noteAction(L("命令包含换行，已停在确认框；确认后仍不会自动回车。"))
        default:
            noteAction(L("插入未完成：\(outcome.message)"))
        }
        return outcome
    }

    /// Builds the plan for a snippet, whichever entry point asked for it.
    ///
    /// The rule, the target identity and the result are the same everywhere. The
    /// pane and host are captured *now*: a preview that stays open while the
    /// user switches tabs must not deliver into the new pane.
    func planSnippet(_ snippet: Snippet, from entryPoint: SnippetEntryPoint,
                     pageDisplayed: Bool) -> SnippetPlan? {
        guard let insertion = SnippetInsertion.prepare(snippet.command) else {
            noteAction(SnippetInsertionOutcome.emptySnippet.message)
            return nil
        }
        let session = tabs.current
        return SnippetPlan(snippet: snippet, insertion: insertion, entryPoint: entryPoint,
                           target: session?.id, host: session?.displayHost,
                           composing: session?.view.isComposing ?? false)
    }

    /// Delivers a prepared plan and reports what actually happened.
    ///
    /// This is the only place a snippet reaches a terminal. The checks run here,
    /// immediately before the bytes, rather than when a menu was built: the
    /// active pane, the page, the connection and the input method can all change
    /// while a confirmation is open.
    @discardableResult
    func deliverSnippet(_ plan: SnippetPlan, pageDisplayed: Bool) -> SnippetInsertionOutcome {
        if let blocked = plan.blocked {
            return record(blocked, plan: plan)
        }
        guard let session = tabs.current else {
            return record(.noTerminal, plan: plan)
        }
        // The pane identity is the guard against a preview delivering into
        // whatever became active while it was open. A closed original pane and a
        // switched one are reported separately because the advice differs.
        if let target = plan.target, target != session.id {
            let original = tabs.sessions.first { $0.id == target }
            let outcome: SnippetInsertionOutcome = (original == nil || original?.isClosed == true)
                ? .targetClosed : .targetChanged
            return record(outcome, plan: plan)
        }
        let outcome = session.insertSnippet(plan.insertion, pageDisplayed: pageDisplayed)
        return record(outcome, plan: plan)
    }

    /// One notice per attempt, from one place. The message names the snippet so
    /// a refusal is attributable, and it never claims the remote executed
    /// anything.
    @discardableResult
    private func record(_ outcome: SnippetInsertionOutcome,
                        plan: SnippetPlan) -> SnippetInsertionOutcome {
        switch outcome {
        case .inserted:
            noteAction(L("已插入片段「\(plan.snippet.name)」，未回车执行。"))
        default:
            noteAction(L("片段「\(plan.snippet.name)」：\(outcome.message)"))
        }
        return outcome
    }

    func recheckApproval(_ id: String) {
        guard available else { return }
        checkingApprovals.insert(id)
        refreshApprovals()
    }

    func setGate(paused: Bool, reason: String?) {
        guard available, remoteServiceName == nil || remoteManagementSupported,
              let daemon, let revision, let gate, gate.paused != paused, !gateChanging else { return }
        gateChanging = true
        perform {
            _ = try await daemon.post(Gate.self, "/gate/\(paused ? "pause" : "resume")",
                                      body: Gate.Update(reason: reason), revision: revision)
        } finished: { _ in
            self.gateAwaitingSnapshot = true
            self.refresh([.gate, .approvals])
        }
    }

    func configureWorkRecovery(profile: URL?, remoteKey: String? = nil) {
        directoryQueueRecovery.configure(profile: profile, remoteKey: remoteKey)
        workRecovery.configure(profile: profile, remoteKey: remoteKey, approvalOrigin: remoteApprovalRecoveryOrigin)
        workRecovery.observe(.approvalPolicy) { [weak self] in
            guard let self, remoteServiceName == nil || remoteApprovalRecoveryOrigin != nil else { return nil }
            return approvalPolicies.workDraft.map(WorkRecoveryRecord.Payload.approvalPolicy)
        }
        workRecovery.observe(.terminal) { [weak self] in
            guard let self else { return nil }
            return tabs.workDraft()
                .map(WorkRecoveryRecord.Payload.terminal)
        }
    }

    @discardableResult
    func restoreWorkDraft(_ record: WorkRecoveryRecord, showWindows: Bool = true) -> Bool {
        switch record.payload {
        case .playbook: return playbooks.restore(record, show: showWindows)
        case .snippet(let state):
            guard snippets.supported, recoveredSnippet == nil, workRecovery.activate(record) else { return false }
            recoveredSnippet = state
            return true
        case .single, .batch: return execution.restore(record, show: showWindows)
        case .approvalPolicy(let draft):
            guard approvalPolicies.canRestoreWorkDraft, (try? draft.validate()) != nil,
                  remoteServiceName == nil || approvalPolicyTarget?.editorSupported == true,
                  draft.remoteOrigin == remoteApprovalRecoveryOrigin,
                  workRecovery.activate(record) else { return false }
            approvalPolicies.restore(draft)
            if remoteServiceName == nil {
                settingsSection = .review
            } else {
                remoteApprovalRecoveryRequested = true
            }
            if let client = approvalPolicyClient {
                Task { await approvalPolicies.reload(client) }
            }
            return true
        case .terminal(let state):
            guard tabs.tabs.isEmpty, (try? state.validate()) != nil,
                  workRecovery.activate(record), tabs.restoreWorkDraft(state) else { return false }
            mainPageRequest = .terminal
            return true
        }
    }

    var localTerminalUnavailable: String? {
        guard remoteServiceName == nil, isPresentedService, available, daemon != nil, revision != nil else {
            return L("服务不可用")
        }
        guard hostCapabilities.contains("terminal.local"), daemonHealth?.instanceId.flatMap(UUID.init(uuidString:)) != nil else {
            return L("当前 daemon 不支持这项功能。更新 daemon 后可用，其他功能不受影响。")
        }
        return nil
    }

    func localTerminalUnavailable(environmentID id: String) -> String? {
        if let reason = localTerminalUnavailable { return reason }
        if id == "local" { return nil }
        guard hostCapabilities.contains("terminal.local.environments"),
              hostCapabilities.contains("local-environments.list") else {
            return L("当前 daemon 不支持这项功能。更新 daemon 后可用，其他功能不受影响。")
        }
        if let failure = localEnvironments.failure { return failure }
        guard localEnvironmentsLoaded, let row = localEnvironments.environment(id: id) else {
            return L("未找到此终端环境，请刷新环境列表。")
        }
        return row.terminalDisabledReason
    }

    func canReopen(_ pane: TerminalSession) -> Bool {
        if let id = pane.localEnvironmentID {
            return tabs.containing(pane) != nil && localTerminalUnavailable(environmentID: id) == nil
        }
        return canReconnectRestoredPane(pane) || (pane.recoveryIntent == nil && hosts.contains(where: pane.matches))
    }

    func openLocalTerminal(reopening old: TerminalSession? = nil, split direction: TerminalSplitDirection? = nil) {
        let inheritedID = direction == nil ? nil : terminal?.localEnvironmentID
        openLocalTerminal(environmentID: old?.localEnvironmentID ?? inheritedID ?? "local", reopening: old, split: direction)
    }

    func openLocalTerminal(environmentID: String, split: TerminalSplitDirection? = nil, startDirectory: String? = nil) {
        openLocalTerminal(environmentID: environmentID, reopening: nil, split: split, startDirectory: startDirectory)
    }

    private func openLocalTerminal(environmentID id: String, reopening old: TerminalSession?,
                                   split direction: TerminalSplitDirection?, startDirectory: String? = nil) {
        if let reason = localTerminalUnavailable(environmentID: id) { noteError(reason); return }
        guard let daemon, let revision, direction == nil || tabs.displayed,
              let pane = tabs.openLocal(environmentID: id, reopening: old, split: direction) else { return }
        selectLocalTerminalRow()
        mainPageRequest = .terminal
        configureTerminalView(pane)
        pane.start(on: daemon, revision: revision, capabilities: hostCapabilities, startDirectory: startDirectory)
    }

    func canReconnectRestoredPane(_ pane: TerminalSession) -> Bool {
        if pane.isLocalShell { return pane.recoveryIntent != nil && canReopen(pane) }
        guard remoteAllowsTerminal, available, hostsLoaded, hostCapabilities.contains("terminal.bound_route"),
              let intent = pane.recoveryIntent,
              let digest = intent.route, let route = sharedHostRoute(pane.host),
              FileDraftRecord.routeSHA256(route) == digest else { return false }
        if remoteServiceName != nil {
            guard let instance = daemonHealth?.instanceId, instance == intent.remoteInstance else { return false }
        }
        return true
    }

    func restoredPaneNotice(_ pane: TerminalSession) -> String? {
        guard pane.recoveryIntent != nil, !canReconnectRestoredPane(pane) else { return nil }
        if let id = pane.localEnvironmentID { return localTerminalUnavailable(environmentID: id) }
        if !available { return L("daemon 未连接。") }
        if !hostCapabilities.contains("terminal.bound_route") {
            return L("当前 daemon 不支持这项功能。更新 daemon 后可用，其他功能不受影响。")
        }
        return L("原主机或服务已变化，无法重新连接恢复的窗格。")
    }

    private func reconnectRestoredPane(_ pane: TerminalSession) {
        guard canReconnectRestoredPane(pane), let route = sharedHostRoute(pane.host),
              let daemon, let revision else {
            noteError(L("原主机或服务已变化，无法重新连接恢复的窗格。"))
            return
        }
        perform {
            try await self.verifySharedHostRoutes([route], revision: revision)
            guard self.revision == revision, self.canReconnectRestoredPane(pane),
                  let fresh = self.tabs.replaceRecoveredPane(pane, with: route.host) else { return }
            self.selected = fresh.host
            self.startTerminal(fresh, on: daemon, revision: revision, restoredRoute: RemoteEditorRoutePayload(route: route))
        } finished: { _ in }
    }

    private func quickTerminalRoute(_ host: String) -> SharedHostRoute? {
        guard available, remoteAllowsTerminal, hostCapabilities.contains("terminal.bound_route"),
              daemon != nil, revision != nil, remoteWorkflow.active == nil, !remoteWorkflow.busy,
              quickTerminal.session == nil, host != "local", !host.hasPrefix("local:"),
              let route = sharedHostRoute(host),
              route.host.initCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        else { return nil }
        return route
    }

    func canOpenQuickTerminal(host: String) -> Bool { quickTerminalRoute(host) != nil }

    func quickTerminalHelp(host: String) -> String {
        if available && !hostCapabilities.contains("terminal.bound_route") {
            return L("当前 daemon 不支持这项功能。更新 daemon 后可用，其他功能不受影响。")
        }
        if let command = hosts.first(where: { $0.name == host })?.initCommand,
           !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("此主机配置了登录后自动执行命令。请使用主终端连接。")
        }
        if quickTerminal.session != nil { return L("请先关闭或移入已打开的快捷终端。") }
        return L("快捷终端使用当前服务中的 SSH 主机。")
    }

    func canOpenApprovalQuickTerminal(_ request: Approval) -> Bool {
        guard approvals.contains(request), let route = quickTerminalRoute(request.host) else { return false }
        return request.context?.hostAddress.map { $0 == route.host.host } ?? true
    }

    func prepareAuditQuickTerminal(_ entry: AuditEntry) -> QuickTerminalPlan? {
        guard let route = quickTerminalRoute(entry.host),
              let command = AuditReplay.of(entry).insertableText,
              QuickTerminalPlan.prepare(command) != nil
        else { return nil }
        return QuickTerminalPlan(route: route, command: command, instance: instanceToken,
                                 revision: hostRevision, service: remoteServiceName)
    }

    func isCurrentAuditQuickTerminal(_ plan: QuickTerminalPlan) -> Bool {
        instanceToken == plan.instance && hostRevision == plan.revision
            && remoteServiceName == plan.service
            && quickTerminalRoute(plan.route.host.name).map(RemoteEditorRoutePayload.init)
                == RemoteEditorRoutePayload(route: plan.route)
    }

    func openQuickTerminal(host: String, command: String?) {
        guard let route = quickTerminalRoute(host), let daemon, let revision else { return }
        let prefill = command.flatMap(QuickTerminalPlan.prepare)
        guard command == nil || prefill != nil else { return }
        let session = tabs.makeQuickTerminal(for: route.host)
        session.prepareQuickPrefill(prefill)
        quickTerminal.open(session, workspace: self)
        startTerminal(session, on: daemon, revision: revision, restoredRoute: RemoteEditorRoutePayload(route: route))
    }

    func moveQuickTerminalToTabs() {
        guard available, let session = quickTerminal.takeLiveSession() else { return }
        tabs.adoptQuickTerminal(session)
        selectTerminal(session)
        mainPageRequest = .terminal
        broadcastLiveDidChange()
    }

    func openTerminal(for host: String, newTab: Bool = false, reopening: TerminalSession? = nil,
                      expectedRoute: SharedHostRoute? = nil) {
        if let reopening, reopening.isLocalShell {
            openLocalTerminal(reopening: reopening)
            return
        }
        if let reopening, reopening.recoveryIntent != nil {
            reconnectRestoredPane(reopening)
            return
        }
        guard remoteAllowsTerminal, let profile = hosts.first(where: { $0.name == host }) else { return }
        if !newTab, reopening == nil, let existing = tabs.existing(for: profile) {
            selectTerminal(existing)
            return
        }
        guard available, let daemon, let revision else { return }
        if let reopening {
            guard reopening.isClosed, reopening.matches(profile), tabs.containing(reopening) != nil else { return }
        }
        selected = host
        let directoryRoute = remoteServiceName == nil ? sharedHostRoute(host).map(FileDraftRecord.routeSHA256) : nil
        let session = tabs.insert(profile, reopening: reopening, directoryRoute: directoryRoute)
        startTerminal(session, on: daemon, revision: revision,
                      restoredRoute: expectedRoute.map(RemoteEditorRoutePayload.init))
    }

    func canSplit(_ direction: TerminalSplitDirection, host: String? = nil) -> Bool {
        guard remoteAllowsTerminal, available, tabs.displayed, tabs.canSplit(direction) else { return false }
        if let host { return hosts.contains { $0.name == host } }
        if let id = terminal?.localEnvironmentID { return localTerminalUnavailable(environmentID: id) == nil }
        return terminal.map { session in hosts.contains(where: session.matches) } ?? false
    }

    func splitTerminal(_ direction: TerminalSplitDirection, host: String? = nil) {
        guard canSplit(direction, host: host) else { return }
        if host == nil, terminal?.isLocalShell == true {
            openLocalTerminal(split: direction)
            return
        }
        guard let daemon, let revision,
              let profile = hosts.first(where: { $0.name == (host ?? terminal?.host) }),
              let session = tabs.split(profile, direction: direction) else { return }
        selected = profile.name
        startTerminal(session, on: daemon, revision: revision)
    }

    private func configureTerminalView(_ session: TerminalSession) {
        session.view.activatePane = { [weak self, weak session] in
            guard let self, let session, tabs.focusFromView(session) else { return }
            selectResource(for: session)
        }
        session.view.copyCenter = clipboard
        session.view.copyReport = { [weak self] message, isError in
            guard let self else { return }
            if isError { self.noteError(message) } else { self.noteAction(message) }
        }
        session.view.highlightRules = rules.highlightRules
        session.view.runSelection = { [weak self, weak session] text in
            guard let self, let session, !session.isClosed else { return }
            self.execution.launch(target: session.executionTarget, command: text)
        }
    }

    private func startTerminal(_ session: TerminalSession, on daemon: Daemon, revision: UUID,
                               restoredRoute: RemoteEditorRoutePayload? = nil) {
        session.recoveryRouteDigest = sharedHostRoute(session.host).map(FileDraftRecord.routeSHA256)
        let recoveryHost = session.host
        session.files.bindDirectoryRecovery(directoryQueueRecovery, host: recoveryHost,
            routeDigest: session.recoveryRouteDigest, instance: directoryQueueInstance) { [weak self] in
            guard let self, self.hostRevision == revision, self.matchesDirectoryQueueProfile,
                  let route = self.sharedHostRoute(recoveryHost) else { throw DirectoryQueueIssue.stale }
            try await self.verifySharedHostRoutes([route], revision: revision, strict: true)
            return FileDraftRecord.routeSHA256(route)
        }
        session.recoveryRemoteInstance = remoteServiceName == nil ? nil : daemonHealth?.instanceId
        configureTerminalView(session)
        let expectedFileRoute = remoteServiceName == nil ? nil : sharedHostRoute(session.host).map(RemoteEditorRoutePayload.init)
        let terminalRoute = restoredRoute ?? (hasSharedCapability("terminal.bound_route") ? expectedFileRoute : nil)
        let attempt = beginRecentSSHAttempt(session.host)
        let instance = instanceToken
        session.start(on: daemon, revision: revision, capabilities: hostCapabilities,
                      expectedFileRoute: expectedFileRoute, restoredRoute: terminalRoute,
                      streamRecoveryScope: streamRecoveryScope) { [weak self] outcome in
            self?.finishRecentSSHAttempt(attempt, with: outcome, instance: instance)
        }
    }

    /// The panes a broadcast may target: every live terminal this client opened,
    /// across all tabs and splits, that actually holds a daemon `terminal_id`.
    ///
    /// A pane that is still opening, or one whose socket closed, has no id the
    /// daemon could resolve, so it is not offered. Two panes on one host are two
    /// entries because their `terminal_id`s differ.
    func broadcastCandidates() -> [BroadcastCandidate] {
        guard let revision else { return [] }
        return tabs.sessions.compactMap { session in
            guard session.isAttached, let id = session.terminalId, !id.isEmpty else { return nil }
            let tab = tabs.tabs.first { $0.sessions.contains { $0 === session } }
            return BroadcastCandidate(
                terminalId: id, host: session.host, address: session.address,
                tabTitle: session.isLocalShell || session.sshHost == "local" || session.sshHost?.hasPrefix("local:") == true
                    ? session.displayHost : (tab?.title ?? session.title),
                paneNumber: session.number, revision: revision)
        }
    }

    /// Push the current highlight rules into every live terminal pane. Only the
    /// rendering layer changes; VT output and selection text are untouched.
    func applyHighlightRulesToTerminals() {
        let current = rules.highlightRules
        for session in tabs.sessions {
            session.view.highlightRules = current
        }
        quickTerminal.session?.view.highlightRules = current
    }

    /// Re-reads everything a configuration write (snapshot restore, template
    /// apply, team import, cloud restore) can have changed.
    ///
    /// Hosts, groups, connections, approvals, gate, snippets, tunnels,
    /// credentials, local environments and the integration views are all
    /// daemon-owned and may have moved. Stores that cache configuration also
    /// reload their own lists, so the UI shows what the daemon now holds rather
    /// than what the client sent.
    func configDidChange() {
        refresh()
        snippets.reload()
        tunnels.reload()
        credentials.refresh()
        if supports(.approvalMode) { Task { [weak self] in await self?.refreshApprovalMode() } }
        Task { [weak self] in await self?.refreshLocalEnvironments() }
        Task { [weak self] in
            guard let self, self.available else { return }
            await self.integrations.refreshAll()
            await self.configSync.reloadAfterExternalChange()
            await self.webdav.loadConfig(force: true)
            await self.rules.loadAlgo(force: true)
            await self.rules.loadRedactRules(force: true)
            await self.rules.loadHighlightRules(force: true)
            await self.rules.loadWebhook(force: true)
            await self.recordings.refresh()
        }
    }

    /// Open the broadcast sheet with the panes connected right now.
    ///
    /// The live target set is read from the authoritative workspace every time
    /// the model asks, so closing a pane, a reconnect with a new terminal id or
    /// a daemon instance change invalidates the frozen preview immediately.
    func openBroadcast() {
        guard let daemon, let revision else { return }
        broadcast.setLiveProvider { [weak self] in
            guard let self, let revision = self.hostRevision else {
                return BroadcastLiveState(candidates: [], revision: nil)
            }
            return BroadcastLiveState(candidates: self.broadcastCandidates(),
                                      revision: revision)
        }
        broadcast.bind(daemon, revision: revision)
        let live = broadcastCandidates()
        // Re-opening while a run is in flight (or its result awaits review)
        // must not discard the background task or its result; only refresh
        // the candidate list. A fresh open seeds a new selection.
        if broadcast.hasRunState {
            broadcast.syncLive(candidates: live, revision: revision)
        } else {
            broadcast.present(candidates: live, revision: revision)
        }
        broadcastPresented = true
    }

    /// Confirm the frozen preview and hide the sheet while the run continues.
    ///
    /// Dismissing the confirmation layer is what keeps the main window and its
    /// approval sidebar reachable during an approval wait. The submitted body
    /// was frozen by the model before this call; failure leaves the sheet up
    /// with the stale-preview message and sends nothing.
    @discardableResult
    func confirmBroadcast(expectedGeneration: UInt64? = nil) -> Bool {
        guard broadcast.startSubmit(expectedGeneration: expectedGeneration) else { return false }
        broadcastPresented = false
        return true
    }

    func closeBroadcast() {
        // The sheet binding also reports false when `confirmBroadcast` hides
        // the sheet programmatically; only an actually presented sheet may
        // reset state. Otherwise a fast background result would be cleared by
        // that late binding callback before the banner could show it.
        guard broadcastPresented else { return }
        broadcastPresented = false
        // A run in flight survives closing the UI: the approval sidebar must
        // stay usable and the eventual result must still be visible. Any other
        // state is dismissed normally.
        if broadcast.phase == .submitting { return }
        broadcast.reset()
    }

    /// Keep the sheet's candidate list and frozen-preview validity in step with
    /// terminal lifecycle changes made through the workspace.
    private func broadcastLiveDidChange() {
        guard broadcastPresented || broadcast.hasRunState else { return }
        broadcast.syncLive(candidates: broadcastCandidates(), revision: hostRevision)
    }

    func selectTerminal(_ session: TerminalSession) {
        guard tabs.containing(session) != nil else { return }
        tabs.activate(session)
        selectResource(for: session)
    }

    func selectTab(_ tab: TerminalTab) {
        selectTerminal(tab.active)
    }

    func selectPane(_ offset: Int) {
        guard tabs.displayed, let session = tabs.paneNeighbor(offset) else { return }
        selectTerminal(session)
    }

    func removeTerminal(_ session: TerminalSession) {
        let active = session === terminal
        tabs.remove(session)
        if active, let terminal { selectResource(for: terminal) }
        broadcastLiveDidChange()
    }

    func removeTab(_ tab: TerminalTab) {
        let active = tab === tabs.currentTab
        tabs.remove(tab)
        if active, let terminal { selectResource(for: terminal) }
        broadcastLiveDidChange()
    }

    private static func acknowledge(_ response: Acknowledgment) throws {
        guard response.ok else { throw DaemonError(message: L("daemon 未确认操作。"), kind: .resultUnknown) }
    }

    func hostReferences(_ alias: String) -> [String] {
        hosts.filter { $0.name != alias && $0.jumpHost == alias }.map(\.name)
    }

    func hostChoices(revision: UUID?) async throws -> ([HostGroup], [HostProxy]) {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        async let groups = daemon.get([HostGroup].self, "/host-groups", revision: revision)
        async let proxies = daemon.get([HostProxy].self, "/proxies", revision: revision)
        let choices = try await (groups, proxies)
        guard !Task.isCancelled, self.revision == revision else { throw CancellationError() }
        // The local route builder uses the same proxy snapshot as the list.
        // A registered service provides its own routes via /access.
        if remoteServiceName == nil {
            self.proxies = choices.1
            proxiesLoaded = true
        }
        return choices
    }

    func managementHosts(revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canWriteGroups || canWriteProxies || canDeleteKeys,
                                                       revision: revision)
        _ = try await readHosts(from: daemon, revision: revision)
    }

    func saveGroup(_ group: HostGroup, revision: UUID?) async throws -> HostGroup {
        let (daemon, revision) = try managementService(canWriteGroups, revision: revision)
        defer { refresh([.hosts, .groups]) }
        return try await daemon.post(HostGroup.self, "/host-groups", body: group, revision: revision)
    }

    private func isCurrentLocalWebDavBinding(revision: UUID) -> Bool {
        remoteServiceName == nil && available && isPresentedService
            && daemon != nil && hostRevision == revision && self.revision == revision
    }

    private func noteLocalWebDavChange(revision: UUID) {
        if isCurrentLocalWebDavBinding(revision: revision) { webdav.noteAutoBackupChange() }
    }

    func saveProxy(_ proxy: ProxyWrite, revision: UUID?) async throws -> HostProxy {
        let (daemon, revision) = try managementService(canWriteProxies, revision: revision)
        defer { refresh([.hosts, .connections]) }
        let sensitive = remoteServiceName != nil && proxy.password != nil
        guard !sensitive || canEditCredentials else { throw Self.bindingChangedForDeletion }
        let saved = try await daemon.post(HostProxy.self, sensitive ? "/protected/proxies" : "/proxies",
                                          body: proxy, revision: revision)
        noteLocalWebDavChange(revision: revision)
        return saved
    }

    func removeChoice(_ id: String, proxy: Bool, revision: UUID?) async throws -> Bool {
        let (daemon, revision) = try managementService(proxy ? canWriteProxies : canWriteGroups, revision: revision)
        defer { refresh([.hosts, .connections, .groups]) }
        let resource = proxy ? "proxies" : "host-groups"
        let removed = try await daemon.mutate(RemovedResponse.self, "/\(resource)/\(DaemonSettings.pathSegment(id))",
                                              method: "DELETE", revision: revision).removed
        if removed && proxy { noteLocalWebDavChange(revision: revision) }
        return removed
    }

    func removeKey(_ name: String, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canDeleteKeys, revision: revision)
        do {
            let result = try await daemon.mutate(RemovedResponse.self, "/keys/by-name/\(DaemonSettings.pathSegment(name))",
                                                 method: "DELETE", revision: revision)
            guard result.removed else { throw DaemonError(message: L("密钥未删除。")) }
            noteLocalWebDavChange(revision: revision)
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let keys = try? await managedKeys(revision: revision)
            let status = keys.map {
                $0.contains { $0.name == name }
                    ? L("列表中仍有「\(name)」，请核对公钥。")
                    : L("已重查，列表中没有「\(name)」。")
            }
            throw DaemonError(message: status ?? L("暂时无法重查密钥列表。"),
                              status: error.status, traceId: error.traceId, kind: .resultUnknown)
        }
    }

    func importTrust(_ file: URL?, preview: Bool, revision: UUID?) async throws -> TrustImportSummary {
        guard remoteServiceName == nil else { throw DaemonError(message: L("请选择远程服务上的导入路径。")) }
        let (daemon, revision) = try managementService(canImportTrust, revision: revision)
        let scoped = file?.startAccessingSecurityScopedResource() == true
        defer { if scoped { file?.stopAccessingSecurityScopedResource() } }
        let path = file?.path ?? DaemonSettings.sshDirectory.appending(path: "known_hosts").path
        return try await daemon.post(TrustImportSummary.self, "/known-hosts/import",
                                     body: TrustImport(path: path, preview: preview), revision: revision)
    }

    func systemTrust(_ request: SystemTrustRequest, revision: UUID?,
                     target: LocalSystemTrustTarget? = nil) async throws -> SystemTrustResult {
        let (daemon, revision) = try managementService(canForgetSystemTrust, revision: revision)
        if let target {
            guard target.matches(self), request.hostName == target.hostName, request.port == target.port else {
                throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
            }
            _ = try await daemon.verifyReviewBinding(revision: revision)
            let current = try await daemon.get([Host].self, "/hosts", revision: revision)
            guard target.matches(hosts: current), target.matches(self) else {
                throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
            }
        }
        return try await daemon.post(SystemTrustResult.self, "/known-hosts/system/forget",
                                     body: request, revision: revision, bindLocalInstance: target != nil)
    }

    private func readHosts(from daemon: Daemon, revision: UUID) async throws -> [Host] {
        if remoteServiceName != nil {
            let inventory = try await daemon.get(RemoteWorkflowInventory.self, "/access", revision: revision)
            guard revision == self.revision else { throw DaemonError(message: L("服务已变化，请刷新。")) }
            try adoptRemoteInventory(inventory)
            refreshRemoteConnections()
            return hosts
        }
        let result = try await daemon.get([Host].self, "/hosts", revision: revision)
        guard revision == self.revision else { throw DaemonError(message: L("服务已变化，请刷新。")) }
        hosts = result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let selected, !hosts.contains(where: { $0.name == selected }) { self.selected = nil }
        return hosts
    }

    func reloadEditedHost(_ name: String, revision: UUID?) async throws -> Host? {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        return try await readHosts(from: daemon, revision: revision).first { $0.name == name }
    }

    func saveHostPrivilege(_ write: HostWrite, plan: HostPrivilegeWritePlan, replacement: HostPrivilegeReplacement?,
                           in scope: PrivilegeDesktopScope) async -> HostPrivilegeSaveResult {
        guard privilegeHostScope == scope, let adapter = privilegeHostAdapter else { return .refused(.bindingChanged) }
        do {
            try await adapter.write(write, plan: plan, replacement: replacement, in: scope)
        } catch HostPrivilegeWriteIssue.outcomeUnknown {
            guard privilegeHostScope == scope, privilegeHostAdapter === adapter,
                  let (daemon, _) = try? managementService(true, revision: scope.revision) else {
                return .unconfirmed(nil)
            }
            let target = write.host.profile.name
            let names = write.originalName.flatMap { $0 == target ? nil : [$0, target] } ?? [target]
            let observations = try? await daemon.observeHostPrivilegeWrite(names, in: scope)
            guard privilegeHostScope == scope, privilegeHostAdapter === adapter else { return .unconfirmed(nil) }
            return .unconfirmed(observations)
        } catch {
            return .refused(error)
        }
        guard privilegeHostScope == scope, privilegeHostAdapter === adapter else { return .unconfirmed(nil) }
        await refreshHostAfterPrivilegeWrite(named: write.host.profile.name, in: scope)
        guard privilegeHostScope == scope, privilegeHostAdapter === adapter else { return .unconfirmed(nil) }
        return .saved
    }

    func refreshHostAfterPrivilegeWrite(named name: String, in scope: PrivilegeDesktopScope) async {
        guard privilegeHostScope == scope else { return }
        let saved = try? await reloadEditedHost(name, revision: scope.revision)
        guard privilegeHostScope == scope else { return }
        if saved != nil { selected = name }
        refresh([.hosts, .connections])
        actionNotice = L("已保存主机 \(name)。")
        noteLocalWebDavChange(revision: scope.revision)
    }

    func writeHost(_ write: HostWrite, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        defer { refresh([.hosts, .connections]) }
        do {
            let sensitive = remoteServiceName != nil && (write.host.password != nil || write.host.passphrase != nil)
            guard !sensitive || canEditCredentials else { throw Self.bindingChangedForDeletion }
            let saved = try await daemon.mutate(Host.self, sensitive ? "/protected/hosts" : "/hosts",
                                                method: "PUT", body: write, revision: revision)
            if self.revision == revision {
                hosts.removeAll { $0.name == saved.name || $0.name == write.originalName }
                hosts.append(saved)
                hosts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                selected = saved.name
                actionNotice = L("已保存主机 \(saved.name)。")
                noteLocalWebDavChange(revision: revision)
            }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let refreshed = try? await readHosts(from: daemon, revision: revision)
            let names = Set([write.originalName, write.host.profile.name].compactMap { $0 })
            let found = refreshed?.filter { names.contains($0.name) }.map(\.name)
            let summary = found.map { $0.isEmpty ? L("未找到相关别名。") : L("已查到 \($0.joined(separator: L("、")))。") }
            throw DaemonError(message: (summary ?? L("暂时无法重查主机列表。")) + " " + error.message,
                              status: error.status, traceId: error.traceId, kind: .resultUnknown)
        }
    }

    /// Hosts with a retained connection that is connected or reconnecting.
    /// A batch delete refuses these: the daemon may answer 200 anyway, which
    /// would leave a live connection attached to a host that no longer exists.
    var retainedHosts: Set<String> {
        Set(connections.filter { $0.connected || $0.reconnecting }.map(\.host))
    }

    /// Plans a batch delete from the **complete** host list.
    ///
    /// `visible` only decides how many selected hosts the current filter hides;
    /// every protection rule reads `hosts`, so a jump reference held by a host
    /// the filter is hiding still blocks the deletion.
    func planBatchDelete(selected: Set<String>, visible: Set<String>,
                         changed: Set<String> = []) -> HostBatchPlan {
        HostBatchPlanner.plan(selected: selected, hosts: hosts, visible: visible,
                              retained: retainedHosts, connecting: connectionRequests,
                              canWrite: canWriteHosts, changed: changed, canRemoveByName: canRemoveByName)
    }

    /// The facts a deletion decision depends on, read fresh from the daemon.
    ///
    /// Deliberately does **not** write through to `hosts` / `connections`: this
    /// is a check, not a refresh, and a background refresh racing it must not
    /// be able to feed the check stale or half-updated state.
    private func snapshotForDeletion(from daemon: Daemon, revision: UUID) async throws
        -> HostBatchSnapshot {
        async let hostList = daemon.get([Host].self, "/hosts", revision: revision)
        async let connectionList = daemon.get([Connection].self, "/connections", revision: revision)
        let (readHosts, readConnections) = try await (hostList, connectionList)
        guard revision == self.revision else { throw Self.bindingChangedForDeletion }
        return HostBatchSnapshot(
            revision: revision,
            hosts: readHosts.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            retained: Set(readConnections.filter { $0.connected || $0.reconnecting }.map(\.host)),
            connecting: connectionRequests,
            canWrite: canWriteHosts, canRemoveByName: canRemoveByName)
    }

    private static var bindingChangedForDeletion: DaemonError {
        DaemonError(message: L("本地服务实例已变化，已停止删除。"))
    }

    /// Deletes the planned hosts one at a time.
    ///
    /// The plan is a *confirmation*, not a permission slip: before the first
    /// write — and again before each subsequent one — the host list, the
    /// connections and the jump references are re-read and compared with the
    /// snapshot the user confirmed. A host that gained a retained connection, a
    /// jump reference, an external edit or a changed name is not deleted, and
    /// the report says which rule stopped it.
    ///
    /// No atomic conditional delete exists, so the gap between the last
    /// re-check and the DELETE itself is still a race; it is narrowed, not
    /// closed, and the receipt records that.
    ///
    /// No atomic batch route exists either, so this never claims the run is a
    /// transaction. Each host gets its own verdict:
    ///
    /// - a 404 is **not** success: it may mean the host was never there, that
    ///   the config write failed, or that the config was removed but the
    ///   credentials could not be cleared. The outcome is decided by re-reading
    ///   the configuration, never by the status code alone;
    /// - a 409 carries the daemon's own reason (jump reference or locked store);
    /// - a lost reply is `unknown` and is **not** retried — the host may or may
    ///   not still exist, so the only honest answer is "re-read and check";
    /// - a changed daemon instance stops the rest rather than deleting into a
    ///   configuration this plan never saw.
    ///
    /// `progress` fires with `(completed, total)` so the sheet can show
    /// "正在删除 3 / 8".
    func deleteHosts(_ plan: HostBatchPlan, revision: UUID?,
                     progress: (@MainActor (Int, Int) -> Void)? = nil) async -> HostBatchReport {
        var outcomes: [HostBatchOutcome] = []
        // Skips are part of the report: the user asked for these hosts and needs
        // to see why they were not attempted.
        for skip in plan.skips {
            outcomes.append(HostBatchOutcome(host: skip.host, result: .skipped(skip.reason)))
        }
        let total = plan.targets.count
        var stoppedEarly = false

        guard canWriteHosts, let daemon, let revision, revision == self.revision else {
            // Nothing was sent. Say so per host rather than returning silently.
            for target in plan.targets {
                outcomes.append(HostBatchOutcome(
                    host: target.host,
                    result: .notAttempted(L("本地服务不可用或未提供主机写入能力"))))
            }
            return HostBatchReport(outcomes: sorted(outcomes), stoppedEarly: false)
        }

        // The confirmation's own snapshot. Everything below is compared to it.
        let confirmed = HostBatchSnapshot(
            revision: revision, hosts: hosts, retained: retainedHosts,
            connecting: connectionRequests, canWrite: canWriteHosts, canRemoveByName: canRemoveByName)

        for (index, target) in plan.targets.enumerated() {
            // A daemon restart or re-bind mid-run invalidates the plan: the
            // remaining names may now mean different hosts.
            guard self.revision == revision else {
                stoppedEarly = true
                for rest in plan.targets[index...] {
                    outcomes.append(HostBatchOutcome(
                        host: rest.host, result: .notAttempted(L("本地服务实例已变化"))))
                }
                break
            }

            // Re-read before every write. A read failure is not "probably
            // fine": without the current facts the deletion cannot be justified.
            let current: HostBatchSnapshot
            do {
                current = try await snapshotForDeletion(from: daemon, revision: revision)
            } catch let error as DaemonError {
                for rest in plan.targets[index...] {
                    outcomes.append(HostBatchOutcome(
                        host: rest.host,
                        result: .notAttempted(L("无法读取当前主机与连接状态，已停止删除：\(error.message)"))))
                }
                stoppedEarly = true
                break
            } catch {
                for rest in plan.targets[index...] {
                    outcomes.append(HostBatchOutcome(
                        host: rest.host,
                        result: .notAttempted(L("无法读取当前主机与连接状态，已停止删除。"))))
                }
                stoppedEarly = true
                break
            }

            // The confirmed host definition is the thing the user saw.
            let expected = remoteServiceName == nil ? confirmed.host(target.host.name) ?? target.host : target.host
            if let reason = current.revalidation(for: expected) {
                outcomes.append(HostBatchOutcome(host: target.host, result: .skipped(reason)))
                progress?(index + 1, total)
                continue
            }

            let result = await deleteOne(target.host, daemon: daemon, revision: revision)
            outcomes.append(HostBatchOutcome(host: target.host, result: result))
            progress?(index + 1, total)
            if case .unknown = result {
                // The rest are not attempted: a lost reply means the daemon's
                // state is not what this plan assumed, and continuing would
                // delete into an unknown configuration.
                for rest in plan.targets[(index + 1)...] {
                    outcomes.append(HostBatchOutcome(
                        host: rest.host,
                        result: .notAttempted(L("上一台的结果待确认，已停止后续删除"))))
                }
                break
            }
        }
        return HostBatchReport(outcomes: sorted(outcomes), stoppedEarly: stoppedEarly)
    }

    /// What a deletion really did, decided by re-reading the configuration.
    ///
    /// The status code alone cannot answer this. A 404 is produced by at least
    /// three different situations on the daemon side: the host was never there,
    /// the config write failed, or the config was removed and the credential
    /// cleanup failed afterwards. The first is "nothing to do", the third is a
    /// partial success that still leaves a credential on disk. Only a re-read
    /// separates them, and even then the credential side cannot be verified
    /// from the client — so that case is reported as partial, not as success.
    private enum DeletionState: Equatable {
        /// The host is gone from the configuration.
        case removed
        /// The host is still in the configuration.
        case present
        /// The configuration could not be read, so nothing can be concluded.
        case unreadable(String)
    }

    private func deletionState(of name: String, daemon: Daemon, revision: UUID) async
        -> DeletionState {
        do {
            let current = try await daemon.get([Host].self, "/hosts", revision: revision)
            guard revision == self.revision else {
                return .unreadable(L("本地服务实例已变化"))
            }
            return current.contains { $0.name == name } ? .present : .removed
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    /// Keep legacy DELETE for ordinary aliases. A path-normalized or reserved
    /// name must travel in the body, bound to the reviewed service and profile.
    private func submitHostRemoval(_ host: Host, daemon: Daemon, revision: UUID) async throws {
        if remoteServiceName != nil || !host.canDeleteOverHTTP {
            guard canRemoveByName, let instance = daemonHealth?.instanceId else {
                throw DaemonError(message: L("远程服务不支持确认后删除主机。"))
            }
            let reply = try await daemon.post(Acknowledgment.self, "/host-removals",
                                              body: ConfirmedHostRemoval(expected: host, expectedInstance: instance),
                                              revision: revision)
            try Self.acknowledge(reply)
        } else {
            _ = try await daemon.mutate(EmptyResponse.self, "/hosts/\(DaemonSettings.pathSegment(host.name))",
                                        method: "DELETE", revision: revision)
        }
    }

    /// One host, one mutation. Never retried.
    private func deleteOne(_ host: Host, daemon: Daemon, revision: UUID) async
        -> HostBatchOutcome.Result {
        do {
            try await submitHostRemoval(host, daemon: daemon, revision: revision)
            // A 2xx is a success, but the sheet's own list is only corrected
            // once the configuration agrees — a 200 with the host still listed
            // would otherwise be reported as deleted.
            let state = await deletionState(of: host.name, daemon: daemon, revision: revision)
            if case .present = state {
                return .failed(L("服务返回成功，但主机仍在配置中。请刷新核对。"), status: nil)
            }
            forget(host.name, revision: revision)
            return .deleted
        } catch let error as DaemonError {
            switch error.kind {
            case .resultUnknown:
                // The write may have landed. Re-read and let the configuration
                // decide, rather than guessing from the lost reply.
                let state = await deletionState(of: host.name, daemon: daemon, revision: revision)
                switch state {
                case .removed:
                    forget(host.name, revision: revision)
                    return .deleted
                case .present:
                    return .unknown(error.message)
                case .unreadable(let reason):
                    return .unknown(L("\(error.message)（回查失败：\(reason)）"))
                }
            case .response:
                // A 404 is ambiguous: never there, config write failed, or the
                // config was removed and the credentials could not be cleared.
                // Only the configuration can tell which.
                if error.status == 404 {
                    return await classifyNotFound(host, error: error, daemon: daemon, revision: revision)
                }
                return .failed(error.message, status: error.status)
            case .diagnostic:
                return .failed(error.message, status: error.status)
            }
        } catch {
            return .failed(error.localizedDescription, status: nil)
        }
    }

    /// Decide what a 404 from `DELETE /hosts/{name}` actually means.
    private func classifyNotFound(_ host: Host, error: DaemonError, daemon: Daemon,
                                  revision: UUID) async -> HostBatchOutcome.Result {
        switch await deletionState(of: host.name, daemon: daemon, revision: revision) {
        case .present:
            // Still configured: the delete did not take effect.
            return .failed(error.message, status: 404)
        case .unreadable(let reason):
            return .unknown(L("\(error.message)（回查失败：\(reason)）"))
        case .removed:
            // Gone from the configuration. The daemon's own wording tells us
            // whether that is all that happened; it says so explicitly when the
            // credential cleanup failed, and matching that would be guessing.
            // Treat every 404-that-removed-the-host as partial unless the daemon
            // confirms a clean removal, because the client cannot see whether a
            // credential was left behind.
            forget(host.name, revision: revision)
            let text = error.message.lowercased()
            let cleanRemoval = !text.contains("could not be deleted")
                && !text.contains("credential")
                && !text.contains("password")
                && !text.contains("passphrase")
            if cleanRemoval {
                // The host is gone and the daemon reported nothing about
                // credentials. Report it as removed; the daemon's contract for
                // a clean removal is a 200, so reaching here means the reply
                // was still a 404 — which is itself worth surfacing.
                return .failed(L("\(error.message)（主机已从配置移除，但服务返回 404；请刷新核对凭据是否残留）"),
                               status: 404)
            }
            return .partial(L("主机已从配置移除，但凭据可能仍保留在凭据库中：\(error.message)"))
        }
    }

    /// Drops a host from the local view once the configuration agrees it is gone.
    private func forget(_ name: String, revision: UUID) {
        guard self.revision == revision else { return }
        hosts.removeAll { $0.name == name }
        if selected == name { selected = nil }
    }

    /// Execution order for the report: attempted hosts in plan order, then the
    /// skipped ones, so the summary reads as "what happened" before "what did not".
    private func sorted(_ outcomes: [HostBatchOutcome]) -> [HostBatchOutcome] {
        let attempted = outcomes.filter { if case .skipped = $0.result { false } else { true } }
        let skipped = outcomes.filter { if case .skipped = $0.result { true } else { false } }
        return attempted + skipped
    }

    /// Re-reads what a batch deletion can have changed. Called once when the
    /// sheet closes, rather than per host, so a long batch is one refresh.
    ///
    /// It reads hosts, groups and connections: a deleted host may have been the
    /// last member of a group, and its retained connection (if any) is no longer
    /// attributable to a profile.
    func refreshHostsAfterBatch() {
        if let host = selected, !hosts.contains(where: { $0.name == host }) { selected = nil }
        refresh([.hosts, .connections, .groups])
    }

    func deleteHost(_ host: Host, revision: UUID?) async throws {
        guard canAddressForRemoval(host) else { throw DaemonError(message: L("该别名不能通过此窗口删除，请使用 CLI 或现有桌面版。")) }
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        defer { refresh([.hosts, .connections]) }
        do {
            try await submitHostRemoval(host, daemon: daemon, revision: revision)
            if self.revision == revision {
                hosts.removeAll { $0.name == host.name }
                if selected == host.name { selected = nil }
                actionNotice = L("已删除主机 \(host.name)。")
                noteLocalWebDavChange(revision: revision)
            }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            _ = try? await readHosts(from: daemon, revision: revision)
            throw error
        }
    }

    func importHosts(_ url: URL?, revision: UUID?) async throws -> [Host] {
        guard remoteServiceName == nil else { throw DaemonError(message: L("请选择远程服务上的导入路径。")) }
        let (daemon, revision) = try managementService(canImportHosts, revision: revision)
        defer { refresh([.hosts]) }
        let scoped = url?.startAccessingSecurityScopedResource() == true
        defer { if scoped { url?.stopAccessingSecurityScopedResource() } }
        do {
            let added = try await daemon.post([Host].self, "/hosts/import",
                                              body: url.map { HostImport(path: $0.path) }, revision: revision)
            if !added.isEmpty { noteLocalWebDavChange(revision: revision) }
            _ = try? await readHosts(from: daemon, revision: revision)
            return added
        } catch let error as DaemonError where error.kind == .resultUnknown {
            _ = try? await readHosts(from: daemon, revision: revision)
            throw error
        }
    }

    func importPeerHosts(path: String?, revision: UUID?) async throws -> [Host] {
        let (daemon, revision) = try managementService(
            remoteManagementSupported && canImportHosts, revision: revision)
        defer { refresh([.hosts, .groups]) }
        return try await daemon.post([Host].self, "/hosts/import",
                                     body: path.map { HostImport(path: $0) }, revision: revision, timeout: 45)
    }

    func importPeerTrust(path: String?, preview: Bool, revision: UUID?) async throws -> TrustImportSummary {
        let (daemon, revision) = try managementService(
            remoteManagementSupported && canImportTrust, revision: revision)
        return try await daemon.post(TrustImportSummary.self, "/known-hosts/import",
                                     body: TrustImport(path: path, preview: preview),
                                     revision: revision, timeout: 45)
    }

    /// Whether this daemon can import a Netcatty backup.
    ///
    /// Deliberately its own capability check: `netcatty.import` and
    /// `hosts.import_path` are independent, so an old daemon that still imports
    /// `~/.ssh/config` must not gain or lose that entry because of this one.
    func refreshBatchDestination(_ plan: ManagedFileBatchPlan) {
        guard hostRevision == plan.revision else { return }
        fileBrowser.completed(plan)
        for session in tabs.sessions {
            switch plan.destination {
            case .local:
                if session.files.local.isSettled(at: plan.destinationDirectory) {
                    session.files.navigate(.local, session.files.local.path)
                }
            case let .remote(route):
                if session.matches(route.host), session.files.remote.isSettled(at: plan.destinationDirectory) {
                    session.files.navigate(.remote, session.files.remote.path)
                }
            }
        }
    }

    func sharedHostRoute(_ alias: String) -> SharedHostRoute? {
        if remoteServiceName != nil { return remoteRoutes[alias] }
        return SharedHostRoute(alias: alias, hosts: hosts, proxies: proxies)
    }

    /// Recheck the actual configuration before using a host chosen in a
    /// confirmation window. A changed jump or proxy also invalidates it.
    func verifySharedHostRoutes(_ routes: [SharedHostRoute], revision: UUID?,
                                strict: Bool = false) async throws {
        let (daemon, revision) = try managementService(available, revision: revision)
        if strict { _ = try await daemon.verifyReviewBinding(revision: revision) }
        if remoteServiceName != nil {
            let inventory = try await daemon.get(RemoteWorkflowInventory.self, "/access", revision: revision)
            let latest = try inventory.hostRoutes()
            guard revision == self.revision, available,
                  routes.allSatisfy({ route in
                      guard let actual = latest[route.host.name] else { return false }
                      return strict ? actual.profiles == route.profiles && actual.proxies == route.proxies
                          : RemoteEditorRoutePayload(route: actual) == RemoteEditorRoutePayload(route: route)
                  }) else {
                throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
            }
            return
        }
        let currentHosts = try await daemon.get([Host].self, "/hosts", revision: revision)
        let currentProxies = routes.contains { !$0.proxies.isEmpty }
            ? try await daemon.get([HostProxy].self, "/proxies", revision: revision) : []
        guard revision == self.revision,
              routes.allSatisfy({ route in
                  if strict {
                      guard let current = SharedHostRoute(alias: route.host.name, hosts: currentHosts, proxies: currentProxies)
                      else { return false }
                      return current.profiles == route.profiles && current.proxies == route.proxies
                  }
                  return route.matches(hosts: currentHosts, proxies: currentProxies)
              }) else {
            throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
        }
    }

    func hasSharedCapability(_ capability: String) -> Bool { hostCapabilities.contains(capability) }

    func supportsShared(_ capability: String) -> Bool { available && hasSharedCapability(capability) }

    func sharedGet<T: Decodable & Sendable>(_ type: T.Type, _ path: String,
                                             capability: String, revision: UUID?, query: [URLQueryItem] = []) async throws -> T {
        let (daemon, revision) = try managementService(supportsShared(capability), revision: revision)
        return try await daemon.get(type, path, query: query, revision: revision)
    }

    func sharedPost<T: Decodable & Sendable>(_ type: T.Type, _ path: String,
                                              capability: String, revision: UUID?,
                                              body: (any Encodable & Sendable)? = nil,
                                              timeout: TimeInterval = 60,
                                              bindLocalInstance: Bool = false) async throws -> T {
        let (daemon, revision) = try managementService(supportsShared(capability), revision: revision)
        let remoteSubmission = remoteServiceName != nil && path.hasPrefix("/tasks") && !path.hasSuffix("/output")
        if remoteSubmission { remoteTaskRequests += 1 }
        defer { if remoteSubmission { remoteTaskRequests -= 1 } }
        return try await daemon.post(type, path, body: body, revision: revision, timeout: timeout,
                                     bindLocalInstance: bindLocalInstance)
    }

    var canImportNetcatty: Bool { available && hostCapabilities.contains("netcatty.import") }

    /// Runs the daemon's Netcatty importer.
    ///
    /// `dryRun` is always sent explicitly — omitting it lets the daemon default
    /// to a real write — and the request is never retried: a lost reply on a
    /// write means the import may have landed, so the caller re-reads and says so
    /// rather than sending it again.
    func importNetcatty(_ request: NetcattyImportRequest,
                        revision: UUID?) async throws -> NetcattyImportReport {
        guard canImportNetcatty else {
            throw DaemonError(message: L("此 daemon 不提供 Netcatty 导入。"))
        }
        if request.incremental != nil || request.expectedPlan != nil || request.selectedIndices != nil
            || request.overwriteConflicts != nil || request.copyConflicts != nil {
            guard supportsShared("netcatty.incremental") else {
                throw DaemonError(message: L("此操作暂不可用。请刷新本地服务。"))
            }
        }
        let (daemon, revision) = try managementService(true, revision: revision)
        defer { refresh([.hosts, .groups]) }
        do {
            let report = try await daemon.post(NetcattyImportReport.self, "/hosts/import-netcatty",
                                               body: request, revision: revision, timeout: 60)
            if !request.dryRun {
                // A real import can add hosts, groups, keys and snippets; the
                // management views read all four, so they are re-read together.
                _ = try? await readHosts(from: daemon, revision: revision)
                snippets.reload()
                refresh([.hosts, .groups])
            }
            return report
        } catch let error as DaemonError where error.kind == .resultUnknown {
            // The write may have reached the daemon. Re-read and report unknown.
            _ = try? await readHosts(from: daemon, revision: revision)
            throw error
        }
    }

    func probeFingerprint(_ host: Host, revision: UUID?) async throws -> HostFingerprint {
        guard host.canUsePath else { throw DaemonError(message: L("此别名无法通过主机路径访问，请使用现有桌面版。")) }
        let (daemon, revision) = try managementService(canCheckFingerprint, revision: revision)
        return try await daemon.post(HostFingerprint.self, fingerprintPath(host, "fingerprint"),
                                     revision: revision, timeout: 22)
    }

    func trustFingerprint(_ host: Host, _ fingerprint: HostFingerprint, revision: UUID?) async throws -> HostFingerprint {
        let (daemon, revision) = try managementService(canCheckFingerprint, revision: revision)
        do {
            return try await daemon.post(HostFingerprint.self, fingerprintPath(host, "trust"),
                                         body: HostTrust(fingerprint: fingerprint), revision: revision, timeout: 22)
        } catch let error as DaemonError where error.kind == .resultUnknown {
            _ = try? await probeFingerprint(host, revision: revision)
            throw error
        }
    }

    func managedKeys(revision: UUID?) async throws -> [ManagedKey] {
        let (daemon, revision) = try managementService(canManageKeys, revision: revision)
        return try await daemon.get([ManagedKey].self, "/keys", revision: revision)
    }

    func defaultKeyAlgorithm(revision: UUID?) async throws -> KeyAlgorithm {
        let (daemon, revision) = try managementService(canManageKeys, revision: revision)
        return try await daemon.get(KeyAlgorithm.Default.self, "/keys/default-algorithm", revision: revision).algorithm
    }

    func writeKey(_ write: ManagedKey.Write, revision: UUID?) async throws -> ManagedKey {
        let (daemon, revision) = try managementService(canManageKeys, revision: revision)
        do {
            let saved: ManagedKey
            switch write {
            case let .generate(body):
                saved = try await daemon.post(ManagedKey.self, "/keys/generate", body: body, revision: revision, timeout: 45)
            case let .copy(body):
                saved = try await daemon.post(ManagedKey.self, "/keys/import", body: body, revision: revision)
            }
            noteLocalWebDavChange(revision: revision)
            return saved
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let keys = try? await managedKeys(revision: revision)
            let status = keys.map {
                $0.contains { $0.name == write.name }
                    ? L("列表中已有「\(write.name)」。请核对其公钥。")
                    : L("当前列表未找到「\(write.name)」。")
            }
            throw DaemonError(message: status ?? L("暂时无法查询密钥列表。"),
                              status: error.status, traceId: error.traceId, kind: .resultUnknown)
        }
    }

    func configureRemoteCredentials(health: Health) {
        guard let service = remoteServiceName else { return }
        guard supportsExtendedSettings, health.supports("remote.workflow.extended_settings"),
              let daemon, daemon.remoteWorkflow?.alias == service, let revision else {
            if credentials.revision != nil { credentials.reset() }
            return
        }
        let instance = instanceToken
        credentials.bindRegistered(daemon, revision: revision) { [weak self] in
            guard let self else { return false }
            return self.supportsExtendedSettings && self.instanceToken == instance
                && self.hostRevision == revision
        }
    }

    var remoteCredentialContext: RemoteCredentialContext? {
        guard supportsExtendedSettings, credentials.canRead, let service = remoteServiceName,
              let hostRevision, credentials.revision == hostRevision else { return nil }
        return .init(service: service, instance: instanceToken, revision: hostRevision, binding: credentials.bindingID)
    }

    var canCacheRegisteredPassphrase: Bool {
        remoteCredentialContext != nil && daemonHealth?.supports("passphrase-cache.write") == true
    }

    func passphraseCacheHost(_ alias: String) -> PassphraseCacheHost? {
        guard hosts.contains(where: { $0.canUsePath && $0.name.utf8.elementsEqual(alias.utf8) }) else { return nil }
        if remoteServiceName == nil { return .init(id: alias, route: nil) }
        guard canCacheRegisteredPassphrase, let route = sharedHostRoute(alias),
              route.host.name.utf8.elementsEqual(alias.utf8) else { return nil }
        return .init(id: alias, route: RemoteEditorRoutePayload(route: route))
    }

    enum PassphraseChange {
        case remember(host: String, value: String)
        case forget(host: String)
        case clear

        var host: String? {
            switch self {
            case let .remember(host, _), let .forget(host): host
            case .clear: nil
            }
        }
    }

    func changePassphrase(_ change: PassphraseChange, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(remoteServiceName == nil && canCachePassphrase,
                                                       revision: revision)
        try await sendPassphraseChange(change, to: daemon, revision: revision)
    }

    func changeRegisteredPassphrase(_ change: PassphraseChange, target: PassphraseCacheHost?,
                                    context: RemoteCredentialContext) async throws {
        let changed = DaemonError(message: L("服务或主机访问已变化，请重新选择目标。"))
        guard remoteCredentialContext == context, canCacheRegisteredPassphrase,
              let daemon, daemon.remoteWorkflow?.alias == context.service,
              target?.id == change.host else { throw changed }
        do {
            let inventory = try await daemon.get(RemoteWorkflowInventory.self, "/access", revision: context.revision)
            guard remoteCredentialContext == context, canCacheRegisteredPassphrase else { throw changed }
            guard inventory.serviceSettings == true, inventory.trustedServiceManagement == true else {
                credentials.reset()
                throw changed
            }
            if let alias = change.host {
                guard let target, passphraseCacheHost(alias) == target,
                      let route = try inventory.hostRoutes()[alias],
                      target.matches(alias, route: route) else { throw changed }
            }
            try Task.checkCancellation()
            try await sendPassphraseChange(change, to: daemon, revision: context.revision)
        } catch {
            if remoteCredentialContext == context { credentials.invalidateRegisteredAccess(ifDenied: error) }
            throw error
        }
    }

    private func sendPassphraseChange(_ change: PassphraseChange, to daemon: Daemon, revision: UUID) async throws {
        let reply: Acknowledgment
        switch change {
        case let .remember(host, value):
            reply = try await daemon.mutate(Acknowledgment.self, passphrasePath(host), method: "PUT",
                                            body: RememberPassphrase(passphrase: value), revision: revision)
        case let .forget(host):
            reply = try await daemon.mutate(Acknowledgment.self, passphrasePath(host), method: "DELETE", revision: revision)
        case .clear:
            reply = try await daemon.mutate(Acknowledgment.self, "/passphrase-cache", method: "DELETE", revision: revision)
        }
        try Self.acknowledge(reply)
    }

    private func passphrasePath(_ host: String) -> String {
        "/passphrase-cache/\(DaemonSettings.pathSegment(host))"
    }

    func managementService(_ supported: Bool, revision: UUID?) throws -> (Daemon, UUID) {
        guard supported, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("此操作暂不可用。请刷新本地服务。"))
        }
        return (daemon, revision)
    }

    private func fingerprintPath(_ host: Host, _ operation: String) -> String {
        "/hosts/\(DaemonSettings.pathSegment(host.name))/\(operation)"
    }

    private func perform(
        approval: ApprovalDecisionFeedback.Submission? = nil,
        _ operation: @escaping @MainActor () async throws -> Void,
        finished: @escaping @MainActor ((any Error)?) -> Void
    ) {
        let id = approval?.id ?? UUID()
        if approval == nil {
            actionError = nil
            actionNotice = nil
        }
        tasks[id] = Task { [weak self, generation] in
            let failure: (any Error)?
            do {
                try await operation()
                failure = nil
            } catch {
                failure = error
            }
            guard let self, generation == self.generation, !Task.isCancelled else { return }
            self.tasks.removeValue(forKey: id)
            if let failure {
                if approval == nil { self.actionError = failure.localizedDescription }
                if let error = failure as? DaemonError, error.kind == .resultUnknown {
                    self.recovery.capture(.writeOutcomeUnknown, status: error.status)
                }
            }
            finished(failure)
        }
    }

}

// MARK: - Shared execution service

extension Workspace: ExecutionService {
    private func executionService() throws -> (Daemon, UUID) {
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
        let (daemon, revision) = try executionService()
        let local = request.host == "local" || request.host.hasPrefix("local:")
        if remoteServiceName != nil, local ? !supportsShared("remote.workflow.advanced") : request.expectedRoute == nil {
            throw DaemonError(message: L("远程主机路由不可用。请刷新服务并重新选择主机。"))
        }
        if request.containerTarget != nil && !containers.supportsCapture {
            throw DaemonError(message: L("当前 daemon 不支持核对容器身份后执行。"))
        }
        return try await daemon.post(ExecResult.self, local ? "/local-exec" : "/exec",
                                     body: request, revision: revision, timeout: timeout)
    }

    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
        let (daemon, revision) = try executionService()
        var request = request
        if remoteServiceName != nil, request.expectedRoutes?.count != request.hosts.count {
            throw DaemonError(message: L("远程主机路由不可用。请刷新服务并重新选择主机。"))
        }
        if supportsShared("exec.multi_grouped") {
            request.strictPreflight = true
            request.grouped = true
        }
        return try await daemon.post(ExecMultiBatchResult.self, "/exec-multi",
                                     body: request, revision: revision, timeout: timeout)
    }

    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] {
        let (daemon, revision) = try executionService()
        if remoteServiceName != nil {
            guard supportsShared("remote.workflow.advanced") else {
                throw DaemonError(message: L("当前远程服务不支持高级文件与执行操作。"))
            }
            guard let routes = request.expectedRoutes, routes.count == request.hosts.count else {
                throw DaemonError(message: L("远程主机路由不可用。请刷新服务并重新选择主机。"))
            }
        }
        let traceId = UUID()
        var results = try await daemon.post([PingResult].self, "/ping", body: request,
                                            revision: revision, timeout: timeout,
                                            bindLocalInstance: request.expectedRoutes != nil, traceId: traceId)
        for index in results.indices { results[index].traceId = traceId.uuidString }
        return results
    }

    func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview {
        let (daemon, revision) = try executionService()
        return try await daemon.post(ExecPreview.self, "/exec/preview", body: request,
                                     revision: revision, timeout: 15)
    }

    func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult {
        let (daemon, revision) = try executionService()
        return try await daemon.post(RiskCheckResult.self, "/risk/check", body: request,
                                     revision: revision, timeout: 10)
    }

    func hostPolicy(_ host: String) async throws -> HostPolicySummary {
        let (daemon, revision) = try executionService()
        return try await daemon.get(HostPolicySummary.self,
                                    "/hosts/\(DaemonSettings.pathSegment(host))/policy",
                                    revision: revision)
    }

    /// Re-read the environment list. Cheap enough to call on every refresh: the
    /// daemon re-reads `environments.toml` by mtime, so this is also the hot
    /// reload path.
    func refreshLocalEnvironments() async {
        guard available, let daemon, let revision else { return }
        let read = UUID()
        environmentRead = read
        guard hostCapabilities.contains("local-environments.list") else {
            localEnvironments = LocalEnvironmentCatalog(
                rows: [],
                failure: L("当前 daemon 没有 local-environments.list 能力，只能使用默认本机（local）。"))
            localEnvironmentsLoaded = true
            execution.model?.adopt(localEnvironments)
            return
        }
        do {
            let response = try await daemon.get(LocalEnvironmentsResponse.self, "/local-environments",
                                                revision: revision)
            guard available, revision == self.revision, read == environmentRead else { return }
            localEnvironments = LocalEnvironmentCatalog(rows: response.environments, inventory: response)
            localEnvironmentsLoaded = true
        } catch {
            guard available, revision == self.revision, read == environmentRead else { return }
            // Keep the rows already known: a failed read is not a deletion.
            localEnvironmentsLoaded = true
            localEnvironments = LocalEnvironmentCatalog(
                rows: localEnvironments.rows,
                failure: Self.describeEnvironmentReadFailure(error), inventory: localEnvironments.inventory)
        }
        execution.model?.adopt(localEnvironments)
    }

    private static func describeEnvironmentReadFailure(_ error: any Error) -> String {
        guard let daemonError = error as? DaemonError else { return error.localizedDescription }
        if daemonError.status == 403 {
            return L("当前令牌没有管理权限，读不到本机环境列表。默认本机（local）仍可用。")
        }
        return daemonError.localizedDescription
    }

    /// Whether the daemon advertises `local-environments.list` (PA13).
    var canListLocalEnvironments: Bool {
        available && hostCapabilities.contains("local-environments.list")
    }

    func localEnvironments() async throws -> LocalEnvironmentCatalog {
        if remoteServiceName != nil, !supportsShared("remote.workflow.advanced") { return .unavailable }
        let (daemon, revision) = try executionService()
        guard hostCapabilities.contains("local-environments.list") else {
            // An older daemon: the plain `local` target still works, and named
            // environments are reported as unavailable instead of looking empty.
            return LocalEnvironmentCatalog(
                rows: [],
                failure: L("当前 daemon 没有 local-environments.list 能力，只能使用默认本机（local）。更新 daemon 后可用命名环境。"))
        }
        let read = UUID()
        environmentRead = read
        let response = try await daemon.get(LocalEnvironmentsResponse.self, "/local-environments",
                                            revision: revision)
        guard available, self.revision == revision else {
            throw DaemonError(message: L("服务已变化，请刷新。"))
        }
        let catalog = LocalEnvironmentCatalog(rows: response.environments, inventory: response)
        // Keep the workspace copy in step: the audit prefill reads it before the
        // workbench window exists.
        if read == environmentRead {
            localEnvironments = catalog
            localEnvironmentsLoaded = true
        }
        return catalog
    }
}

// MARK: - Playbooks (PM14)

extension Workspace: PlaybookService {
    /// Whether the daemon advertises `playbooks.write`.
    ///
    /// An older daemon without it still lists, previews and runs playbooks; only
    /// editing, saving and deleting are hidden. The capability is the only thing
    /// that decides — a version number is not a contract.
    var canWritePlaybooks: Bool { available && hostCapabilities.contains("playbooks.write") }

    /// Whether the daemon verifies `expected_playbook` on `/playbooks/run`.
    ///
    /// Without this capability the daemon would read the stored definition
    /// again at execution time, so an edit after the preview could turn into
    /// commands nobody previewed. `PlaybookStore` refuses to run in that case
    /// rather than silently weakening the confirmation.
    var supportsPlaybookRuntimeVariables: Bool { supportsShared("playbooks.runtime_variables") }

    var needsBoundPlaybookRoute: Bool { remoteServiceName != nil }

    func playbookRoute(for host: String) -> RemoteEditorRoutePayload? {
        guard needsBoundPlaybookRoute else { return nil }
        return sharedHostRoute(host).map(RemoteEditorRoutePayload.init)
    }

    var supportsPlaybookRunGuard: Bool {
        available && hostCapabilities.contains("playbooks.run_expected")
    }

    /// Whether the daemon verifies `expected_playbook` on
    /// `/playbooks/{name}/dry-run` (`playbooks.dry_run_expected`).
    ///
    /// Deliberately independent from `supportsPlaybookRunGuard`: a middle daemon
    /// that has only the run guard does not verify what the preview displayed,
    /// so it must not be treated as offering complete protection.
    var supportsPlaybookDryRunGuard: Bool {
        available && hostCapabilities.contains("playbooks.dry_run_expected")
    }

    private func playbookService() throws -> (Daemon, UUID) {
        guard available, remoteServiceName == nil || remoteOperationsSupported,
              let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func listPlaybooks() async throws -> [PlaybookDocument] {
        let (daemon, revision) = try playbookService()
        let rows = try await daemon.get([JSONValue].self, "/playbooks", revision: revision)
        return rows.map(PlaybookDocument.init(raw:))
    }

    func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument {
        let (daemon, revision) = try playbookService()
        let saved = try await daemon.postJSON(JSONValue.self, "/playbooks", body: document.raw,
                                              revision: revision,
                                              timeout: PlaybookTimeouts.write)
        return PlaybookDocument(raw: saved)
    }

    func savePlaybook(_ document: PlaybookDocument, expected: PlaybookDocument?) async throws -> PlaybookDocument {
        guard supportsShared("playbooks.documents_checked") else {
            if document.hasExtensionFields || expected?.hasExtensionFields == true {
                throw DaemonError(message: L("当前 daemon 无法完整保存剧本的扩展字段。草稿已保留。"))
            }
            return try await savePlaybook(document)
        }
        let (daemon, revision) = try playbookService()
        let body = JSONValue.object(["document": document.raw, "expected": expected?.raw ?? .null])
        let saved = try await daemon.postJSON(JSONValue.self, "/playbooks/documents", body: body,
                                              revision: revision, timeout: PlaybookTimeouts.write)
        return PlaybookDocument(raw: saved)
    }

    func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult {
        let (daemon, revision) = try playbookService()
        return try await daemon.mutate(PlaybookDeleteResult.self, PlaybookPath.delete(name),
                                       method: "DELETE", revision: revision,
                                       timeout: PlaybookTimeouts.delete)
    }

    func dryRun(playbook name: String, params: [String: String],
                expected: PlaybookDocument?) async throws -> PlaybookDryRun {
        let (daemon, revision) = try playbookService()
        let request = PlaybookDryRunRequest(params: params.isEmpty ? nil : params,
                                            expectedPlaybook: expected?.raw)
        // Like the run request, the body goes out as a raw JSON tree so the
        // expected definition's keys (unknown fields included) are not
        // snake-cased a second time.
        return try await daemon.postJSON(PlaybookDryRun.self, PlaybookPath.dryRun(name),
                                         body: request.jsonBody, revision: revision,
                                         timeout: PlaybookTimeouts.dryRun)
    }

    func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult {
        let (daemon, revision) = try playbookService()
        // `postJSON` keeps every key in `expected_playbook` verbatim; the
        // typed path would snake-case the document's keys a second time.
        var body = request.jsonBody.objectValue ?? [:]
        if needsBoundPlaybookRoute {
            guard let expected = request.expectedRoute,
                  let route = sharedHostRoute(request.host),
                  expected == RemoteEditorRoutePayload(route: route) else {
                throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"))
            }
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            body["expected_route"] = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(expected))
        }
        if supportsShared("playbooks.runs") && supportsShared("playbooks.run_receipts") {
            let id = UUID()
            body["run_id"] = .string(id.uuidString)
            let route = "/playbooks/runs/" + id.uuidString
            do {
                _ = try await daemon.postJSON(BackgroundPlaybookRun.self, "/playbooks/runs",
                    body: .object(body), revision: revision)
            } catch let error as DaemonError where error.kind == .resultUnknown {
                // Reservation may have succeeded. Query the same run only.
            } catch let error as DaemonError where error.code == "playbook_run_unavailable" || error.code == "playbook_request_conflict" {
                var uncertain = error
                uncertain.kind = .resultUnknown
                throw uncertain
            }
            let deadline = ContinuousClock.now + .seconds(PlaybookTimeouts.run(stepCount: stepCount))
            var consecutiveReadFailures = 0
            while ContinuousClock.now < deadline {
                let status: BackgroundPlaybookRun
                do {
                    status = try await daemon.get(BackgroundPlaybookRun.self, route, revision: revision)
                } catch {
                    consecutiveReadFailures += 1
                    if consecutiveReadFailures < 4, !Task.isCancelled, self.revision == revision,
                       (error as? DaemonError)?.status != 404 {
                        // Only non-consuming status reads are retried.
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    throw DaemonError(message: error.localizedDescription + " · " + id.uuidString, kind: .resultUnknown)
                }
                consecutiveReadFailures = 0
                if status.finished {
                    if let result = status.outcome?.result { return result }
                    if let error = status.outcome?.error {
                        throw DaemonError(message: error.text, status: status.outcome?.status,
                                          kind: .response, code: error.code)
                    }
                    break
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw DaemonError(message: L("结果待确认。请刷新核对。") + " · " + id.uuidString, kind: .resultUnknown)
        }
        return try await daemon.postJSON(PlaybookRunResult.self, "/playbooks/run",
                                         body: .object(body), revision: revision,
                                         timeout: PlaybookTimeouts.run(stepCount: stepCount))
    }
}

// MARK: - Configuration management (PM18)

extension Workspace: ConfigSyncService {
    private func configSyncService(allowRemote: Bool = false) throws -> (Daemon, UUID) {
        if remoteServiceName != nil {
            return try managementService(allowRemote && remoteServiceSettingsAvailable, revision: revision)
        }
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func listSnapshots() async throws -> [ConfigSnapshotInfo] {
        let (daemon, revision) = try configSyncService(allowRemote: true)
        return try await daemon.get([ConfigSnapshotInfo].self, "/config/snapshots", revision: revision, timeout: settingsRequestTimeout(8))
    }

    func createSnapshot(label: String?) async throws -> ConfigSnapshotInfo {
        let (daemon, revision) = try configSyncService(allowRemote: true)
        return try await settingsMutation(
            ConfigSnapshotInfo.self, "/config/snapshots", daemon: daemon, method: "POST",
            body: ConfigSnapshotCreateRequest(label: label), revision: revision, timeout: 30)
    }

    func restoreSnapshot(id: String) async throws -> ConfigSnapshotRestoreResponse {
        let (daemon, revision) = try configSyncService(allowRemote: true)
        return try await settingsMutation(
            ConfigSnapshotRestoreResponse.self,
            "/config/snapshots/\(DaemonSettings.pathSegment(id))/restore", daemon: daemon, method: "POST", revision: revision, timeout: 60)
    }

    func deleteSnapshot(id: String) async throws -> Bool {
        let (daemon, revision) = try configSyncService(allowRemote: true)
        let result = try await settingsMutation(
            ConfigSnapshotDeleteResponse.self,
            "/config/snapshots/\(DaemonSettings.pathSegment(id))", daemon: daemon, method: "DELETE", revision: revision, timeout: 30)
        return result.deleted
    }

    var registeredTeamConfigTarget: RemotePaletteScope? {
        guard supportsExtendedSettings, hostRevision != nil else { return nil }
        return RemotePaletteScope(self)
    }

    func listTemplates() async throws -> [ConfigTemplateInfo] {
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        return try await daemon.get([ConfigTemplateInfo].self, "/config/templates", revision: revision,
                                    timeout: settingsRequestTimeout(8))
    }

    func applyTemplate(id: String) async throws -> ConfigTemplateApplyResponse {
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        // Keep the primary wire name as written instead of snake-casing it.
        let body = JSONValue.object(["templateId": .string(id)])
        if remoteServiceName == nil {
            return try await daemon.postJSON(
                ConfigTemplateApplyResponse.self, "/config/templates/apply",
                body: body, revision: revision, timeout: 30, preserveHTTPError: true)
        }
        return try await registeredConfigWrite {
            try await daemon.postJSON(
                ConfigTemplateApplyResponse.self, "/config/templates/apply",
                body: body, revision: revision, timeout: settingsRequestTimeout(30))
        }
    }

    func exportTeamConfig() async throws -> Data {
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        return try await daemon.getRaw("/config/export", revision: revision, timeout: settingsRequestTimeout(30))
    }

    func previewTeamImport(_ bundle: Data) async throws -> TeamConfigImportPreview {
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        return try await daemon.postRaw(TeamConfigImportPreview.self, "/config/import/preview",
                                        body: bundle, revision: revision, timeout: settingsRequestTimeout(30),
                                        preserveHTTPError: true)
    }

    func importTeamConfig(_ bundle: Data) async throws -> TeamConfigImportResult {
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        let local = remoteServiceName == nil
        return try await registeredConfigWrite {
            try await daemon.postRaw(TeamConfigImportResult.self, "/config/import",
                                     body: bundle, revision: revision, timeout: settingsRequestTimeout(60),
                                     preserveHTTPError: local)
        }
    }

    private func registeredConfigWrite<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch var error as DaemonError where error.code == "remote_service_receipt_unknown" {
            error.kind = .resultUnknown
            throw error
        }
    }

    var registeredSyncToolsTarget: RegisteredSyncToolsTarget? {
        guard supportsExtendedSettings, let remoteServiceName, let hostRevision else { return nil }
        return .init(serviceName: remoteServiceName, instance: instanceToken, hostRevision: hostRevision)
    }

    func sshSyncDiff() async throws -> SshSyncDiff {
        let target = registeredSyncToolsTarget
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        let diff = try await daemon.get(SshSyncDiff.self, "/ssh-sync/diff", revision: revision,
                                        timeout: settingsRequestTimeout(8))
        guard revision == self.revision, target == registeredSyncToolsTarget else {
            throw DaemonError(message: L("登记服务或主机配置已变化。请重新读取 SSH 差异并确认。"))
        }
        return diff
    }

    func sshSyncExport() async throws -> SshSyncExportResult {
        let (daemon, revision) = try configSyncService()
        return try await settingsMutation(
            SshSyncExportResult.self, "/ssh-sync/export", daemon: daemon, method: "POST",
            revision: revision, timeout: 20)
    }

    func sshSyncExport(expected target: RegisteredSyncToolsTarget) async throws -> SshSyncExportResult {
        guard target == registeredSyncToolsTarget else {
            throw DaemonError(message: L("登记服务或主机配置已变化。请重新读取 SSH 差异并确认。"))
        }
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        return try await settingsMutation(
            SshSyncExportResult.self, "/ssh-sync/export", daemon: daemon, method: "POST",
            revision: revision, timeout: 20)
    }

    func registeredServiceDoctor(target: RegisteredSyncToolsTarget) async throws -> RegisteredServiceDoctorReport {
        guard target == registeredSyncToolsTarget else {
            throw DaemonError(message: L("登记服务已变化。请重新运行 Doctor。"))
        }
        let (daemon, revision) = try configSyncService(allowRemote: supportsExtendedSettings)
        let report = try await daemon.get(RegisteredServiceDoctorReport.self, "/doctor", revision: revision,
                                          timeout: settingsRequestTimeout(8))
        guard revision == self.revision, target == registeredSyncToolsTarget else {
            throw DaemonError(message: L("登记服务已变化。请重新运行 Doctor。"))
        }
        return report
    }
}

// MARK: - Desktop WebDAV backup (PM19)

extension Workspace: WebDavService {
    private func webDavService() throws -> (Daemon, UUID) {
        if remoteServiceName != nil {
            return try managementService(remoteServiceSettingsAvailable && remoteServiceSettingsTrusted,
                                         revision: revision)
        }
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    private func webDavDatasetDidChange() {
        hostContextRefresh = UUID()
        hostContextSyncRefresh = UUID()
        if remoteServiceName == nil {
            configDidChange()
        } else {
            refresh([.hosts, .groups, .proxies, .connections])
            credentials.refresh()
            if remoteOperationsSupported { snippets.reload() }
        }
    }

    func config() async throws -> DesktopWebDavConfigView {
        let (daemon, revision) = try webDavService()
        return try await daemon.get(DesktopWebDavConfigView.self, "/webdav/config",
                                    revision: revision, timeout: settingsRequestTimeout(8))
    }

    func update(_ request: DesktopWebDavUpdateRequest) async throws -> DesktopWebDavConfigView {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavConfigView.self, "/webdav/config", daemon: daemon, method: "PUT", body: request, revision: revision, timeout: 30)
    }

    func test() async throws -> DesktopWebDavStatus {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavStatus.self, "/webdav/test", daemon: daemon, method: "POST",
            revision: revision, timeout: 45)
    }

    func test(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavStatus.self, "/webdav/test", daemon: daemon, method: "POST",
            body: DesktopWebDavTargetRequest(expectedTarget: expected), revision: revision, timeout: 45)
    }

    func push(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavStatus.self, "/webdav/push", daemon: daemon, method: "POST",
            body: DesktopWebDavTargetRequest(expectedTarget: expected),
            revision: revision, timeout: 90)
    }

    func syncContext(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        let (daemon, revision) = try webDavService()
        let result = try await settingsMutation(
            DesktopWebDavStatus.self, "/webdav/push", daemon: daemon, method: "POST",
            body: DesktopWebDavTargetRequest(expectedTarget: expected, syncContext: true),
            revision: revision, timeout: 90)
        if isCurrentLocalWebDavBinding(revision: revision) { hostContextRefresh = UUID() }
        return result
    }

    func pull() async throws -> DesktopWebDavPullResult {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavPullResult.self, "/webdav/pull", daemon: daemon, method: "POST",
            revision: revision, timeout: 90)
    }

    func pull(expected: DesktopWebDavTarget) async throws -> DesktopWebDavPullResult {
        let (daemon, revision) = try webDavService()
        return try await settingsMutation(
            DesktopWebDavPullResult.self, "/webdav/pull", daemon: daemon, method: "POST",
            body: DesktopWebDavTargetRequest(expectedTarget: expected), revision: revision, timeout: 90)
    }

    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult {
        let (daemon, revision) = try webDavService()
        // Cloud restores require a frozen destination. Local copies use their download ID.
        guard downloadId != nil || expected != nil else {
            throw DaemonError(message: L("缺少已确认的 WebDAV 目标。"), kind: .diagnostic)
        }
        return try await settingsMutation(
            DesktopWebDavRestoreResult.self, "/webdav/restore", daemon: daemon, method: "POST", body: DesktopWebDavRestoreRequest(expectedTarget: expected, downloadId: downloadId),
            revision: revision, timeout: 120)
    }
}

// MARK: - Terminal recordings (PM20)

extension Workspace: RecordingService {
    private func recordingService() throws -> (Daemon, UUID) {
        if remoteServiceName != nil {
            return try managementService(remoteServiceSettingsAvailable && remoteServiceSettingsTrusted,
                                         revision: revision)
        }
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func recordingConfig() async throws -> RecordingConfig {
        let (daemon, revision) = try recordingService()
        return try await daemon.get(RecordingConfig.self, "/recordings/config",
                                    revision: revision, timeout: settingsRequestTimeout(15))
    }

    func setRecordingEnabled(_ enabled: Bool) async throws -> RecordingConfig {
        let (daemon, revision) = try recordingService()
        return try await settingsMutation(
            RecordingConfig.self, "/recordings/config", daemon: daemon, method: "PUT",
            body: RecordingConfig(enabled: enabled), revision: revision, timeout: 15)
    }

    func listRecordings() async throws -> [RecordingInfo] {
        let (daemon, revision) = try recordingService()
        return try await daemon.get([RecordingInfo].self, "/recordings",
                                    revision: revision, timeout: settingsRequestTimeout(20))
    }

    func readRecording(id: String) async throws -> RecordingContent {
        let (daemon, revision) = try recordingService()
        return try await daemon.get(RecordingContent.self,
                                    "/recordings/\(DaemonSettings.pathSegment(id))",
                                    revision: revision, timeout: settingsRequestTimeout(60))
    }

    func deleteRecording(id: String) async throws -> RecordingInfo {
        let (daemon, revision) = try recordingService()
        // The daemon requires `confirm=delete`; without it the DELETE is refused.
        return try await settingsMutation(
            RecordingInfo.self, "/recordings/\(DaemonSettings.pathSegment(id))", daemon: daemon, method: "DELETE", query: [URLQueryItem(name: "confirm", value: "delete")],
            revision: revision, timeout: 20)
    }
}

// MARK: - Container discovery (PM21)

extension Workspace: ContainerService {
    private func containerService() throws -> (Daemon, UUID) {
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func containerRuntimes() async throws -> ContainerRuntimesResponse {
        let (daemon, revision) = try containerService()
        return try await daemon.get(ContainerRuntimesResponse.self, "/containers/runtimes",
                                    revision: revision, timeout: remoteServiceName == nil ? 25 : 65)
    }

    func containers(includeStopped: Bool, runtime: String?) async throws -> ContainersResponse {
        let (daemon, revision) = try containerService()
        var query = [URLQueryItem(name: "includeStopped", value: includeStopped ? "true" : "false")]
        if let runtime, !runtime.isEmpty {
            query.append(URLQueryItem(name: "runtime", value: runtime))
        }
        return try await daemon.get(ContainersResponse.self, "/containers", query: query,
                                    revision: revision, timeout: remoteServiceName == nil ? 30 : 65)
    }

    func startContainerService(runtime: String?) async throws -> ContainerServiceStart {
        let (daemon, revision) = try containerService()
        // The daemon reads `Json<ContainerStartBody>`, so `{}` is still a body.
        return try await daemon.mutateDefinitive(
            ContainerServiceStart.self, "/containers/start-service", method: "POST",
            body: ContainerServiceStartBody(runtime: runtime), revision: revision, timeout: 45)
    }
}

// MARK: - Settings rules and webhook (PM22)

extension Workspace: RulesService {
    private func rulesService(containsSensitiveData: Bool = true) throws -> (Daemon, UUID) {
        if remoteServiceName != nil {
            return try managementService(remoteServiceSettingsAvailable && (!containsSensitiveData || remoteServiceSettingsTrusted),
                                         revision: revision)
        }
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: L("本地服务不可用：\(status)"), kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func algoPrefs() async throws -> AlgoPrefsState {
        let (daemon, revision) = try rulesService(containsSensitiveData: false)
        return try await daemon.get(AlgoPrefsState.self, "/algo/prefs", revision: revision, timeout: settingsRequestTimeout(8))
    }

    func saveAlgoPrefs(_ prefs: SshAlgoPrefs) async throws -> AlgoPrefsState {
        let (daemon, revision) = try rulesService(containsSensitiveData: false)
        return try await settingsMutation(AlgoPrefsState.self, "/algo/prefs", daemon: daemon, method: "PUT",
                                       body: prefs, revision: revision, timeout: 15)
    }

    func resetAlgoPrefs() async throws -> AlgoPrefsState {
        let (daemon, revision) = try rulesService(containsSensitiveData: false)
        return try await settingsMutation(AlgoPrefsState.self, "/algo/prefs", daemon: daemon, method: "DELETE",
                                       revision: revision, timeout: 15)
    }

    func redactRules() async throws -> [RedactRuleInfo] {
        let (daemon, revision) = try rulesService()
        return try await daemon.get([RedactRuleInfo].self, "/redact/rules", revision: revision, timeout: settingsRequestTimeout(8))
    }

    func addRedactRule(pattern: String, replacement: String) async throws -> [RedactRuleInfo] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([RedactRuleInfo].self, "/redact/rules", daemon: daemon, method: "POST",
            body: RedactRuleCreateBody(pattern: pattern, replacement: replacement),
            revision: revision, timeout: 15)
    }

    func updateRedactRule(pattern: String, replacement: String,
                          newPattern: String?) async throws -> [RedactRuleInfo] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation(
            [RedactRuleInfo].self, "/redact/rules/update", daemon: daemon, method: "POST",
            body: RedactRuleUpdateBody(pattern: pattern, replacement: replacement, newPattern: newPattern),
            revision: revision, timeout: 15)
    }

    func deleteRedactRule(pattern: String) async throws -> [RedactRuleInfo] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation(
            [RedactRuleInfo].self, "/redact/rules/delete", daemon: daemon, method: "POST",
            body: RedactRuleDeleteBody(pattern: pattern, force: true),
            revision: revision, timeout: 15)
    }

    func resetRedactRules() async throws -> [RedactRuleInfo] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([RedactRuleInfo].self, "/redact/rules/reset", daemon: daemon, method: "POST", revision: revision, timeout: 15)
    }

    func highlightRules() async throws -> [HighlightRule] {
        let (daemon, revision) = try rulesService()
        return try await daemon.get([HighlightRule].self, "/highlight/rules", revision: revision, timeout: settingsRequestTimeout(8))
    }

    func addHighlightRule(_ rule: HighlightRule) async throws -> [HighlightRule] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([HighlightRule].self, "/highlight/rules", daemon: daemon, method: "POST", body: rule, revision: revision, timeout: 15)
    }

    func updateHighlightRule(keyword: String, rule: HighlightRule) async throws -> [HighlightRule] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([HighlightRule].self, "/highlight/rules/update", daemon: daemon, method: "POST",
            body: HighlightRuleUpdateBody(keyword: keyword, rule: rule),
            revision: revision, timeout: 15)
    }

    func deleteHighlightRule(keyword: String) async throws -> [HighlightRule] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([HighlightRule].self, "/highlight/rules/delete", daemon: daemon, method: "POST",
            body: HighlightRuleDeleteBody(keyword: keyword, force: true),
            revision: revision, timeout: 15)
    }

    func resetHighlightRules() async throws -> [HighlightRule] {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation([HighlightRule].self, "/highlight/rules/reset", daemon: daemon, method: "POST", revision: revision, timeout: 15)
    }

    func webhookConfig() async throws -> WebhookConfig {
        let (daemon, revision) = try rulesService()
        return try await daemon.get(WebhookConfig.self, "/webhook/config", revision: revision, timeout: settingsRequestTimeout(8))
    }

    func saveWebhookConfig(_ config: WebhookConfig) async throws -> WebhookConfig {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation(WebhookConfig.self, "/webhook/config", daemon: daemon, method: "PUT",
                                       body: config.updateBody, revision: revision, timeout: 15)
    }

    /// Read-only delivery results; never sends anything to the receiver.
    func webhookStatus() async throws -> WebhookStatusView {
        let (daemon, revision) = try rulesService()
        return try await daemon.get(WebhookStatusView.self, "/webhook/status", revision: revision, timeout: settingsRequestTimeout(15))
    }

    /// One explicitly confirmed synthetic delivery. The daemon checks
    /// `expected_revision` against the saved configuration before sending.
    func testWebhook(expectedRevision: String) async throws -> WebhookTestResponse {
        let (daemon, revision) = try rulesService()
        return try await settingsMutation(WebhookTestResponse.self, "/webhook/test", daemon: daemon, method: "POST", body: WebhookTestBody(expectedRevision: expectedRevision),
                                       revision: revision, timeout: 20)
    }
}

extension Workspace: ClipboardRedactionService {
    /// Copy redaction is a distinct rule set (`copy_redact_rules.json`),
    /// reached only through `POST /redact/clipboard`; the audit redaction
    /// routes (`/redact/rules`) are never used here.
    func redactClipboard(_ text: String) async throws -> String {
        guard supports(.redactClipboard) else {
            throw DaemonError(message: "copy redaction is not advertised by this daemon (redact.clipboard)",
                              status: 404, kind: .response)
        }
        let (daemon, revision) = try rulesService()
        let response = try await daemon.mutateDefinitive(
            ClipboardRedactResponse.self, "/redact/clipboard", method: "POST",
            body: ClipboardRedactBody(text: text), revision: revision, timeout: 10)
        return response.redacted
    }
}
