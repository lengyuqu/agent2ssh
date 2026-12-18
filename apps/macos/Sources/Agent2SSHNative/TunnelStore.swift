import Foundation
import Observation

/// The tunnel list, its live statistics and every mutation, as one place.
///
/// Three rules shape this type:
///
/// 1. **Statistics join by id.** `GET /forwards/stats` comes back in whatever
///    order the daemon's map yields, so the merge is keyed on `id` and a rule
///    with no entry keeps `nil` statistics rather than a fabricated zero.
/// 2. **A missing capability is not zero traffic.** When `forwards.stats` is
///    absent the rows report "unknown" and the UI says why; nothing is invented.
/// 3. **Editing has no atomic replace.** The daemon offers create/delete only,
///    so an edit is delete-then-create, and a failure between the two is
///    reported as what it is — the port may be unbound — with a re-read of the
///    real state rather than an assumed outcome.
@MainActor @Observable
final class TunnelStore {
    private(set) var rules: [ForwardRule] = []
    private(set) var stats: [UUID: ForwardStats] = [:]
    private(set) var capability: TunnelCapability = .unsupported
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var polling = false
    private(set) var error: String?
    /// A mutation's reply was lost, so the list may be stale. The UI offers a
    /// re-read instead of guessing.
    private(set) var uncertain = false
    /// Rules whose last start/stop/create failed, with the reason, so a row can
    /// explain itself instead of just flipping back.
    private(set) var failures: [UUID: String] = [:]
    /// Set while a rule is mid-mutation, so its buttons disable individually.
    private(set) var busy: Set<UUID> = []
    private(set) var creating = false
    private(set) var deleting: Set<UUID> = []

    /// True once the daemon has answered `/forwards` at least once, which is
    /// what tells "no tunnels" apart from "not read yet".
    var hasRules: Bool { !rules.isEmpty }

    var tunnels: [Tunnel] {
        rules.map { rule in
            Tunnel(rule: rule,
                   stats: capability == .live ? stats[rule.id] : nil,
                   statsAvailable: capability == .live)
        }
    }

    /// Rules grouped for the list: failures and live tunnels first, stopped
    /// last, so the ones needing attention are at the top. Stable within a
    /// group by host and port.
    var sorted: [Tunnel] {
        tunnels.sorted { left, right in
            let lhs = rank(left), rhs = rank(right)
            if lhs != rhs { return lhs < rhs }
            if left.rule.host != right.rule.host {
                return left.rule.host.localizedStandardCompare(right.rule.host) == .orderedAscending
            }
            return left.rule.bindPort < right.rule.bindPort
        }
    }

    private func rank(_ tunnel: Tunnel) -> Int {
        if tunnel.stats?.state.isFailure == true || failures[tunnel.id] != nil { return 0 }
        if tunnel.listeningPort != nil { return 1 }
        if tunnel.stats?.state == .starting { return 2 }
        if tunnel.stats == nil { return 3 }
        return 4
    }

    var runningCount: Int { tunnels.filter { $0.listeningPort != nil }.count }
    var totalConnections: Int { tunnels.compactMap(\.connections).reduce(0, +) }
    /// Both directions, and only from rules whose statistics are actually
    /// known: a rule on a daemon without `forwards.stats` contributes nothing
    /// rather than a zero that would look like measured silence.
    var totalBytes: Int64 {
        tunnels.reduce(into: Int64(0)) { total, tunnel in
            total += (tunnel.bytesTx ?? 0) + (tunnel.bytesRx ?? 0)
        }
    }

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// `revision` is `nil` for a daemon whose `/health` predates instance
    /// binding: its tunnel routes still work, and `Daemon.get` accepts a nil
    /// revision (it then uses whatever the credentials report, which is also
    /// nil, and skips the guard rather than failing every request).
    func bind(_ daemon: Daemon, revision: UUID?, capabilities: Set<String>) {
        if self.revision != revision, self.revision != nil {
            // A different daemon instance: its rules and counters are not ours.
            rules = []
            stats = [:]
            loaded = false
            uncertain = false
            failures = [:]
        }
        self.daemon = daemon
        self.revision = revision
        capability = capabilities.contains("forwards.stats") ? .live : .withoutStats
    }

    func reset() {
        readTask?.cancel(); readTask = nil
        pollTask?.cancel(); pollTask = nil
        daemon = nil
        revision = nil
        rules = []
        stats = [:]
        loaded = false
        loading = false
        polling = false
        error = nil
        uncertain = false
        failures = [:]
        busy = []
        deleting = []
        creating = false
        capability = .unsupported
    }

    /// Seeds the store without a daemon, for tests that assert the join and the
    /// capability rules. Never used by a live client: once `bind` has run, the
    /// daemon is the only source of truth.
    func seedForTest(rules: [ForwardRule], capability: TunnelCapability,
                     stats: [ForwardStats]) {
        guard daemon == nil else { return }
        self.rules = rules
        self.capability = capability
        let known = Set(rules.map(\.id))
        self.stats = Dictionary(uniqueKeysWithValues:
            stats.filter { known.contains($0.id) }.map { ($0.id, $0) })
        loaded = true
    }

    // MARK: Reading

    /// Reads the rules, then the statistics when the daemon offers them.
    ///
    /// The rules read decides whether the routes exist at all: a 404 there means
    /// this daemon predates the tunnel API, which is a different situation from
    /// an empty list.
    func reload() {
        guard let daemon, let revision else { return }
        loading = true
        error = nil
        readTask?.cancel()
        readTask = Task { [weak self] in
            do {
                let list = try await daemon.get([ForwardRule].self, "/forwards", revision: revision)
                guard let self, !Task.isCancelled else { return }
                rules = list
                loaded = true
                capability = capability == .unsupported ? .withoutStats : capability
                await readStats(daemon: daemon, revision: revision)
                loading = false
                uncertain = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                let failure = error as? DaemonError
                if failure?.status == 404 {
                    capability = .unsupported
                    rules = []
                    stats = [:]
                }
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    /// Reads only the statistics. Called by the poll timer and after every
    /// mutation, so a row's counters are never the client's own arithmetic.
    func refreshStats() {
        guard let daemon, let revision, capability == .live, loaded else { return }
        polling = true
        readTask?.cancel()
        readTask = Task { [weak self] in
            await self?.readStats(daemon: daemon, revision: revision)
            self?.polling = false
        }
    }

    private func readStats(daemon: Daemon, revision: UUID) async {
        guard capability == .live else { return }
        do {
            let list = try await daemon.get([ForwardStats].self, "/forwards/stats", revision: revision)
            guard !Task.isCancelled else { return }
            // Join by id. An entry for a rule that is no longer listed is
            // dropped, not shown as a ghost tunnel.
            let known = Set(rules.map(\.id))
            stats = Dictionary(uniqueKeysWithValues: list.filter { known.contains($0.id) }
                .map { ($0.id, $0) })
            // Clear the stale failure note for rules that now report healthy.
            for (id, entry) in stats where entry.state.isLive {
                failures.removeValue(forKey: id)
            }
        } catch let error as DaemonError where error.status == 404 {
            // The daemon lost the route between reads: degrade instead of
            // showing the last counters as if they were current.
            capability = .withoutStats
            stats = [:]
        } catch {
            // A statistics read failure must not blank the rule list.
            self.error = error.localizedDescription
        }
    }

    /// Starts the background poll the view runs while the tunnels section is
    /// visible. Statistics are read-only and cheap; the interval keeps them
    /// fresh without a request per frame.
    func startPolling(interval: Duration = .seconds(2)) {
        guard capability == .live else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled, capability == .live else { return }
                refreshStats()
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: Writing

    /// Creates a tunnel. `via` travels in the query string only — the daemon
    /// ignores it in the body — and is percent-encoded by `URLQueryItem`.
    func create(_ request: ForwardAddRequest, via: String?,
                completion: (@MainActor (Result<ForwardRule, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: "本地服务不可用，无法创建隧道。")))
            return
        }
        if let invalid = TunnelDraft.validate(request) {
            completion?(.failure(DaemonError(message: invalid)))
            return
        }
        creating = true
        error = nil
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.creating = false }
            do {
                let rule = try await daemon.post(ForwardRule.self, "/forwards", body: request,
                                                 query: via.map { [URLQueryItem(name: "via", value: $0)] } ?? [],
                                                 revision: revision, timeout: 30)
                guard let self else { return }
                rules.removeAll { $0.id == rule.id }
                rules.append(rule)
                completion?(.success(rule))
                reload()
            } catch {
                guard let self else { return }
                let failure = error as? DaemonError
                self.error = error.localizedDescription
                // A create whose reply was lost may well have landed: re-read
                // and say so rather than inviting a duplicate.
                if failure?.kind == .resultUnknown {
                    uncertain = true
                    reload()
                }
                completion?(.failure(error))
            }
        }
    }

    func setRunning(_ id: UUID, _ running: Bool,
                    completion: (@MainActor (Result<Void, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: "本地服务不可用。")))
            return
        }
        busy.insert(id)
        failures.removeValue(forKey: id)
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.busy.remove(id) }
            do {
                _ = try await daemon.post(Acknowledgment.self, "/forwards/\(id.uuidString)/\(running ? "start" : "stop")",
                                          revision: revision, timeout: 30)
                guard let self else { return }
                // Read back rather than assume: the state machine has
                // `starting`/`stopping_error`, and only the daemon knows where
                // it settled.
                await readStats(daemon: daemon, revision: revision)
                completion?(.success(()))
            } catch {
                guard let self else { return }
                failures[id] = error.localizedDescription
                self.error = error.localizedDescription
                if (error as? DaemonError)?.kind == .resultUnknown { uncertain = true }
                await readStats(daemon: daemon, revision: revision)
                completion?(.failure(error))
            }
        }
    }

    func delete(_ id: UUID, completion: (@MainActor (Result<Void, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: "本地服务不可用。")))
            return
        }
        deleting.insert(id)
        failures.removeValue(forKey: id)
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.deleting.remove(id) }
            do {
                _ = try await daemon.mutate(Acknowledgment.self, "/forwards/\(id.uuidString)",
                                           method: "DELETE", revision: revision, timeout: 30)
                guard let self else { return }
                rules.removeAll { $0.id == id }
                stats.removeValue(forKey: id)
                completion?(.success(()))
                reload()
            } catch {
                guard let self else { return }
                self.error = error.localizedDescription
                if (error as? DaemonError)?.kind == .resultUnknown {
                    uncertain = true
                    reload()
                }
                completion?(.failure(error))
            }
        }
    }

    /// Editing a rule. There is no atomic replace in the contract, so this is a
    /// delete followed by a create.
    ///
    /// The two steps are not rolled back automatically, and pretending otherwise
    /// would be the dangerous lie: if the create fails, the old rule is already
    /// gone and the port is unbound. What this does instead is report exactly
    /// which step failed and re-read the daemon's real state, so the UI can say
    /// "the old rule was removed and the replacement did not start" rather than
    /// leaving the user to discover it.
    func replace(_ id: UUID, with request: ForwardAddRequest, via: String?,
                 completion: (@MainActor (Result<ForwardRule, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: "本地服务不可用。")))
            return
        }
        if let invalid = TunnelDraft.validate(request) {
            completion?(.failure(DaemonError(message: invalid)))
            return
        }
        busy.insert(id)
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.busy.remove(id) }
            do {
                _ = try await daemon.mutate(Acknowledgment.self, "/forwards/\(id.uuidString)",
                                           method: "DELETE", revision: revision, timeout: 30)
            } catch {
                guard let self else { return }
                // The old rule is still there (or its removal is unconfirmed):
                // stop here and let the list say which.
                self.error = "删除旧规则失败，原规则保留：\(error.localizedDescription)"
                if (error as? DaemonError)?.kind == .resultUnknown { uncertain = true }
                reload()
                completion?(.failure(error))
                return
            }
            do {
                let rule = try await daemon.post(ForwardRule.self, "/forwards", body: request,
                                                 query: via.map { [URLQueryItem(name: "via", value: $0)] } ?? [],
                                                 revision: revision, timeout: 30)
                guard let self else { return }
                rules.removeAll { $0.id == id || $0.id == rule.id }
                rules.append(rule)
                completion?(.success(rule))
                reload()
            } catch {
                guard let self else { return }
                // Old rule gone, new one not created: the port is unbound now.
                self.error = "旧规则已删除，但新规则未建立，该端口当前没有隧道：\(error.localizedDescription)"
                self.failures[id] = "替换未完成：新规则未建立"
                if (error as? DaemonError)?.kind == .resultUnknown { uncertain = true }
                reload()
                completion?(.failure(error))
            }
        }
    }
}
