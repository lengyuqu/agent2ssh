import Foundation
import Observation

@MainActor @Observable
final class Workspace {
    var hosts: [Host] = []
    private(set) var hostGroups: [HostGroup] = []
    private(set) var hostCapabilities: Set<String> = []
    private(set) var hostRevision: UUID?
    var supportsTerminalFiles: Bool { available && hostCapabilities.contains("sftp.terminal") }
    var canWriteHosts: Bool { available && hostCapabilities.contains("hosts.write") }
    var canImportHosts: Bool { available && hostCapabilities.contains("hosts.import_path") }
    var canCheckFingerprint: Bool { available && hostCapabilities.contains("hosts.fingerprint") }
    var canManageKeys: Bool { available && hostCapabilities.contains("keys.manage") }
    var canCachePassphrase: Bool { available && hostCapabilities.contains("passphrase-cache.write") }
    var canWriteGroups: Bool { available && hostCapabilities.contains("host-groups.write") }
    var canWriteProxies: Bool { available && hostCapabilities.contains("proxies.write") }
    var canDeleteKeys: Bool { available && hostCapabilities.contains("keys.delete") }
    var canImportTrust: Bool { available && hostCapabilities.contains("known-hosts.import") }
    var canForgetSystemTrust: Bool { available && hostCapabilities.contains("known-hosts.system-forget") }
    var selected: String?
    var searchFocus = UUID()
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
    let review = ReviewStore()
    let credentials = CredentialStore()
    let snippets = SnippetStore()
    let tunnels = TunnelStore()
    var authenticating: Bool { tabs.sessions.contains { $0.isOpening } || !openingConnections.isEmpty }
    private var openingConnections = Set<String>()
    var approvals: [Approval] { review.pending }
    private(set) var decisions = Set<String>()
    private(set) var uncertainApprovals = Set<String>()
    private(set) var checkingApprovals = Set<String>()
    private(set) var connectionRequests = Set<String>()
    private(set) var gateChanging = false
    private(set) var gate: Gate?
    let tabs = TerminalTabs()
    @ObservationIgnored let execution = ExecutionCoordinator()
    var terminal: TerminalSession? { tabs.current }
    private(set) var available = false
    private(set) var eventStreamOnline = false
    private(set) var status = "正在查找本地 daemon…"
    private(set) var syncedAt: Date?
    private(set) var eventError: String?
    private(set) var refreshError: String?
    private(set) var actionError: String?
    private(set) var actionNotice: String?
    private(set) var discovering = false

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var auditTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRefresh = Set<Section>()
    @ObservationIgnored private var readErrors = [Section: String]()
    @ObservationIgnored private var periodicTask: Task<Void, Never>?
    @ObservationIgnored private var auditRequested = false
    @ObservationIgnored private var gateAwaitingSnapshot = false

    private enum Section: CaseIterable { case approvals, gate, hosts, connections, groups }

    init(daemon: Daemon? = nil) {
        self.daemon = daemon
        execution.attach(self)
    }

    func start() {
        guard lifecycle == nil else { return }
        lifecycle = Task { [weak self] in await self?.run() }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    func retry() {
        if available {
            refresh()
        } else if !discovering {
            lifecycle?.cancel()
            lifecycle = nil
            periodicTask?.cancel()
            start()
        }
    }

    func stop() {
        lifecycle?.cancel()
        periodicTask?.cancel()
        invalidateInFlight()
        tabs.endAll()
        snippets.reset()
        tunnels.reset()
        execution.shutdown()
        if let daemon { Task { await daemon.cancel() } }
    }

    private func run() async {
        discovering = true
        status = "正在查找本地 daemon…"
        let daemon: Daemon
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
            status = error.localizedDescription
            discovering = false
            return
        }
        discovering = false
        var delay = 500
        while !Task.isCancelled {
            do {
                let bytes = try await daemon.eventBytes()
                var parser = EventStreamParser()
                for try await byte in bytes {
                    guard !Task.isCancelled else { return }
                    if let event = try parser.consume(byte) {
                        if event.eventType == "stream_connected" { delay = 500 }
                        accept(event)
                    }
                }
                throw DaemonError(message: "事件流已断开。")
            } catch {
                guard !Task.isCancelled else { return }
                if eventStreamOnline { review.markGap() }
                eventStreamOnline = false
                eventError = error.localizedDescription
            }

            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled else { return }
            do {
                let health = try await daemon.prepare()
                guard !Task.isCancelled else { return }
                updateDaemon(health)
            } catch {
                guard !Task.isCancelled else { return }
                if available {
                    available = false
                    invalidateInFlight()
                    tabs.endAll()
                }
                status = error.localizedDescription
            }
            delay = min(delay * 2, 8_000)
        }
    }

    private func invalidateInFlight() {
        if !tasks.isEmpty { actionError = "服务连接已变化。正在处理的操作结果待确认，请刷新核对。" }
        generation = UUID()
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        uncertainApprovals.formUnion(decisions)
        decisions.removeAll()
        checkingApprovals.removeAll()
        connectionRequests.removeAll()
        openingConnections.removeAll()
        credentials.reset()
        gateChanging = false
        gateAwaitingSnapshot = false
        refreshTask?.cancel()
        refreshTask = nil
        auditTask?.cancel()
        auditTask = nil
        review.auditLoading = false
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
                uncertainApprovals.removeAll()
                hosts.removeAll()
                hostGroups.removeAll()
                selected = nil
                connections.removeAll()
                gate = nil
                syncedAt = nil
                actionNotice = nil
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
        available = true
        status = "daemon \(health.version) · 本地 HTTP 身份未绑定"
        refresh()
    }

    func accept(_ event: DaemonEvent) {
        guard review.record(event) else { return }
        switch event.eventType {
        case "stream_connected":
            eventStreamOnline = true
            eventError = nil
            refresh()
        case "approval_requested", "approval_responded":
            refresh([.approvals])
        case "gate_changed":
            refresh([.gate])
        default:
            break
        }
    }

    func refresh() {
        credentials.refresh()
        refresh(Set(Section.allCases))
        if auditRequested { queryAudit(review.auditQuery) }
    }

    private func refresh(_ sections: Set<Section>) {
        guard available, let daemon, let revision else { return }
        pendingRefresh.formUnion(sections)
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self, generation] in
            await self?.readSnapshots(from: daemon, revision: revision, generation: generation)
        }
    }

    private func readSnapshots(from daemon: Daemon, revision: UUID, generation: UUID) async {
        defer { if self.generation == generation { refreshTask = nil } }
        while !pendingRefresh.isEmpty, generation == self.generation, !Task.isCancelled {
            let requested = pendingRefresh
            pendingRefresh.removeAll()
            for section in Section.allCases where requested.contains(section) {
                do {
                    switch section {
                    case .hosts:
                        let result = try await daemon.get([Host].self, "/hosts", revision: revision)
                        guard generation == self.generation else { return }
                        if !pendingRefresh.contains(section) {
                            hosts = result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                            if let selected, !hosts.contains(where: { $0.name == selected }) { self.selected = nil }
                        }
                    case .groups:
                        if canWriteHosts {
                            let groups = try await daemon.get([HostGroup].self, "/host-groups", revision: revision)
                            guard generation == self.generation else { return }
                            if !pendingRefresh.contains(section) { hostGroups = groups }
                        } else {
                            hostGroups = []
                        }
                    case .connections:
                        let result = try await daemon.get([Connection].self, "/connections", revision: revision)
                        guard generation == self.generation else { return }
                        if !pendingRefresh.contains(section) { connections = result }
                    case .approvals:
                        let result = try await daemon.get([Approval].self, "/approvals", revision: revision)
                        guard generation == self.generation else { return }
                        if !pendingRefresh.contains(section) {
                            review.replaceApprovals(result)
                            uncertainApprovals.subtract(checkingApprovals)
                            uncertainApprovals.formIntersection(Set(review.pending.map(\.id)))
                            checkingApprovals.removeAll()
                        }
                    case .gate:
                        let result = try await daemon.get(Gate.self, "/gate", revision: revision)
                        guard generation == self.generation else { return }
                        if !pendingRefresh.contains(section) {
                            gate = result
                            if gateAwaitingSnapshot {
                                gateAwaitingSnapshot = false
                                gateChanging = false
                            }
                        }
                    }
                    readErrors.removeValue(forKey: section)
                } catch {
                    guard generation == self.generation else { return }
                    readErrors[section] = error.localizedDescription
                    if section == .approvals { checkingApprovals.removeAll() }
                }
            }
            refreshError = Section.allCases.compactMap { readErrors[$0] }.first
            if readErrors.isEmpty, pendingRefresh.isEmpty { syncedAt = .now }
        }
    }

    func queryAudit(_ query: AuditQuery) {
        guard query.valid else { return }
        auditRequested = true
        if query != review.auditQuery {
            review.audit.removeAll()
            review.auditTime = nil
        }
        review.auditQuery = query
        guard available, let daemon, let revision else { return }
        auditTask?.cancel()
        review.auditLoading = true
        review.auditError = nil
        auditTask = Task { [weak self, generation] in
            guard let self else { return }
            defer {
                if generation == self.generation, !Task.isCancelled { self.review.auditLoading = false }
            }
            do {
                let rows = try await daemon.get([AuditEntry].self, "/audit", query: query.parameters, revision: revision)
                guard generation == self.generation, !Task.isCancelled else { return }
                self.review.audit = rows
                self.review.auditTime = .now
            } catch {
                guard generation == self.generation, !Task.isCancelled else { return }
                self.review.auditError = error.localizedDescription
            }
        }
    }

    func retain(_ host: String, connect: Bool) {
        guard available, let daemon, let revision, connectionRequests.insert(host).inserted else { return }
        if connect { openingConnections.insert(host) }
        perform {
            let alias = DaemonSettings.pathSegment(host)
            let result = try await daemon.post(Acknowledgment.self, "/connections/\(alias)/\(connect ? "connect" : "disconnect")",
                                               revision: revision, timeout: 600)
            try Self.acknowledge(result)
        } finished: { _ in
            self.connectionRequests.remove(host)
            self.openingConnections.remove(host)
            self.refresh([.connections, .approvals, .gate])
        }
    }

    func respond(to id: String, approve: Bool) {
        guard available, let daemon, let revision, !uncertainApprovals.contains(id), !checkingApprovals.contains(id),
              let request = review.pending.first(where: { $0.id == id }),
              let expiresAt = request.expiresAt, expiresAt > .now,
              decisions.insert(id).inserted else { return }
        perform {
            let id = DaemonSettings.pathSegment(id)
            let result = try await daemon.post(Acknowledgment.self, "/approvals/\(id)/\(approve ? "approve" : "reject")",
                                               revision: revision)
            try Self.acknowledge(result)
        } finished: { error in
            self.decisions.remove(id)
            if error == nil {
                self.review.markDecided(id, status: approve ? "approved" : "rejected")
                self.actionNotice = approve ? "已提交批准决定，执行结果可在审计中查看。" : "已提交拒绝决定。"
            } else if (error as? DaemonError)?.kind == .resultUnknown {
                self.uncertainApprovals.insert(id)
            } else {
                self.checkingApprovals.insert(id)
            }
            self.refresh([.approvals])
            if self.auditRequested { self.queryAudit(self.review.auditQuery) }
        }
    }

    func refreshApprovals() { refresh([.approvals]) }

    /// A short, user-facing explanation for an action the window could not
    /// complete. It never replaces an error, and it clears on the next action.
    func noteAction(_ message: String) {
        actionError = nil
        actionNotice = message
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
                           target: session?.id, host: session?.host,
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
            noteAction("已插入片段「\(plan.snippet.name)」，未回车执行。")
        default:
            noteAction("片段「\(plan.snippet.name)」：\(outcome.message)")
        }
        return outcome
    }

    func recheckApproval(_ id: String) {
        guard available else { return }
        checkingApprovals.insert(id)
        refreshApprovals()
    }

    func setGate(paused: Bool, reason: String?) {
        guard available, let daemon, let revision, let gate, gate.paused != paused, !gateChanging else { return }
        gateChanging = true
        perform {
            _ = try await daemon.post(Gate.self, "/gate/\(paused ? "pause" : "resume")",
                                      body: Gate.Update(reason: reason), revision: revision)
        } finished: { _ in
            self.gateAwaitingSnapshot = true
            self.refresh([.gate, .approvals])
        }
    }

    func openTerminal(for host: String, newTab: Bool = false, reopening: TerminalSession? = nil) {
        guard let profile = hosts.first(where: { $0.name == host }) else { return }
        if !newTab, reopening == nil, let existing = tabs.existing(for: profile) {
            selectTerminal(existing)
            return
        }
        guard available, let daemon, let revision else { return }
        if let reopening {
            guard reopening.isClosed, reopening.matches(profile), tabs.containing(reopening) != nil else { return }
        }
        selected = host
        let session = tabs.insert(profile, reopening: reopening)
        startTerminal(session, on: daemon, revision: revision)
    }

    func canSplit(_ direction: TerminalSplitDirection, host: String? = nil) -> Bool {
        guard available, tabs.displayed, tabs.canSplit(direction) else { return false }
        if let host { return hosts.contains { $0.name == host } }
        return terminal.map { session in hosts.contains(where: session.matches) } ?? false
    }

    func splitTerminal(_ direction: TerminalSplitDirection, host: String? = nil) {
        guard canSplit(direction, host: host), let daemon, let revision,
              let profile = hosts.first(where: { $0.name == (host ?? terminal?.host) }),
              let session = tabs.split(profile, direction: direction) else { return }
        selected = profile.name
        startTerminal(session, on: daemon, revision: revision)
    }

    private func startTerminal(_ session: TerminalSession, on daemon: Daemon, revision: UUID) {
        session.view.activatePane = { [weak self, weak session] in
            guard let self, let session, tabs.focusFromView(session) else { return }
            selected = hosts.first(where: session.matches)?.name
        }
        // Selecting terminal output can carry that text into the execution
        // window as an unsubmitted draft; it never executes by itself.
        session.view.runSelection = { [weak self, weak session] text in
            guard let self, let session, !session.isClosed else { return }
            self.execution.launch(host: session.host, command: text)
        }
        session.start(on: daemon, revision: revision, capabilities: hostCapabilities)
    }

    func selectTerminal(_ session: TerminalSession) {
        guard tabs.containing(session) != nil else { return }
        tabs.activate(session)
        selected = hosts.first(where: session.matches)?.name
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
        if active { selected = terminal.flatMap { pane in hosts.first(where: pane.matches)?.name } ?? selected }
    }

    func removeTab(_ tab: TerminalTab) {
        let active = tab === tabs.currentTab
        tabs.remove(tab)
        if active, let terminal { selected = hosts.first(where: terminal.matches)?.name }
    }

    private static func acknowledge(_ response: Acknowledgment) throws {
        guard response.ok else { throw DaemonError(message: "daemon 未确认操作。", kind: .resultUnknown) }
    }

    func hostReferences(_ alias: String) -> [String] {
        hosts.filter { $0.name != alias && $0.jumpHost == alias }.map(\.name)
    }

    func hostChoices(revision: UUID?) async throws -> ([HostGroup], [HostProxy]) {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        async let groups = daemon.get([HostGroup].self, "/host-groups", revision: revision)
        async let proxies = daemon.get([HostProxy].self, "/proxies", revision: revision)
        return try await (groups, proxies)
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

    func saveProxy(_ proxy: ProxyWrite, revision: UUID?) async throws -> HostProxy {
        let (daemon, revision) = try managementService(canWriteProxies, revision: revision)
        defer { refresh([.hosts, .connections]) }
        return try await daemon.post(HostProxy.self, "/proxies", body: proxy, revision: revision)
    }

    func removeChoice(_ id: String, proxy: Bool, revision: UUID?) async throws -> Bool {
        let (daemon, revision) = try managementService(proxy ? canWriteProxies : canWriteGroups, revision: revision)
        defer { refresh([.hosts, .connections, .groups]) }
        let resource = proxy ? "proxies" : "host-groups"
        return try await daemon.mutate(RemovedResponse.self, "/\(resource)/\(DaemonSettings.pathSegment(id))",
                                       method: "DELETE", revision: revision).removed
    }

    func removeKey(_ name: String, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canDeleteKeys, revision: revision)
        do {
            let result = try await daemon.mutate(RemovedResponse.self, "/keys/by-name/\(DaemonSettings.pathSegment(name))",
                                                 method: "DELETE", revision: revision)
            guard result.removed else { throw DaemonError(message: "密钥未删除。") }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let keys = try? await managedKeys(revision: revision)
            let status = keys.map {
                $0.contains { $0.name == name }
                    ? "列表中仍有「\(name)」，请核对公钥。"
                    : "已重查，列表中没有「\(name)」。"
            }
            throw DaemonError(message: status ?? "暂时无法重查密钥列表。",
                              status: error.status, traceId: error.traceId, kind: .resultUnknown)
        }
    }

    func importTrust(_ file: URL?, preview: Bool, revision: UUID?) async throws -> TrustImportSummary {
        let (daemon, revision) = try managementService(canImportTrust, revision: revision)
        let scoped = file?.startAccessingSecurityScopedResource() == true
        defer { if scoped { file?.stopAccessingSecurityScopedResource() } }
        let path = file?.path ?? DaemonSettings.sshDirectory.appending(path: "known_hosts").path
        return try await daemon.post(TrustImportSummary.self, "/known-hosts/import",
                                     body: TrustImport(path: path, preview: preview), revision: revision)
    }

    func systemTrust(_ request: SystemTrustRequest, revision: UUID?) async throws -> SystemTrustResult {
        let (daemon, revision) = try managementService(canForgetSystemTrust, revision: revision)
        return try await daemon.post(SystemTrustResult.self, "/known-hosts/system/forget",
                                     body: request, revision: revision)
    }

    private func readHosts(from daemon: Daemon, revision: UUID) async throws -> [Host] {
        let result = try await daemon.get([Host].self, "/hosts", revision: revision)
        guard revision == self.revision else { throw DaemonError(message: "服务已变化，请刷新。") }
        hosts = result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if let selected, !hosts.contains(where: { $0.name == selected }) { self.selected = nil }
        return hosts
    }

    func reloadEditedHost(_ name: String, revision: UUID?) async throws -> Host? {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        return try await readHosts(from: daemon, revision: revision).first { $0.name == name }
    }

    func writeHost(_ write: HostWrite, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        defer { refresh([.hosts, .connections]) }
        do {
            let saved = try await daemon.mutate(Host.self, "/hosts", method: "PUT", body: write, revision: revision)
            if self.revision == revision {
                hosts.removeAll { $0.name == saved.name || $0.name == write.originalName }
                hosts.append(saved)
                hosts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                selected = saved.name
                actionNotice = "已保存主机 \(saved.name)。"
            }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let refreshed = try? await readHosts(from: daemon, revision: revision)
            let names = Set([write.originalName, write.host.profile.name].compactMap { $0 })
            let found = refreshed?.filter { names.contains($0.name) }.map(\.name)
            let summary = found.map { $0.isEmpty ? "未找到相关别名。" : "已查到 \($0.joined(separator: "、"))。" }
            throw DaemonError(message: (summary ?? "暂时无法重查主机列表。") + " " + error.message,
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
                              canWrite: canWriteHosts, changed: changed)
    }

    /// Deletes the planned hosts one at a time, freezing the plan at
    /// confirmation time.
    ///
    /// No atomic batch route exists, so this never claims the run is a
    /// transaction. Each host gets its own verdict:
    ///
    /// - a 404 is reported as already gone, not as a failure;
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
                    result: .notAttempted("本地服务不可用或未提供主机写入能力")))
            }
            return HostBatchReport(outcomes: sorted(outcomes), stoppedEarly: false)
        }

        for (index, target) in plan.targets.enumerated() {
            // A daemon restart or re-bind mid-run invalidates the plan: the
            // remaining names may now mean different hosts.
            guard self.revision == revision else {
                stoppedEarly = true
                for rest in plan.targets[index...] {
                    outcomes.append(HostBatchOutcome(
                        host: rest.host, result: .notAttempted("本地服务实例已变化")))
                }
                break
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
                        result: .notAttempted("上一台的结果待确认，已停止后续删除")))
                }
                break
            }
        }
        return HostBatchReport(outcomes: sorted(outcomes), stoppedEarly: stoppedEarly)
    }

    /// One host, one DELETE. Never retried.
    private func deleteOne(_ host: Host, daemon: Daemon, revision: UUID) async
        -> HostBatchOutcome.Result {
        do {
            _ = try await daemon.mutate(EmptyResponse.self,
                                        "/hosts/\(DaemonSettings.pathSegment(host.name))",
                                        method: "DELETE", revision: revision)
            if self.revision == revision {
                hosts.removeAll { $0.name == host.name }
                if selected == host.name { selected = nil }
            }
            return .deleted
        } catch let error as DaemonError {
            switch error.kind {
            case .resultUnknown:
                // Re-read before reporting: the delete may have landed.
                if let refreshed = try? await readHosts(from: daemon, revision: revision),
                   self.revision == revision {
                    hosts = refreshed
                    if !refreshed.contains(where: { $0.name == host.name }) {
                        if selected == host.name { selected = nil }
                        return .deleted
                    }
                }
                return .unknown(error.message)
            case .response:
                // 404: already gone, which is the outcome the user wanted.
                if error.status == 404 { return .deleted }
                return .failed(error.message, status: error.status)
            case .diagnostic:
                return .failed(error.message, status: error.status)
            }
        } catch {
            return .failed(error.localizedDescription, status: nil)
        }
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
        guard host.canDeleteOverHTTP else { throw DaemonError(message: "该别名不能通过此窗口删除，请使用 CLI 或现有桌面版。") }
        let (daemon, revision) = try managementService(canWriteHosts, revision: revision)
        defer { refresh([.hosts, .connections]) }
        do {
            _ = try await daemon.mutate(EmptyResponse.self, "/hosts/\(DaemonSettings.pathSegment(host.name))",
                                        method: "DELETE", revision: revision)
            if self.revision == revision {
                hosts.removeAll { $0.name == host.name }
                if selected == host.name { selected = nil }
                actionNotice = "已删除主机 \(host.name)。"
            }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            _ = try? await readHosts(from: daemon, revision: revision)
            throw error
        }
    }

    func importHosts(_ url: URL?, revision: UUID?) async throws -> [Host] {
        let (daemon, revision) = try managementService(canImportHosts, revision: revision)
        defer { refresh([.hosts]) }
        let scoped = url?.startAccessingSecurityScopedResource() == true
        defer { if scoped { url?.stopAccessingSecurityScopedResource() } }
        do {
            let added = try await daemon.post([Host].self, "/hosts/import",
                                              body: url.map { HostImport(path: $0.path) }, revision: revision)
            _ = try? await readHosts(from: daemon, revision: revision)
            return added
        } catch let error as DaemonError where error.kind == .resultUnknown {
            _ = try? await readHosts(from: daemon, revision: revision)
            throw error
        }
    }

    /// Whether this daemon can import a Netcatty backup.
    ///
    /// Deliberately its own capability check: `netcatty.import` and
    /// `hosts.import_path` are independent, so an old daemon that still imports
    /// `~/.ssh/config` must not gain or lose that entry because of this one.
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
            throw DaemonError(message: "此 daemon 不提供 Netcatty 导入。")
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
        guard host.canUsePath else { throw DaemonError(message: "此别名无法通过主机路径访问，请使用现有桌面版。") }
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
            switch write {
            case let .generate(body):
                return try await daemon.post(ManagedKey.self, "/keys/generate", body: body, revision: revision, timeout: 45)
            case let .copy(body):
                return try await daemon.post(ManagedKey.self, "/keys/import", body: body, revision: revision)
            }
        } catch let error as DaemonError where error.kind == .resultUnknown {
            let keys = try? await managedKeys(revision: revision)
            let status = keys.map {
                $0.contains { $0.name == write.name }
                    ? "列表中已有「\(write.name)」。请核对其公钥。"
                    : "当前列表未找到「\(write.name)」。"
            }
            throw DaemonError(message: status ?? "暂时无法查询密钥列表。",
                              status: error.status, traceId: error.traceId, kind: .resultUnknown)
        }
    }

    enum PassphraseChange {
        case remember(host: String, value: String)
        case forget(host: String)
        case clear
    }

    func changePassphrase(_ change: PassphraseChange, revision: UUID?) async throws {
        let (daemon, revision) = try managementService(canCachePassphrase, revision: revision)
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

    private func managementService(_ supported: Bool, revision: UUID?) throws -> (Daemon, UUID) {
        guard supported, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: "此操作暂不可用。请刷新本地服务。")
        }
        return (daemon, revision)
    }

    private func fingerprintPath(_ host: Host, _ operation: String) -> String {
        "/hosts/\(DaemonSettings.pathSegment(host.name))/\(operation)"
    }

    private func perform(
        _ operation: @escaping @MainActor () async throws -> Void,
        finished: @escaping @MainActor ((any Error)?) -> Void
    ) {
        let id = UUID()
        actionError = nil
        actionNotice = nil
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
            if let failure { self.actionError = failure.localizedDescription }
            finished(failure)
        }
    }

}

// MARK: - Shared execution service

extension Workspace: ExecutionService {
    private func executionService() throws -> (Daemon, UUID) {
        guard available, let daemon, let revision, revision == self.revision else {
            throw DaemonError(message: "本地服务不可用：\(status)", kind: .diagnostic)
        }
        return (daemon, revision)
    }

    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
        let (daemon, revision) = try executionService()
        let local = request.host == "local" || request.host.hasPrefix("local:")
        return try await daemon.post(ExecResult.self, local ? "/local-exec" : "/exec",
                                     body: request, revision: revision, timeout: timeout)
    }

    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
        let (daemon, revision) = try executionService()
        return try await daemon.post(ExecMultiBatchResult.self, "/exec-multi",
                                     body: request, revision: revision, timeout: timeout)
    }

    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] {
        let (daemon, revision) = try executionService()
        return try await daemon.post([PingResult].self, "/ping", body: request,
                                     revision: revision, timeout: timeout)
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
}
