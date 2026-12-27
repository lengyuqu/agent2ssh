import Foundation
import Observation

/// The daemon's persistent SSH PTY sessions and resident local shells.
///
/// Two object kinds live here and they behave differently in one way that
/// matters more than anything else:
///
/// - `GET /sessions/{id}/read` **consumes** the shared output buffer. Reading is
///   therefore never automatic: no page open, no selection, no timer, no SSE
///   nudge and no retry after a lost reply may call it. Only an explicit,
///   confirmed "读取一次" does, once per confirmation.
/// - `GET /resident-sessions/{id}` consumes nothing, so a visible detail may be
///   polled — but it is a rolling snapshot, so the new value **replaces** what
///   was shown rather than being appended to it.
///
/// A third kind is deliberately absent: the app's own interactive terminal tabs
/// and splits. They have their own identity and lifecycle and are not daemon
/// sessions; nothing here maps a host alias across the three.
@MainActor @Observable
final class SessionStore {
    // MARK: Persistent PTY sessions

    private(set) var persistent: [PersistentSession] = []
    private(set) var persistentLoaded = false
    private(set) var persistentLoading = false
    private(set) var persistentError: SessionFailure?
    /// Output from the last explicit read, keyed by session id.
    ///
    /// Kept per session so one session's output never appears under another, and
    /// so a read that returned nothing is distinguishable from "never read".
    private(set) var reads: [String: SessionReadResult] = [:]
    /// The session whose read is in flight. A second click while this is set is
    /// ignored rather than queued — two reads would consume twice.
    private(set) var reading: String?
    /// The session whose write permission is on. Cleared whenever the selection,
    /// the session surface or the daemon instance changes.
    private(set) var writeEnabled: String?
    /// The session whose write request is in flight. A second submit while this
    /// is set is refused instead of queued.
    private(set) var writing: String?
    /// The persistent session the user is presently looking at, when the
    /// session surface reports it. Used to drop authorizations and unconfirmed
    /// prompts when the row changes.
    private(set) var selectedSessionId: String?
    /// A confirmed-readable prompt waiting for the user's explicit decision.
    /// It carries the exact session ID and daemon revision captured when the
    /// "读取一次" button was pressed; cancelling or leaving clears it without a
    /// request.
    private(set) var readPrompt: SessionReadPrompt?

    // MARK: Resident shells

    private(set) var resident: [ResidentSessionSummary] = []
    private(set) var residentLoaded = false
    private(set) var residentLoading = false
    private(set) var residentError: SessionFailure?
    /// The resident detail currently on screen, if any. Polling follows this.
    private(set) var selectedResidentId: String?
    private(set) var residentDetail: ResidentSessionDetail?
    private(set) var residentDetailError: SessionFailure?
    /// True while a detail poll is in flight, so only one request is outstanding.
    private(set) var residentPolling = false
    /// Set when a detail request failed for a reason worth showing next to the
    /// output rather than replacing it.
    private(set) var residentDetailStale = false

    // MARK: Shared

    private(set) var closing: String?
    private(set) var navigation: SessionNavigationRequest?
    private(set) var operationPrompt: SessionOperationPrompt?
    private(set) var operationInFlight: SessionOperation?
    private(set) var operationResults: [SessionOperation.Target: SessionOperationResponse] = [:]
    private(set) var uncertainOperations: Set<SessionOperation.Target> = []
    private(set) var unsupportedRoutes: Set<SessionOperation.Route> = []
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var closeToken: UUID?

    var busy: Bool { operationInFlight != nil || writing != nil || closing != nil }
    /// The identity of one read, so a late reply for an older read cannot land
    /// under a session the user has since moved to.
    @ObservationIgnored private var readGeneration = UUID()
    @ObservationIgnored private var detailGeneration = UUID()
    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var listTask: Task<Void, Never>?
    /// The revision the current write permission was granted under.
    @ObservationIgnored private var writeAuthorizationRevision: UUID?
    /// Identity of the authorization; a late write reply cannot clear state
    /// belonging to a newer authorization or a newer session.
    @ObservationIgnored private var writeToken: UUID?
    @ObservationIgnored private var promptGeneration: UInt64 = 0
    /// How often a visible resident detail is refreshed. The route consumes
    /// nothing, so this is safe; it is still a poll, so it stops the moment the
    /// detail is closed.
    private let pollInterval: Duration

    init(pollInterval: Duration = .seconds(2)) {
        self.pollInterval = pollInterval
    }

    var bound: Bool { daemon != nil }

    func bind(_ daemon: Daemon, revision: UUID?) {
        if self.revision != revision, self.revision != nil {
            // A different daemon instance: its sessions are not ours. Drop
            // everything rather than showing objects that no longer exist.
            listTask?.cancel()
            stopDetailPolling()
            resetLists()
        }
        self.daemon = daemon
        self.revision = revision
    }

    func reset() {
        listTask?.cancel(); listTask = nil
        stopDetailPolling()
        daemon = nil
        revision = nil
        resetLists()
    }

    private func resetLists() {
        persistent = []
        persistentLoaded = false
        persistentLoading = false
        persistentError = nil
        reads = [:]
        reading = nil
        writeEnabled = nil
        writing = nil
        selectedSessionId = nil
        readPrompt = nil
        writeAuthorizationRevision = nil
        writeToken = nil
        resident = []
        residentLoaded = false
        residentLoading = false
        residentError = nil
        selectedResidentId = nil
        residentDetail = nil
        residentDetailError = nil
        residentDetailStale = false
        closing = nil
        closeToken = nil
        navigation = nil
        cancelOperation()
        operationInFlight = nil
        operationResults = [:]
        uncertainOperations = []
        unsupportedRoutes = []
        readGeneration = UUID()
        detailGeneration = UUID()
        promptGeneration &+= 1
    }

    // MARK: - Lists

    /// Loads both lists. Never reads output.
    func load() {
        guard let daemon, let revision else { return }
        listTask?.cancel()
        persistentLoading = true
        residentLoading = true
        listTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                let sessions = try await daemon.get([PersistentSession].self, "/sessions",
                                                    revision: revision)
                guard !Task.isCancelled, self.revision == revision else { return }
                persistent = sessions
                persistentLoaded = true
                persistentError = nil
                // A vanished row must not keep a stale authorization or an
                // unconfirmed consuming-read prompt alive.
                if let selected = selectedSessionId,
                   !sessions.contains(where: { $0.id == selected }) {
                    select(nil)
                }
                if let prompt = readPrompt,
                   !sessions.contains(where: { $0.id == prompt.sessionId }) {
                    readPrompt = nil
                }
            } catch {
                guard !Task.isCancelled, self.revision == revision else { return }
                persistentError = SessionFailure.classify(error)
            }
            persistentLoading = false
            do {
                let shells = try await daemon.get([ResidentSessionSummary].self,
                                                  "/resident-sessions", revision: revision)
                guard !Task.isCancelled, self.revision == revision else { return }
                resident = shells
                residentLoaded = true
                residentError = nil
                if let id = selectedResidentId,
                   !shells.contains(where: { $0.id == id }) {
                    closeDetail()
                }
            } catch {
                guard !Task.isCancelled, self.revision == revision else { return }
                residentError = SessionFailure.classify(error)
            }
            residentLoading = false
        }
    }

    /// Forget the output of one session without touching the daemon.
    func forgetRead(_ id: String) {
        reads[id] = nil
    }

    // MARK: - Interaction scope

    /// Tell the store which persistent row the user is viewing. Changing rows
    /// clears every unconfirmed consuming-read prompt and write authorization.
    func select(_ id: String?) {
        guard selectedSessionId != id else { return }
        selectedSessionId = id
        cancelOperation()
        readPrompt = nil
        clearWriteAuthorization()
    }

    /// Called when the session segment is switched or the view disappears:
    /// unconfirmed reads, write permission and easy-to-misdeliver drafts must
    /// not survive into another surface.
    func clearSessionInteraction() {
        cancelOperation()
        readPrompt = nil
        clearWriteAuthorization()
    }

    // MARK: - The consuming read

    nonisolated static func sessionPath(_ id: String, suffix: String = "") -> String {
        "/sessions/\(DaemonSettings.pathSegment(id))\(suffix)"
    }

    nonisolated static func residentSessionPath(_ id: String) -> String {
        "/resident-sessions/\(DaemonSettings.pathSegment(id))"
    }

    /// The exact bytes the client sends for one confirmed line on the
    /// persistent PTY route: the line itself plus exactly one `\n`. The daemon
    /// writes raw bytes to its embedded SSH PTY and does not add a terminator,
    /// unlike `/terminal/broadcast` (server-side carriage return) and snippet
    /// insertion (no terminator at all).
    nonisolated static func wireInput(for line: String) -> String {
        line + "\n"
    }

    /// Ask for a consuming read confirmation. No request is made until
    /// `confirmReadPrompt()` is called with the captured session and revision.
    @discardableResult
    func requestRead(_ id: String, host: String) -> Bool {
        guard daemon != nil, let revision, reading == nil, readPrompt == nil, !busy,
              !id.isEmpty else { return false }
        promptGeneration &+= 1
        readPrompt = SessionReadPrompt(sessionId: id, host: host,
                                       revision: revision, token: promptGeneration)
        return true
    }

    /// Cancel the unconfirmed read prompt. Always zero requests.
    func cancelReadPrompt() {
        readPrompt = nil
    }

    /// Confirm the prompt exactly once. The frozen revision is re-checked; if
    /// the instance changed, no request is sent and the failure is surfaced.
    @discardableResult
    func confirmReadPrompt() -> Bool {
        guard let prompt = readPrompt else { return false }
        readPrompt = nil
        return readOnce(prompt.sessionId, frozenRevision: prompt.revision)
    }

    /// Read the buffer once. This is the only path to `GET /sessions/{id}/read`.
    ///
    /// Called only from an explicit user action. Nothing in this class schedules
    /// it: not `load`, not a selection change, not a timer, not an event.
    @discardableResult
    func readOnce(_ id: String, frozenRevision: UUID? = nil) -> Bool {
        guard let daemon, let revision, reading == nil, !busy else { return false }
        if let frozenRevision, frozenRevision != revision {
            reads[id] = SessionReadResult(output: "", bytes: 0, at: Date(),
                                          failure: .instanceChanged, consumedUnknown: false)
            return false
        }
        let generation = UUID()
        readGeneration = generation
        reading = id
        Task { [weak self] in
            guard let self, self.revision == revision, self.readGeneration == generation else { return }
            do {
                let result = try await daemon.getConsuming(SessionRead.self,
                                                           Self.sessionPath(id, suffix: "/read"),
                                                           revision: revision)
                guard self.readGeneration == generation, self.revision == revision else { return }
                reads[id] = SessionReadResult(output: result.output,
                                              bytes: result.output.utf8.count,
                                              at: Date())
                if reading == id { reading = nil }
            } catch {
                guard self.readGeneration == generation, self.revision == revision else { return }
                let failure = SessionFailure.classify(error)
                let uncertain: Bool
                switch failure {
                case .gone, .routeMissing, .notPermitted, .gatePaused, .limited, .instanceChanged:
                    // The daemon answered with a refusal or the instance is
                    // gone; this request did not take the shared buffer.
                    uncertain = false
                case .resultUnknown, .failed:
                    // A transport failure may still have consumed the buffer.
                    // Saying so is the honest answer; retrying would consume
                    // again, so the user decides.
                    uncertain = true
                }
                reads[id] = SessionReadResult(output: "", bytes: 0, at: Date(),
                                              failure: failure, consumedUnknown: uncertain)
                if reading == id { reading = nil }
            }
        }
        return true
    }

    // MARK: - Write

    /// Turn write permission on for exactly one session, bound to the current
    /// daemon revision.
    ///
    /// Off by default and per-session on purpose: a write lands in a shell other
    /// clients may be sharing, so the permission is a decision about one target,
    /// not a mode.
    func enableWrite(_ id: String) {
        clearWriteAuthorization()
        writeEnabled = id
        writeAuthorizationRevision = revision
    }

    func disableWrite() {
        clearWriteAuthorization()
    }

    private func clearWriteAuthorization() {
        writeEnabled = nil
        writeAuthorizationRevision = nil
    }

    /// Submit one clean line with exactly one line ending, as the persistent
    /// PTY protocol requires. Broadcast appends its own carriage return
    /// server-side and snippets are only inserted; this is the only path that
    /// adds `\n` for a persistent session.
    func write(_ id: String, line: String) async -> Result<Void, SessionFailure> {
        // Permission first: if this session is not the one the user authorized,
        // the answer is "not permitted" regardless of the connection state.
        guard writeEnabled == id else { return .failure(.notPermitted) }
        guard !id.isEmpty else { return .failure(.notPermitted) }
        if let failure = SessionOperation.lineFailure(line) { return .failure(failure) }
        guard let daemon, let revision else { return .failure(.instanceChanged) }
        guard writeAuthorizationRevision == revision else {
            clearWriteAuthorization()
            return .failure(.instanceChanged)
        }
        guard !busy else {
            return .failure(.failed(L("上一次写入仍在处理中，请稍候。")))
        }
        let token = UUID()
        writing = id
        writeToken = token
        defer {
            if writeToken == token { writing = nil; writeToken = nil }
        }
        do {
            try await sendLine(line, id: id, daemon: daemon, revision: revision)
            return .success(())
        } catch let failure as SessionFailure {
            return .failure(failure)
        } catch {
            return .failure(SessionFailure.operation(error))
        }
    }

    // MARK: - Resident detail (non-consuming)

    /// Show one resident session's detail and start a controlled poll.
    ///
    /// Safe to poll because this route consumes nothing, but the value it returns
    /// is a snapshot: `residentDetail` is **replaced**, never appended.
    func openDetail(_ id: String) {
        guard let daemon, let revision else { return }
        if selectedResidentId != id {
            cancelOperation()
            selectedResidentId = id
            residentDetail = nil
        }
        stopDetailPolling()
        let generation = UUID()
        detailGeneration = generation
        residentDetailError = nil
        residentDetailStale = false
        residentPolling = true

        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let detail = try await daemon.get(ResidentSessionDetail.self,
                                                      Self.residentSessionPath(id),
                                                      revision: revision)
                    guard !Task.isCancelled, self.detailGeneration == generation,
                          self.revision == revision else { return }
                    // Replacement, not append: the route returns the whole
                    // rolling buffer every time.
                    guard detail.id == id else {
                        residentDetailError = .failed(L("本地服务返回的会话标识不匹配。"))
                        residentDetailStale = true
                        residentPolling = false
                        return
                    }
                    residentDetail = detail
                    if detail.dead, operationPrompt?.operation.target == .resident(id) {
                        cancelOperation()
                    }
                    residentDetailError = nil
                    residentDetailStale = false
                } catch {
                    guard !Task.isCancelled, self.detailGeneration == generation,
                          self.revision == revision else { return }
                    let failure = SessionFailure.classify(error)
                    if residentDetail == nil {
                        residentDetailError = failure
                    } else {
                        // Keep the last good snapshot visible and say it is old.
                        residentDetailStale = true
                        residentDetailError = failure
                    }
                    if failure == .gone || failure == .routeMissing || failure == .notPermitted {
                        if operationPrompt?.operation.target == .resident(id) { cancelOperation() }
                        residentPolling = false
                        break
                    }
                }
                residentPolling = false
                do {
                    try await Task.sleep(for: self.pollInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                residentPolling = true
            }
        }
    }

    /// Stop polling. Called when the detail closes, the section changes, or the
    /// page goes away.
    func closeDetail() {
        if let id = selectedResidentId, operationPrompt?.operation.target == .resident(id) {
            cancelOperation()
        }
        selectedResidentId = nil
        stopDetailPolling()
        residentDetail = nil
        residentDetailError = nil
        residentDetailStale = false
        detailGeneration = UUID()
    }

    private func stopDetailPolling() {
        pollTask?.cancel()
        pollTask = nil
        residentPolling = false
    }

    // MARK: - Creation and command confirmation

    func navigate(to target: SessionNavigation, paletteScope: RemotePaletteScope? = nil) {
        navigation = SessionNavigationRequest(target: target, paletteScope: paletteScope)
    }

    func consumeNavigation(_ request: SessionNavigationRequest) {
        if navigation == request { navigation = nil }
    }

    /// A failed response can hide a successful mutation. Unlocking the target
    /// requires a separate, explicit decision after the user checks the service.
    func acknowledgeUnknown(_ target: SessionOperation.Target) {
        uncertainOperations.remove(target)
        if operationResults[target] == .failure(.resultUnknown) {
            operationResults[target] = nil
        }
    }

    func cancelOperation() {
        previewTask?.cancel()
        previewTask = nil
        operationPrompt = nil
    }

    private func canTarget(_ operation: SessionOperation) -> Bool {
        switch operation {
        case .openPersistent:
            return persistentLoaded && persistentError != .routeMissing
        case .openResident:
            return residentLoaded && residentError != .routeMissing
        case .writePersistent(let session, _):
            return selectedSessionId == session.id && writeEnabled == session.id
                && persistent.contains(session)
        case .execResident(let session, _):
            return selectedResidentId == session.id && residentDetail?.id == session.id
                && residentDetail?.host == session.host && residentDetail?.dead == false
                && !residentDetailStale && resident.contains { $0.id == session.id && !$0.dead }
        }
    }

    @discardableResult
    func prepare(_ operation: SessionOperation, expectedRoute: RemoteEditorRoutePayload? = nil) -> Bool {
        guard let daemon, let revision, !busy, reading == nil, readPrompt == nil,
              operationPrompt == nil, canTarget(operation),
              !uncertainOperations.contains(operation.target),
              !unsupportedRoutes.contains(operation.target.route) else { return false }
        var prompt = SessionOperationPrompt(operation: operation, revision: revision, expectedRoute: expectedRoute)
        if case .openPersistent = operation, daemon.remoteWorkflow != nil, expectedRoute == nil {
            prompt.failure = .failed(L("主机连接配置已变化，请重新选择目标。"))
            prompt.checking = false
            operationPrompt = prompt
            return true
        }
        if let failure = operation.validationFailure {
            prompt.failure = failure
            prompt.checking = false
            operationPrompt = prompt
            return true
        }
        operationPrompt = prompt
        let id = prompt.id
        previewTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            var preview: String?
            var failure: SessionFailure?
            do {
                if case .writePersistent = operation {
                    let response = try await daemon.post(
                        ExecPreview.self, "/exec/preview",
                        body: ExecPreviewRequest(host: operation.host, command: operation.command),
                        revision: revision, timeout: 15)
                    if response.overallRisk == "blocked" || response.targets.contains(where: \.blocked) {
                        failure = .failed(L("当前策略阻止此命令。"))
                    }
                    preview = L("命令预览 · 风险：\(response.overallRisk)")
                } else {
                    let response = try await daemon.post(
                        RiskCheckResult.self, "/risk/check",
                        body: RiskCheckRequest(command: operation.command, host: operation.host),
                        revision: revision, timeout: 15)
                    // Opening a PTY is a stable operation name. The daemon
                    // applies its authorization policy at dispatch time.
                    if response.riskLevel == "blocked" { failure = .failed(L("当前策略阻止此命令。")) }
                    preview = L("命令预览 · 风险：\(response.riskLevel)")
                }
            } catch {
                let classified = SessionFailure.operation(error)
                if classified == .routeMissing {
                    preview = L("当前服务没有风险预览接口，提交后仍由服务检查策略和审批。")
                } else if classified == .resultUnknown {
                    failure = .failed(L("无法读取命令预览，请重新检查连接后再预览。"))
                } else {
                    failure = classified
                }
            }
            guard !Task.isCancelled, self?.operationPrompt?.id == id else { return }
            self?.operationPrompt?.preview = preview
            self?.operationPrompt?.failure = failure
            self?.operationPrompt?.checking = false
        }
        return true
    }

    /// Consume the exact prompt once before dispatch. Work continues if the
    /// user leaves the pane and the result stays keyed to its original target.
    @discardableResult
    func confirmOperation(_ id: UUID) -> Bool {
        guard let prompt = operationPrompt, prompt.id == id, !prompt.checking,
              prompt.failure == nil, let daemon, let revision, revision == prompt.revision,
              !busy, reading == nil, canTarget(prompt.operation) else { return false }
        let operation = prompt.operation
        cancelOperation()
        operationResults[operation.target] = nil
        operationInFlight = operation
        Task { [weak self] in
            guard let self, self.revision == revision else { return }
            let response: SessionOperationResponse
            do {
                _ = try await daemon.verifyReviewBinding(revision: revision)
                guard self.revision == revision else { return }
                response = try await self.dispatch(operation, daemon: daemon, revision: revision,
                                                   expectedRoute: prompt.expectedRoute)
            } catch let failure as SessionFailure {
                response = .failure(failure)
            } catch {
                response = .failure(SessionFailure.operation(error))
            }
            guard self.revision == revision else { return }
            operationInFlight = nil
            operationResults[operation.target] = response
            if response == .failure(.resultUnknown) { uncertainOperations.insert(operation.target) }
            if response == .failure(.routeMissing) { unsupportedRoutes.insert(operation.target.route) }
            switch response {
            case .persistentOpened(let session):
                if !persistent.contains(session) { persistent.append(session) }
            case .residentOpened(let shell):
                if !resident.contains(where: { $0.id == shell.id }) {
                    resident.append(.init(id: shell.id, host: shell.host, label: shell.label,
                                          idleSecs: nil, dead: false))
                }
            default:
                break
            }
            if case .execResident(let session, _) = operation, selectedResidentId == session.id {
                openDetail(session.id)
            }
            load()
        }
        return true
    }

    private func dispatch(_ operation: SessionOperation, daemon: Daemon,
                          revision: UUID, expectedRoute: RemoteEditorRoutePayload?) async throws -> SessionOperationResponse {
        let timeout = ExecutionModel.singleRequestTimeout(operation.timeoutSecs)
        switch operation {
        case .openPersistent(let host):
            let reply = try await daemon.post(PersistentSessionOpenReply.self, "/sessions",
                                              body: PersistentSessionOpenBody(host: host, expectedRoute: expectedRoute),
                                              revision: revision, timeout: timeout)
            guard !reply.id.isEmpty else { return .failure(.resultUnknown) }
            return .persistentOpened(.init(id: reply.id, host: host))
        case .openResident(let body):
            let reply = try await daemon.post(ResidentSessionOpenReply.self, "/resident-sessions",
                                              body: body, revision: revision, timeout: timeout)
            guard reply.host == body.host, !reply.id.isEmpty else { return .failure(.resultUnknown) }
            return .residentOpened(reply)
        case .writePersistent(let session, let line):
            try await sendLine(line, id: session.id, daemon: daemon, revision: revision)
            return .inputAccepted
        case .execResident(let session, let body):
            let reply = try await daemon.post(ExecResult.self,
                                              Self.residentSessionPath(session.id) + "/exec",
                                              body: body, revision: revision, timeout: timeout)
            guard reply.host == session.host, reply.command == body.command else {
                return .failure(.resultUnknown)
            }
            return .executed(reply)
        }
    }

    private func sendLine(_ line: String, id: String, daemon: Daemon, revision: UUID) async throws {
        let ack = try await daemon.post(SessionWriteAck.self, Self.sessionPath(id, suffix: "/write"),
                                        body: SessionWriteBody(input: Self.wireInput(for: line), source: "native"),
                                        revision: revision, timeout: ExecutionModel.singleRequestTimeout(nil))
        guard ack.ok else { throw SessionFailure.resultUnknown }
    }

    // MARK: - Close

    /// Close one session, after the caller has confirmed it.
    ///
    /// The id and the instance are re-checked here rather than trusted from the
    /// row that opened the dialog: a same-named session opened later is a
    /// different session.
    func close(persistent id: String, expectedRevision: UUID? = nil) async -> Result<Void, SessionFailure> {
        guard let daemon, let revision, expectedRevision == nil || expectedRevision == revision else { return .failure(.instanceChanged) }
        guard !busy, reading == nil else { return .failure(.failed(L("会话操作仍在处理中。"))) }
        cancelOperation()
        let token = UUID()
        closing = id
        closeToken = token
        defer { if closeToken == token { closing = nil; closeToken = nil } }
        do {
            let reply = try await daemon.mutate(Acknowledgment.self, Self.sessionPath(id),
                                                method: "DELETE", revision: revision)
            guard self.revision == revision else { return .failure(.instanceChanged) }
            guard reply.ok else { return .failure(.resultUnknown) }
            persistent.removeAll { $0.id == id }
            reads[id] = nil
            if writeEnabled == id { clearWriteAuthorization() }
            if readPrompt?.sessionId == id { readPrompt = nil }
            if selectedSessionId == id {
                selectedSessionId = nil
            }
            return .success(())
        } catch {
            return .failure(SessionFailure.classify(error))
        }
    }

    /// A resident close is the daemon's explicit way to interrupt a command
    /// in that shell. Other host mutations and consuming reads stay serialized.
    func mayCloseResident(_ id: String) -> Bool {
        guard closing == nil, reading == nil, writing == nil else { return false }
        return operationInFlight == nil || operationInFlight?.target == .resident(id)
    }

    func close(resident id: String, expectedRevision: UUID? = nil) async -> Result<Void, SessionFailure> {
        guard let daemon, let revision, expectedRevision == nil || expectedRevision == revision else { return .failure(.instanceChanged) }
        guard mayCloseResident(id) else { return .failure(.failed(L("会话操作仍在处理中。"))) }
        cancelOperation()
        let token = UUID()
        closing = id
        closeToken = token
        defer { if closeToken == token { closing = nil; closeToken = nil } }
        do {
            let reply = try await daemon.mutate(ResidentSessionCloseReply.self, Self.residentSessionPath(id),
                                                method: "DELETE", revision: revision,
                                                timeout: ExecutionModel.singleRequestTimeout(nil))
            guard self.revision == revision else { return .failure(.instanceChanged) }
            guard reply.closed, reply.id == id else { return .failure(.resultUnknown) }
            resident.removeAll { $0.id == id }
            if selectedResidentId == id { closeDetail() }
            return .success(())
        } catch {
            return .failure(SessionFailure.operation(error))
        }
    }

    /// Re-read one list after a close, without touching any output.
    func refreshAfterClose() { load() }
}

/// One unconfirmed consuming read, frozen to the session and daemon revision
/// that existed when the user pressed "读取一次".
struct SessionReadPrompt: Equatable, Identifiable, Sendable {
    let sessionId: String
    let host: String
    let revision: UUID
    let token: UInt64

    var id: String { sessionId }
}

/// The outcome of one explicit read.
struct SessionReadResult: Equatable, Sendable {
    let output: String
    let bytes: Int
    let at: Date
    var failure: SessionFailure?
    /// True when the request failed in a way that may still have consumed the
    /// shared buffer. The UI says so instead of pretending nothing happened.
    var consumedUnknown: Bool = false

    var isEmpty: Bool { output.isEmpty }
}
