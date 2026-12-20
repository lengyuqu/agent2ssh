import Foundation
import Observation

/// The daemon's persistent SSH PTY sessions and resident local shells.
///
/// Two object kinds live here and they behave differently in one way that
/// matters more than anything else:
///
/// - `GET /sessions/{id}/read` **consumes** the shared output buffer. Reading is
///   therefore never automatic: no page open, no selection, no timer, no SSE
///   nudge and no retry after a lost reply may call it. Only an explicit
///   "读取一次" does, once per click.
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
    /// The session whose write permission is on. Cleared whenever the selection
    /// or the daemon instance changes.
    private(set) var writeEnabled: String?

    // MARK: Resident shells

    private(set) var resident: [ResidentSessionSummary] = []
    private(set) var residentLoaded = false
    private(set) var residentLoading = false
    private(set) var residentError: SessionFailure?
    /// The resident detail currently on screen, if any. Polling follows this.
    private(set) var residentDetail: ResidentSessionDetail?
    private(set) var residentDetailError: SessionFailure?
    /// True while a detail poll is in flight, so only one request is outstanding.
    private(set) var residentPolling = false
    /// Set when a detail request failed for a reason worth showing next to the
    /// output rather than replacing it.
    private(set) var residentDetailStale = false

    // MARK: Shared

    private(set) var closing: String?
    private(set) var busy = false
    /// The identity of one read, so a late reply for an older read cannot land
    /// under a session the user has since moved to.
    @ObservationIgnored private var readGeneration = UUID()
    @ObservationIgnored private var detailGeneration = UUID()
    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var listTask: Task<Void, Never>?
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
        resident = []
        residentLoaded = false
        residentLoading = false
        residentError = nil
        residentDetail = nil
        residentDetailError = nil
        residentDetailStale = false
        closing = nil
        busy = false
        readGeneration = UUID()
        detailGeneration = UUID()
    }

    // MARK: - Lists

    /// Loads both lists. Never reads output.
    func load() {
        guard let daemon, let revision else { return }
        listTask?.cancel()
        persistentLoading = true
        residentLoading = true
        listTask = Task { [weak self] in
            guard let self else { return }
            do {
                let sessions = try await daemon.get([PersistentSession].self, "/sessions",
                                                    revision: revision)
                guard !Task.isCancelled, self.revision == revision else { return }
                persistent = sessions
                persistentLoaded = true
                persistentError = nil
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

    // MARK: - The consuming read

    /// Read the buffer once. This is the only path to `GET /sessions/{id}/read`.
    ///
    /// Called only from an explicit user action. Nothing in this class schedules
    /// it: not `load`, not a selection change, not a timer, not an event.
    func readOnce(_ id: String) {
        guard let daemon, let revision, reading == nil else { return }
        let generation = UUID()
        readGeneration = generation
        reading = id
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await daemon.get(SessionRead.self,
                                                  "/sessions/\(id)/read",
                                                  revision: revision)
                guard self.readGeneration == generation, self.revision == revision else { return }
                reads[id] = SessionReadResult(output: result.output,
                                              bytes: result.output.utf8.count,
                                              at: Date())
                reading = nil
            } catch {
                guard self.readGeneration == generation, self.revision == revision else { return }
                let failure = SessionFailure.classify(error)
                if failure == .instanceChanged {
                    // The daemon changed: the buffer this read would have
                    // consumed belongs to an instance that is gone.
                    reads[id] = SessionReadResult(output: "", bytes: 0, at: Date(),
                                                  failure: failure, consumedUnknown: false)
                } else if failure == .gone || failure == .routeMissing {
                    reads[id] = SessionReadResult(output: "", bytes: 0, at: Date(),
                                                  failure: failure, consumedUnknown: false)
                } else {
                    // A transport failure may still have consumed the buffer.
                    // Saying so is the honest answer; retrying would consume
                    // again, so the user decides.
                    reads[id] = SessionReadResult(output: "", bytes: 0, at: Date(),
                                                  failure: failure, consumedUnknown: true)
                }
                reading = nil
            }
        }
    }

    // MARK: - Write

    /// Turn write permission on for exactly one session.
    ///
    /// Off by default and per-session on purpose: a write lands in a shell other
    /// clients may be sharing, so the permission is a decision about one target,
    /// not a mode.
    func enableWrite(_ id: String) { writeEnabled = id }
    func disableWrite() { writeEnabled = nil }

    /// Submit one line to a session.
    ///
    /// The daemon appends the line ending itself; this method never does. It
    /// also rejects anything that is not a single line, because a newline here
    /// would be a second command the user did not confirm.
    func write(_ id: String, line: String) async -> Result<Void, SessionFailure> {
        // Permission first: if this session is not the one the user authorized,
        // the answer is "not permitted" regardless of the connection state.
        guard writeEnabled == id else { return .failure(.notPermitted) }
        guard let daemon, let revision else { return .failure(.instanceChanged) }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .failure(.failed("请输入一行命令。")) }
        guard !line.contains("\n"), !line.contains("\r") else {
            return .failure(.failed("一次只能提交一行，不能包含换行。"))
        }
        guard !line.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else {
            return .failure(.failed("命令不能包含控制字符。"))
        }
        do {
            let ack = try await daemon.post(SessionWriteAck.self,
                                            "/sessions/\(id)/write",
                                            body: SessionWriteBody(input: line),
                                            revision: revision)
            guard ack.ok else {
                return .failure(.failed("本地服务未确认写入。"))
            }
            return .success(())
        } catch {
            return .failure(SessionFailure.classify(error))
        }
    }

    // MARK: - Resident detail (non-consuming)

    /// Show one resident session's detail and start a controlled poll.
    ///
    /// Safe to poll because this route consumes nothing, but the value it returns
    /// is a snapshot: `residentDetail` is **replaced**, never appended.
    func openDetail(_ id: String) {
        guard let daemon, let revision else { return }
        stopDetailPolling()
        let generation = UUID()
        detailGeneration = generation
        residentDetail = nil
        residentDetailError = nil
        residentDetailStale = false
        residentPolling = true

        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let detail = try await daemon.get(ResidentSessionDetail.self,
                                                      "/resident-sessions/\(id)",
                                                      revision: revision)
                    guard !Task.isCancelled, self.detailGeneration == generation,
                          self.revision == revision else { return }
                    // Replacement, not append: the route returns the whole
                    // rolling buffer every time.
                    residentDetail = detail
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
                    if failure == .gone || failure == .routeMissing { break }
                }
                residentPolling = false
                do {
                    try await Task.sleep(for: self.pollInterval)
                } catch {
                    return
                }
                residentPolling = true
            }
        }
    }

    /// Stop polling. Called when the detail closes, the section changes, or the
    /// page goes away.
    func closeDetail() {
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

    // MARK: - Close

    /// Close one session, after the caller has confirmed it.
    ///
    /// The id and the instance are re-checked here rather than trusted from the
    /// row that opened the dialog: a same-named session opened later is a
    /// different session.
    func close(persistent id: String) async -> Result<Void, SessionFailure> {
        guard let daemon, let revision else { return .failure(.instanceChanged) }
        closing = id
        defer { closing = nil }
        do {
            _ = try await daemon.mutate(Acknowledgment.self, "/sessions/\(id)",
                                        method: "DELETE", revision: revision)
            guard self.revision == revision else { return .failure(.instanceChanged) }
            persistent.removeAll { $0.id == id }
            reads[id] = nil
            if writeEnabled == id { writeEnabled = nil }
            if residentDetail?.id == id { closeDetail() }
            return .success(())
        } catch {
            return .failure(SessionFailure.classify(error))
        }
    }

    func close(resident id: String) async -> Result<Void, SessionFailure> {
        guard let daemon, let revision else { return .failure(.instanceChanged) }
        closing = id
        defer { closing = nil }
        do {
            _ = try await daemon.mutate(Acknowledgment.self, "/resident-sessions/\(id)",
                                        method: "DELETE", revision: revision)
            guard self.revision == revision else { return .failure(.instanceChanged) }
            resident.removeAll { $0.id == id }
            if residentDetail?.id == id { closeDetail() }
            return .success(())
        } catch {
            return .failure(SessionFailure.classify(error))
        }
    }

    /// Re-read one list after a close, without touching any output.
    func refreshAfterClose() { load() }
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
