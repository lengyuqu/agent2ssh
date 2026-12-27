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
    @ObservationIgnored var onConfigurationChanged: (@MainActor (UUID) -> Void)?

    private(set) var rules: [ForwardRule] = [] {
        didSet {
            if let hostFilter, !rules.contains(where: { $0.host == hostFilter }) {
                self.hostFilter = nil
            }
        }
    }
    /// View preference for this Workspace. It survives navigating to a host and
    /// returning to tunnels, and is discarded when this rule list loses the alias.
    private(set) var hostFilter: String?

    func filterHosts(to alias: String?) {
        hostFilter = alias.flatMap { alias in rules.contains { $0.host == alias } ? alias : nil }
    }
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
    /// True while an edit is running. Edits are serialized through this flag so
    /// a second click cannot start a second sequence against the same rule —
    /// the "replace" button lives in a sheet that can be submitted twice.
    private(set) var editing = false
    /// The outcome of the last edit, when it did not simply succeed. Kept so the
    /// page can show the real state after the editor has closed.
    private(set) var lastEditReport: TunnelEditReport?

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
                return TunnelListScope.hostPrecedes(left.rule.host, right.rule.host)
            }
            if left.rule.bindPort != right.rule.bindPort { return left.rule.bindPort < right.rule.bindPort }
            return left.id.uuidString < right.id.uuidString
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
        editing = false
        lastEditReport = nil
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

    func invalidateSnapshot() {
        readTask?.cancel()
        readTask = nil
        stopPolling()
        rules = []
        stats = [:]
        loaded = false
        loading = false
        polling = false
        error = nil
    }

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
        polling = false
        readTask = Task { [weak self] in
            do {
                let list = try await daemon.get([ForwardRule].self, "/forwards", revision: revision)
                guard let self, !Task.isCancelled else { return }
                rules = list
                loaded = true
                capability = capability == .unsupported ? .withoutStats : capability
                await readStats(daemon: daemon, revision: revision)
                guard !Task.isCancelled else { return }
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
        guard let daemon, let revision, capability == .live, loaded, !loading, !polling else { return }
        polling = true
        readTask?.cancel()
        readTask = Task { [weak self] in
            await self?.readStats(daemon: daemon, revision: revision)
            if !Task.isCancelled { self?.polling = false }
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
            guard !Task.isCancelled else { return }
            // The daemon lost the route between reads: degrade instead of
            // showing the last counters as if they were current.
            capability = .withoutStats
            stats = [:]
        } catch {
            guard !Task.isCancelled else { return }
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

    func rulesForBatch(revision expected: UUID) async throws -> [ForwardRule] {
        guard let daemon, revision == expected else {
            throw DaemonError(message: L("服务或主机已变化。请重新打开批量编辑器。"))
        }
        return try await daemon.get([ForwardRule].self, "/forwards", revision: expected)
    }

    func createForBatch(_ request: ForwardAddRequest, via: String?, revision expected: UUID) async throws -> ForwardRule {
        guard let daemon, revision == expected else {
            throw DaemonError(message: L("服务或主机已变化。请重新打开批量编辑器。"))
        }
        // Leave time for the default five-minute manual approval and SSH
        // establishment before classifying the write as uncertain.
        let rule = try await Self.sendCreate(request, via: via, daemon: daemon, revision: expected, timeout: 420)
        if revision == expected { onConfigurationChanged?(expected) }
        return rule
    }

    private static func sendCreate(_ request: ForwardAddRequest, via: String?,
                                   daemon: Daemon, revision: UUID, timeout: TimeInterval = 30) async throws -> ForwardRule {
        try await daemon.post(ForwardRule.self, "/forwards", body: request,
                              query: via.map { [URLQueryItem(name: "via", value: $0)] } ?? [],
                              revision: revision, timeout: timeout)
    }

    /// Creates a tunnel. `via` travels in the query string only — the daemon
    /// ignores it in the body — and is percent-encoded by `URLQueryItem`.
    func create(_ request: ForwardAddRequest, via: String?,
                completion: (@MainActor (Result<ForwardRule, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: L("本地服务不可用，无法创建隧道。"))))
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
                let rule = try await Self.sendCreate(request, via: via, daemon: daemon, revision: revision)
                guard let self else { return }
                rules.removeAll { $0.id == rule.id }
                rules.append(rule)
                if self.revision == revision { onConfigurationChanged?(revision) }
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
            completion?(.failure(DaemonError(message: L("本地服务不可用。"))))
            return
        }
        busy.insert(id)
        failures.removeValue(forKey: id)
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.busy.remove(id) }
            do {
                let acknowledgment = try await daemon.post(Acknowledgment.self, "/forwards/\(id.uuidString)/\(running ? "start" : "stop")",
                                                           revision: revision, timeout: 30)
                guard let self else { return }
                if acknowledgment.ok && self.revision == revision { onConfigurationChanged?(revision) }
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
            completion?(.failure(DaemonError(message: L("本地服务不可用。"))))
            return
        }
        deleting.insert(id)
        failures.removeValue(forKey: id)
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer { self?.deleting.remove(id) }
            do {
                let acknowledgment = try await daemon.mutate(Acknowledgment.self, "/forwards/\(id.uuidString)",
                                                             method: "DELETE", revision: revision, timeout: 30)
                guard let self else { return }
                if acknowledgment.ok && self.revision == revision { onConfigurationChanged?(revision) }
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

    /// Editing a rule.
    ///
    /// The daemon has no atomic replace, so an edit is a short sequence of
    /// ordinary calls — and the order is chosen so that the rule the user
    /// already had survives a failure. There are three shapes:
    ///
    /// - The replacement does not need the port the original is holding: create
    ///   it, confirm it is really listening, *then* remove the original. A
    ///   failed create changes nothing.
    /// - The replacement does need that port: stop the original first (a stop
    ///   keeps the rule, so it can be started again), create, and start the
    ///   original back up if the create cannot be completed.
    /// - The original was stopped: nothing contends, but the replacement is
    ///   stopped again before the original is removed, so an edit never turns a
    ///   stopped tunnel into a running one.
    ///
    /// A reply that is lost is never treated as a failure *or* as a success:
    /// the list and statistics are re-read and the outcome is taken from what
    /// the daemon says. A create whose reply was lost is claimed only when
    /// exactly one rule matches the request and did not exist before — the
    /// daemon's instance revision and the rule ids are the ownership proof, not
    /// a name.
    ///
    /// `.failure` means nothing was sent (no daemon, invalid input, an edit
    /// already running). Everything after the first request comes back as a
    /// report, because the truth is "what the daemon now has", not "which call
    /// threw".
    func replace(_ id: UUID, with request: ForwardAddRequest, via: String?,
                 completion: (@MainActor (Result<TunnelEditReport, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: L("本地服务不可用。"))))
            return
        }
        if let invalid = TunnelDraft.validate(request) {
            completion?(.failure(DaemonError(message: invalid)))
            return
        }
        // One edit at a time. The sheet's button can be submitted twice (a
        // double click, a stale dialog), and a second sequence against the same
        // rule would create a duplicate.
        guard !editing else { return }
        editing = true
        busy.insert(id)
        failures.removeValue(forKey: id)
        lastEditReport = nil
        error = nil
        readTask?.cancel()
        readTask = Task { [weak self] in
            defer {
                self?.editing = false
                self?.busy.remove(id)
            }
            guard let self else { return }
            let report = await self.runReplace(id: id, request: request, via: via,
                                               daemon: daemon, revision: revision)
            guard !Task.isCancelled else { return }
            self.lastEditReport = report
            if !report.succeeded {
                self.error = report.summary
                if report.uncertain { self.uncertain = true }
            }
            await self.finishEdit(report, daemon: daemon, revision: revision)
            if report.succeeded && self.revision == revision { onConfigurationChanged?(revision) }
            completion?(.success(report))
        }
    }

    /// What `GET /forwards` and `GET /forwards/stats` say right now.
    private struct LiveSnapshot {
        let rules: [ForwardRule]
        let stats: [UUID: ForwardStats]
        let statsAvailable: Bool
    }

    private func readSnapshot(_ daemon: Daemon, revision: UUID) async throws -> LiveSnapshot {
        let list = try await daemon.get([ForwardRule].self, "/forwards", revision: revision)
        guard capability == .live else {
            return LiveSnapshot(rules: list, stats: [:], statsAvailable: false)
        }
        do {
            let read = try await daemon.get([ForwardStats].self, "/forwards/stats", revision: revision)
            let known = Set(list.map(\.id))
            let joined = read.filter { known.contains($0.id) }
            return LiveSnapshot(rules: list,
                                stats: Dictionary(uniqueKeysWithValues: joined.map { ($0.id, $0) }),
                                statsAvailable: true)
        } catch {
            try Task.checkCancellation()
            // A statistics read that fails leaves the live state unknown, which
            // the planner handles by stopping first rather than guessing.
            return LiveSnapshot(rules: list, stats: [:], statsAvailable: false)
        }
    }

    private func apply(_ snapshot: LiveSnapshot) {
        rules = snapshot.rules
        stats = snapshot.stats
        loaded = true
        if snapshot.statsAvailable { capability = .live }
    }

    /// How one call ended. The distinction that matters is `unknown`: a lost
    /// reply says nothing about whether the daemon did the work.
    private enum StepResult {
        case ok
        case refused(any Error)
        case unknown(any Error)
    }

    private func classify(_ error: any Error) -> StepResult {
        (error as? DaemonError)?.kind == .resultUnknown ? .unknown(error) : .refused(error)
    }

    private func runReplace(id: UUID, request: ForwardAddRequest, via: String?,
                            daemon: Daemon, revision: UUID) async -> TunnelEditReport {
        let cached = rules.first { $0.id == id }
        let knownBefore = Set(rules.map(\.id))
        let synthesized = ForwardRule(id: id, host: request.host, direction: request.direction,
                                      bindPort: request.bindPort, targetHost: request.targetHost,
                                      targetPort: request.targetPort, name: nil, groupId: nil, via: via)

        // 1. The plan comes from a fresh read, not from the row on screen: the
        //    row may be a poll behind, and a stale "listening" is exactly what
        //    would make the create collide with the original's port.
        let before: LiveSnapshot
        do {
            before = try await readSnapshot(daemon, revision: revision)
        } catch {
            return TunnelEditReport(outcome: .unresolved, original: cached ?? synthesized,
                                    originalWasRunning: nil, replacement: nil,
                                    replacementListening: nil, replacementPort: nil,
                                    failedStep: .readingState, reason: error.localizedDescription,
                                    uncertain: true, keptStopped: false, restoredOriginal: false,
                                    stoppedOriginal: false, originalStillListed: nil)
        }
        guard revision == self.revision else {
            return TunnelEditReport(outcome: .unresolved, original: cached ?? synthesized,
                                    originalWasRunning: nil, replacement: nil,
                                    replacementListening: nil, replacementPort: nil,
                                    failedStep: .readingState, reason: L("daemon 实例已变化，请刷新。"),
                                    uncertain: true, keptStopped: false, restoredOriginal: false,
                                    stoppedOriginal: false, originalStillListed: nil)
        }
        apply(before)

        guard let original = before.rules.first(where: { $0.id == id }) else {
            return TunnelEditReport(outcome: .originalMissing, original: cached ?? synthesized,
                                    originalWasRunning: nil, replacement: nil,
                                    replacementListening: nil, replacementPort: nil,
                                    failedStep: nil, reason: nil, uncertain: false,
                                    keptStopped: false, restoredOriginal: false,
                                    stoppedOriginal: false, originalStillListed: false)
        }

        let state = before.stats[id]
        let stateKnown = before.statsAvailable && state != nil
        let wasRunning: Bool? = stateKnown ? (state?.state.isLive ?? false) : nil
        let plan = TunnelEditPlanner.plan(original: original, listeningPort: state?.listeningPort,
                                          stateKnown: stateKnown, request: request)

        // Set once the original has actually been stopped, so the report can
        // tell "could not restart it" apart from "never had to stop it".
        var stoppedOriginal = false
        func make(_ outcome: TunnelEditReport.Outcome, replacement: ForwardRule? = nil,
                  listening: Bool? = nil, port: Int? = nil, step: TunnelEditStep? = nil,
                  reason: String? = nil, uncertain: Bool = false, keptStopped: Bool = false,
                  restored: Bool = false, stillListed: Bool? = nil) -> TunnelEditReport {
            TunnelEditReport(outcome: outcome, original: original, originalWasRunning: wasRunning,
                             replacement: replacement, replacementListening: listening,
                             replacementPort: port, failedStep: step, reason: reason,
                             uncertain: uncertain, keptStopped: keptStopped,
                             restoredOriginal: restored, stoppedOriginal: stoppedOriginal,
                             originalStillListed: stillListed)
        }

        func stopped(_ rule: ForwardRule, in snapshot: LiveSnapshot?) -> Bool? {
            guard let snapshot, snapshot.statsAvailable else { return nil }
            guard let entry = snapshot.stats[rule.id] else { return nil }
            return !entry.listening && entry.state != .starting
        }

        // 2. Stop the original when the replacement needs its port.
        if plan == .stopCreateRemove {
            let stop: StepResult
            do {
                _ = try await daemon.post(Acknowledgment.self, "/forwards/\(id.uuidString)/stop",
                                          revision: revision, timeout: 30)
                stop = .ok
            } catch {
                stop = classify(error)
            }
            if case .refused(let failure) = stop {
                return make(.originalKept, step: .stoppingOriginal,
                            reason: failure.localizedDescription)
            }
            // The stop call returned (or was unconfirmed but the daemon now
            // reports it stopped), so any later failure may need a restart.
            stoppedOriginal = true
            if case .unknown(let failure) = stop, stateKnown {
                // The stop may have landed. Only continue when the daemon
                // confirms it; a rule still holding the port would make the
                // create fail for a reason the report would misattribute.
                let after = try? await readSnapshot(daemon, revision: revision)
                if let after { apply(after) }
                if stopped(original, in: after) != true {
                    return make(.originalKept, step: .stoppingOriginal,
                                reason: L("停止原规则的结果未知：\(failure.localizedDescription)"),
                                uncertain: true,
                                stillListed: after.map { snapshot in
                                    snapshot.rules.contains { $0.id == id }
                                })
                }
            }
        }

        // 3. Create the replacement.
        var created: ForwardRule?
        do {
            created = try await daemon.post(ForwardRule.self, "/forwards", body: request,
                                            query: via.map { [URLQueryItem(name: "via", value: $0)] } ?? [],
                                            revision: revision, timeout: 30)
        } catch {
            switch classify(error) {
            case .refused(let failure):
                // A definite refusal means nothing was created. The original is
                // stopped if the plan stopped it, so it is started again.
                let restored = await restore(original, plan: plan, wasRunning: wasRunning,
                                             daemon: daemon, revision: revision)
                let after = try? await readSnapshot(daemon, revision: revision)
                if let after { apply(after) }
                return make(.originalKept, step: .creatingReplacement,
                            reason: failure.localizedDescription,
                            restored: restored,
                            stillListed: after.map { snapshot in
                                snapshot.rules.contains { $0.id == id }
                            })
            case .unknown(let failure):
                // The create may have landed. Claim it only when the daemon
                // shows exactly one matching rule that did not exist before.
                guard let after = try? await readSnapshot(daemon, revision: revision) else {
                    return make(.unresolved, step: .creatingReplacement,
                                reason: L("创建结果未知，且无法重新读取规则列表：\(failure.localizedDescription)"),
                                uncertain: true)
                }
                apply(after)
                let claims = TunnelEditPlanner.claim(request, via: via, rules: after.rules,
                                                     excluding: knownBefore)
                if claims.count == 1 {
                    created = claims[0]
                    break
                }
                if claims.isEmpty {
                    // Not created, but not confirmed either. Do not retry and do
                    // not start the original: a retry could create a duplicate
                    // and the original may already be the only working rule.
                    return make(.unresolved, step: .creatingReplacement,
                                reason: L("创建请求的回复丢失，重新读取后未见新规则，也未确认原规则状态。请核对后再操作：\(failure.localizedDescription)"),
                                uncertain: true,
                                stillListed: after.rules.contains { $0.id == id })
                }
                return make(.unresolved, step: .creatingReplacement,
                            reason: L("创建请求的回复丢失，重新读取后有 \(claims.count) 条规则符合请求，无法确定归属。请核对后再操作。"),
                            uncertain: true,
                            stillListed: after.rules.contains { $0.id == id })
            case .ok:
                break
            }
        }
        guard let replacement = created else {
            return make(.unresolved, step: .creatingReplacement, reason: L("创建未返回规则。"),
                        uncertain: true)
        }

        // 4. Confirm the replacement really is listening before the original is
        //    touched. A rule that exists but is not bound is not a replacement.
        var verify = try? await readSnapshot(daemon, revision: revision)
        if let verify { apply(verify) }
        guard verify?.rules.contains(where: { $0.id == replacement.id }) == true else {
            // The create reported success but the rule is not in the list.
            let restored = await restore(original, plan: plan, wasRunning: wasRunning,
                                         daemon: daemon, revision: revision)
            return make(.originalKept, step: .verifyingReplacement,
                        reason: L("新规则创建成功但回读时不在列表中。"),
                        uncertain: verify == nil, restored: restored,
                        stillListed: verify.map { snapshot in
                            snapshot.rules.contains { $0.id == id }
                        })
        }
        let replacementStats = verify?.stats[replacement.id]
        let replacementPort = replacementStats?.listeningPort
        if let verify, verify.statsAvailable, let entry = replacementStats, !entry.listening {
            // It exists but is not accepting connections. Keep the original as it
            // is and report both, rather than removing a working tunnel for one
            // that is not.
            let restored = await restore(original, plan: plan, wasRunning: wasRunning,
                                         daemon: daemon, revision: revision)
            return make(.originalKept, replacement: replacement, listening: false,
                        step: .verifyingReplacement,
                        reason: L("新规则已创建，但状态是「\(entry.state.title)」，未在监听。"),
                        restored: restored,
                        stillListed: verify.rules.contains { $0.id == id })
        }

        // 5. Keep a stopped original stopped: the replacement is stopped before
        //    the original goes away, so the edit cannot leave the user with a
        //    running tunnel they had switched off.
        var keptStopped = false
        if wasRunning == false {
            do {
                _ = try await daemon.post(Acknowledgment.self, "/forwards/\(replacement.id.uuidString)/stop",
                                          revision: revision, timeout: 30)
                keptStopped = true
            } catch {
                // Undo the replacement instead of leaving it running: that
                // returns the user to exactly the state they had.
                let undone: Bool
                do {
                    _ = try await daemon.mutate(Acknowledgment.self,
                                                "/forwards/\(replacement.id.uuidString)",
                                                method: "DELETE", revision: revision, timeout: 30)
                    undone = true
                } catch {
                    undone = false
                }
                let after = try? await readSnapshot(daemon, revision: revision)
                if let after { apply(after) }
                return make(.originalKept,
                            replacement: undone ? nil : replacement,
                            listening: undone ? nil : true,
                            port: undone ? nil : replacementPort,
                            step: .preservingStoppedState,
                            reason: L("无法停止新规则以保持原规则的停止状态，已\(undone ? L("撤销新规则") : L("保留新规则"))：\(error.localizedDescription)"),
                            stillListed: after.map { snapshot in
                                snapshot.rules.contains { $0.id == id }
                            })
            }
            // Re-read so the report's listening state is the daemon's, not ours.
            verify = try? await readSnapshot(daemon, revision: revision)
            if let verify { apply(verify) }
        }

        // 6. Remove the original. By now the replacement is confirmed, so a
        //    failure here leaves two working rules rather than none.
        let removal: StepResult
        do {
            _ = try await daemon.mutate(Acknowledgment.self, "/forwards/\(id.uuidString)",
                                        method: "DELETE", revision: revision, timeout: 30)
            removal = .ok
        } catch {
            removal = classify(error)
        }
        let final = try? await readSnapshot(daemon, revision: revision)
        if let final { apply(final) }
        let stillListed = final.map { snapshot in snapshot.rules.contains { $0.id == id } }
        let finalReplacement = final?.rules.first { $0.id == replacement.id }
        let finalPort = final?.stats[replacement.id]?.listeningPort ?? replacementPort
        let finalListening = final?.statsAvailable == true
            ? (final?.stats[replacement.id]?.listening ?? false) : nil

        switch removal {
        case .ok:
            if stillListed == true {
                // The delete said OK but the rule is still there.
                return make(.replacedOriginalRemains, replacement: finalReplacement ?? replacement,
                            listening: finalListening, port: finalPort,
                            step: .removingOriginal,
                            reason: L("删除旧规则返回成功，但回读时它仍在列表中。"),
                            keptStopped: keptStopped, stillListed: true)
            }
            return make(.replaced, replacement: finalReplacement ?? replacement,
                        listening: finalListening, port: finalPort,
                        keptStopped: keptStopped, stillListed: stillListed ?? false)
        case .refused(let failure):
            return make(.replacedOriginalRemains, replacement: finalReplacement ?? replacement,
                        listening: finalListening, port: finalPort, step: .removingOriginal,
                        reason: failure.localizedDescription,
                        keptStopped: keptStopped, stillListed: stillListed)
        case .unknown(let failure):
            guard let stillListed else {
                return make(.unresolved, replacement: finalReplacement ?? replacement,
                            listening: finalListening, port: finalPort,
                            step: .removingOriginal,
                            reason: L("删除旧规则的回复丢失，且无法重新读取列表：\(failure.localizedDescription)"),
                            uncertain: true, keptStopped: keptStopped)
            }
            // The re-read is what decides: gone means replaced, present means two.
            return stillListed
                ? make(.replacedOriginalRemains, replacement: finalReplacement ?? replacement,
                       listening: finalListening, port: finalPort, step: .removingOriginal,
                       reason: L("删除旧规则的回复丢失，重新读取后旧规则仍在。"),
                       uncertain: true, keptStopped: keptStopped, stillListed: true)
                : make(.replaced, replacement: finalReplacement ?? replacement,
                       listening: finalListening, port: finalPort,
                       keptStopped: keptStopped, stillListed: false)
        }
    }

    /// Starts the original again when an edit had to stop it and then failed.
    /// Returns whether the daemon confirms it is running.
    private func restore(_ original: ForwardRule, plan: TunnelEditPlan, wasRunning: Bool?,
                         daemon: Daemon, revision: UUID) async -> Bool {
        guard plan == .stopCreateRemove, wasRunning == true else { return false }
        do {
            _ = try await daemon.post(Acknowledgment.self, "/forwards/\(original.id.uuidString)/start",
                                      revision: revision, timeout: 30)
        } catch {
            return false
        }
        // Confirmed by the daemon, not by the call returning.
        guard let after = try? await readSnapshot(daemon, revision: revision) else { return false }
        apply(after)
        return after.stats[original.id]?.state.isLive == true
    }

    /// Re-reads after an edit so the page and the statistics reflect the daemon
    /// rather than this sequence's expectations.
    private func finishEdit(_ report: TunnelEditReport, daemon: Daemon,
                            revision: UUID) async {
        if let snapshot = try? await readSnapshot(daemon, revision: revision) {
            apply(snapshot)
        }
        for tunnel in tunnels where tunnel.stats?.state.isLive == true {
            failures.removeValue(forKey: tunnel.id)
        }
        if !report.succeeded, let step = report.failedStep {
            failures[report.original.id] = L("编辑未完成：\(step.title)失败")
        }
    }

    /// Clears the edit report the page shows. The state it described is already
    /// in `rules`/`stats`, so dismissing it loses no information.
    func dismissEditReport() {
        lastEditReport = nil
        error = nil
        uncertain = false
    }
}
