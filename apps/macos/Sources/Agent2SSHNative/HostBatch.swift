import Foundation

/// Batch host deletion: who can go, who is skipped and why, and what actually
/// happened.
///
/// The daemon has no atomic batch delete — `DELETE /hosts/{name}` removes one
/// host and answers 409 when a jump reference or a locked credential store
/// blocks it. So a batch is a *sequence of independent deletions*, and the only
/// honest thing a client can do is decide up front which ones it will not even
/// attempt, then report each outcome separately.
///
/// The planning here is deliberately conservative in one specific way: a jump
/// host is skipped even when the hosts that reference it are also selected. The
/// daemon checks references against the configuration as it exists at that
/// moment, so deleting the referrer first would only sometimes work, and
/// "sometimes" is worse than a stated skip the user can act on.

/// One host the batch will attempt to delete.
struct HostBatchTarget: Identifiable, Equatable, Sendable {
    let host: Host
    var id: String { host.name }
}

/// One host the batch will not attempt, and the reason in the user's terms.
struct HostBatchSkip: Identifiable, Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// Another host uses this one as a jump host.
        case referencedBy([String])
        /// A retained connection is connected or reconnecting.
        case retained
        /// A connection request for this host is in flight.
        case connecting
        /// The alias collides with a route path (`.`/`..`/`import`), so HTTP
        /// deletion would address something else.
        case routeConflict
        /// The daemon does not offer `hosts.write`.
        case notWritable
        /// The host disappeared from the list between selection and confirmation.
        case missing
        /// The host's configuration changed since it was selected.
        case changed

        var text: String {
            switch self {
            case .referencedBy(let names):
                L("被跳板引用 · \(names.joined(separator: L("、")))")
            case .retained: L("正在保持连接，请先断开")
            case .connecting: L("正在连接，请等待或取消")
            case .routeConflict: L("别名与服务路径冲突，只能通过 CLI 删除")
            case .notWritable: L("本地服务未提供主机写入能力")
            case .missing: L("已不在主机列表中")
            case .changed: L("配置已被外部修改，需重新核对")
            }
        }
    }

    let host: Host
    let reason: Reason
    var id: String { host.name }
}

/// What a confirmation would do, worked out from a snapshot.
///
/// `id` exists so the plan can drive a sheet: a new plan is a new presentation,
/// which is what makes re-opening the confirmation after a failed run work.
struct HostBatchPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// Attempted, in a stable order.
    let targets: [HostBatchTarget]
    /// Not attempted, each with a reason.
    let skips: [HostBatchSkip]
    /// Selected hosts that the current filter hides. The confirmation must say
    /// so, or a filtered batch silently deletes more than the list shows.
    let hidden: [String]

    var isEmpty: Bool { targets.isEmpty && skips.isEmpty }
    var deletableCount: Int { targets.count }
    var skipCount: Int { skips.count }

    /// One line for the confirmation header.
    var summary: String {
        if targets.isEmpty && skips.isEmpty { return L("没有选择任何主机。") }
        if targets.isEmpty { return L("所选 \(skips.count) 台主机都不能删除。") }
        if skips.isEmpty { return L("将删除 \(targets.count) 台主机。") }
        return L("将删除 \(targets.count) 台主机，跳过 \(skips.count) 台。")
    }
}

/// The batch planner, as a pure function of a snapshot.
enum HostBatchPlanner {
    /// - Parameters:
    ///   - selected: the stable alias set the user ticked. Never positional.
    ///   - hosts: the **complete** host list, not the filtered one. A jump
    ///     reference held by a host the filter hides still blocks a deletion.
    ///   - visible: the aliases the current filter/section folding shows. Used
    ///     only to report how many selected hosts are out of sight.
    ///   - retained: hosts with a connected or reconnecting retained connection.
    ///   - connecting: hosts with an in-flight connection request.
    ///   - canWrite: whether `hosts.write` is available.
    ///   - changed: hosts whose configuration differs from what was selected.
    static func plan(selected: Set<String>, hosts: [Host], visible: Set<String>,
                     retained: Set<String>, connecting: Set<String>,
                     canWrite: Bool, changed: Set<String> = [], canRemoveByName: Bool = false) -> HostBatchPlan {
        let byName = Dictionary(uniqueKeysWithValues: hosts.map { ($0.name, $0) })
        // Every reference in the configuration, computed once. `hosts` is the
        // full list on purpose: a referrer the filter hides still counts.
        var referencedBy: [String: [String]] = [:]
        for host in hosts {
            guard let jump = host.jumpHost, jump != host.name else { continue }
            referencedBy[jump, default: []].append(host.name)
        }

        var targets: [HostBatchTarget] = []
        var skips: [HostBatchSkip] = []
        // Sorted so the confirmation and the execution order are reproducible.
        for name in selected.sorted() {
            guard let host = byName[name] else {
                // Selected but gone: report it rather than silently dropping it.
                skips.append(HostBatchSkip(host: Host(name: name, host: ""),
                                           reason: .missing))
                continue
            }
            if let reason = block(host: host, referencedBy: referencedBy[name] ?? [],
                                  retained: retained, connecting: connecting,
                                  canWrite: canWrite, changed: changed, canRemoveByName: canRemoveByName) {
                skips.append(HostBatchSkip(host: host, reason: reason))
            } else {
                targets.append(HostBatchTarget(host: host))
            }
        }
        let hidden = selected.filter { !visible.contains($0) }.sorted()
        return HostBatchPlan(targets: targets, skips: skips, hidden: hidden)
    }

    /// The single place the "may this host be deleted" rules live, so the single
    /// host sheet and the batch path cannot disagree.
    static func block(host: Host, referencedBy: [String], retained: Set<String>,
                      connecting: Set<String>, canWrite: Bool,
                      changed: Set<String> = [], canRemoveByName: Bool = false) -> HostBatchSkip.Reason? {
        if !canWrite { return .notWritable }
        // Route collisions first: `.`/`..`/`import` would address another route.
        if !host.canDeleteOverHTTP && !canRemoveByName { return .routeConflict }
        if changed.contains(host.name) { return .changed }
        // A jump host another host names cannot be removed; the daemon answers
        // 409 and the reference would dangle.
        if !referencedBy.isEmpty { return .referencedBy(referencedBy.sorted()) }
        // The daemon may still answer 200 for a host with a retained
        // connection, but removing a host out from under a live connection
        // leaves it unattributable. Require an explicit disconnect first.
        if retained.contains(host.name) { return .retained }
        if connecting.contains(host.name) { return .connecting }
        return nil
    }
}

/// The facts a deletion decision depends on, captured at one moment.
///
/// A confirmation freezes one of these; every write re-reads a fresh one and
/// compares. Anything that could have changed the decision — the host's own
/// definition, another host's jump reference, a retained connection, a
/// connection in flight, or the daemon instance — must be visible in the
/// comparison, or the re-check would be theatre.
struct HostBatchSnapshot: Equatable, Sendable {
    let revision: UUID
    let hosts: [Host]
    let retained: Set<String>
    let connecting: Set<String>
    let canWrite: Bool
    var canRemoveByName = false

    private var byName: [String: Host] {
        Dictionary(uniqueKeysWithValues: hosts.map { ($0.name, $0) })
    }

    func host(_ name: String) -> Host? { byName[name] }

    /// Who names `name` as a jump host, in the **complete** list.
    func referencedBy(_ name: String) -> [String] {
        hosts.filter { $0.jumpHost == name && $0.name != name }.map(\.name).sorted()
    }

    /// Why `name` may no longer be deleted, given this snapshot.
    ///
    /// Returns `nil` when nothing changed that the rules care about. The
    /// comparison is by value, so a host renamed away and a different host
    /// reusing the name both surface as `.changed` rather than as "the same
    /// alias is still there".
    func revalidation(for expected: Host) -> HostBatchSkip.Reason? {
        guard canWrite else { return .notWritable }
        guard let current = host(expected.name) else { return .missing }
        if current != expected { return .changed }
        if !current.canDeleteOverHTTP && !canRemoveByName { return .routeConflict }
        let references = referencedBy(current.name)
        if !references.isEmpty { return .referencedBy(references) }
        if retained.contains(current.name) { return .retained }
        if connecting.contains(current.name) { return .connecting }
        return nil
    }
}

/// What happened to one host in an executed batch.
struct HostBatchOutcome: Identifiable, Equatable, Sendable {
    enum Result: Equatable, Sendable {
        case deleted
        case skipped(HostBatchSkip.Reason)
        /// The daemon refused; `status` is its HTTP status where there was one.
        case failed(String, status: Int?)
        /// The reply was lost. The host may or may not still exist.
        case unknown(String)
        /// The host left the configuration, but something it owned did not.
        ///
        /// The concrete case: `DELETE` answered 404 because the config was
        /// removed and then the credential cleanup failed. The host is gone, so
        /// this is not a failure; a credential may remain, so it is not a clean
        /// success either. Reporting it as either one is a lie.
        case partial(String)
        /// The batch stopped before reaching this host.
        case notAttempted(String)

        var isDeleted: Bool { self == .deleted }
    }

    let host: Host
    let result: Result
    var id: String { host.name }
}

/// The full result of one batch run, including what it did not attempt.
struct HostBatchReport: Equatable, Sendable {
    let outcomes: [HostBatchOutcome]
    /// True when the daemon instance changed mid-run and the rest were stopped.
    let stoppedEarly: Bool

    var deleted: [HostBatchOutcome] { outcomes.filter { $0.result.isDeleted } }
    var failed: [HostBatchOutcome] {
        outcomes.filter { if case .failed = $0.result { true } else { false } }
    }
    var unknown: [HostBatchOutcome] {
        outcomes.filter { if case .unknown = $0.result { true } else { false } }
    }
    /// Hosts that left the configuration but left something behind.
    var partial: [HostBatchOutcome] {
        outcomes.filter { if case .partial = $0.result { true } else { false } }
    }
    var skipped: [HostBatchOutcome] {
        outcomes.filter { if case .skipped = $0.result { true } else { false } }
    }
    var notAttempted: [HostBatchOutcome] {
        outcomes.filter { if case .notAttempted = $0.result { true } else { false } }
    }

    /// The one sentence the sheet shows when it finishes. It never claims the
    /// batch was atomic, and it never reports a lost reply as a failure.
    var summary: String {
        var parts = [L("已删除 \(deleted.count) 台")]
        if !skipped.isEmpty { parts.append(L("跳过 \(skipped.count) 台")) }
        if !partial.isEmpty { parts.append(L("部分完成 \(partial.count) 台")) }
        if !failed.isEmpty { parts.append(L("失败 \(failed.count) 台")) }
        if !unknown.isEmpty { parts.append(L("结果待确认 \(unknown.count) 台")) }
        if !notAttempted.isEmpty { parts.append(L("未执行 \(notAttempted.count) 台")) }
        let line = parts.joined(separator: " · ")
        if stoppedEarly { return line + L("。本地服务实例已变化，剩余主机未执行。") }
        if !unknown.isEmpty { return line + L("。待确认的主机请刷新后核对，未自动重试。") }
        return line + L("。")
    }

    /// Per-host detail lines, one per outcome, in execution order.
    var detail: String {
        outcomes.map { outcome in
            switch outcome.result {
            case .deleted:
                L("✓ \(outcome.host.name) — 已删除")
            case .skipped(let reason):
                L("· \(outcome.host.name) — 跳过：\(reason.text)")
            case .failed(let message, let status):
                L("✗ \(outcome.host.name) — 失败\(status.map { L("（HTTP \($0)）") } ?? "")：\(message)")
            case .unknown(let message):
                L("? \(outcome.host.name) — 结果待确认：\(message)")
            case .partial(let message):
                L("△ \(outcome.host.name) — 部分完成：\(message)")
            case .notAttempted(let message):
                L("— \(outcome.host.name) — 未执行：\(message)")
            }
        }.joined(separator: "\n")
    }
}
