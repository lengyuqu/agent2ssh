import Foundation
import Observation

@MainActor @Observable
final class Workspace {
    var hosts: [Host] = []
    var selected: String?
    var searchFocus = UUID()
    var connections: [Connection] = []
    let review = ReviewStore()
    let credentials = CredentialStore()
    var authenticating: Bool { terminal?.isOpening == true || !openingConnections.isEmpty }
    private var openingConnections = Set<String>()
    var approvals: [Approval] { review.pending }
    private(set) var decisions = Set<String>()
    private(set) var uncertainApprovals = Set<String>()
    private(set) var checkingApprovals = Set<String>()
    private(set) var connectionRequests = Set<String>()
    private(set) var gateChanging = false
    private(set) var gate: Gate?
    private(set) var terminal: TerminalSession?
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

    private enum Section: CaseIterable { case approvals, gate, hosts, connections }

    init(daemon: Daemon? = nil) { self.daemon = daemon }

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
        terminal?.close()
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
                    terminal?.close()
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
        if revision != health.revision {
            if revision != nil {
                invalidateInFlight()
                terminal?.close()
                review.reset()
                uncertainApprovals.removeAll()
                hosts.removeAll()
                connections.removeAll()
                gate = nil
                syncedAt = nil
                actionNotice = nil
            }
            revision = health.revision
        }
        if let daemon { credentials.bind(daemon, health: health) }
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

    func openTerminal(for host: String, replacing: TerminalSession? = nil) {
        if let terminal, !terminal.isClosed, terminal.host == host {
            terminal.focus()
            return
        }
        guard available, let daemon, let revision else { return }
        if let terminal, !terminal.isClosed, terminal !== replacing { return }
        terminal?.close()
        let session = TerminalSession(host: host, address: hosts.first(where: { $0.name == host })?.address)
        terminal = session
        session.start(on: daemon, revision: revision)
    }

    private static func acknowledge(_ response: Acknowledgment) throws {
        guard response.ok else { throw DaemonError(message: "daemon 未确认操作。", kind: .resultUnknown) }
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
