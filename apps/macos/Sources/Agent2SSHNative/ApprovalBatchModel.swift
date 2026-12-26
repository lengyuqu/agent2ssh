import Foundation
import Observation

/// The daemon answering is not the one the plan was confirmed against.
///
/// A distinct type rather than a message match: a batch must tell this apart
/// from "this one request failed", because an instance change invalidates every
/// remaining frozen id while a single refusal does not.
struct ApprovalInstanceChanged: LocalizedError {
    let message: String
    init(_ message: String = L("daemon 实例已变化，已停止，未提交任何拒绝。")) { self.message = message }
    var errorDescription: String? { message }
}

/// The approval sidebar's filter. Display-only: it never changes the pending
/// count the window badge shows, and it never widens what a batch acts on.
struct ApprovalFilter: Equatable, Sendable {
    var search = ""
    var host = ""
    var risk = ""
    var source = ""

    var isEmpty: Bool {
        search.isEmpty && host.isEmpty && risk.isEmpty && source.isEmpty
    }

    /// One line the folded sidebar can show so the filter is never invisible.
    var summary: String {
        var parts: [String] = []
        if !search.isEmpty { parts.append(L("搜索「\(search)」")) }
        if !host.isEmpty { parts.append(L("主机 \(host)")) }
        if !risk.isEmpty { parts.append(L("风险 \(risk)")) }
        if !source.isEmpty { parts.append(L("来源 \(source)")) }
        return parts.isEmpty ? L("未筛选") : parts.joined(separator: " · ")
    }

    /// Whether one request matches. Every term must match; an empty term
    /// matches everything.
    func matches(_ request: Approval) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            let haystack = [request.host, request.command, request.context?.reason ?? "",
                            request.context?.changeId ?? ""]
            guard haystack.contains(where: { $0.localizedStandardContains(needle) }) else {
                return false
            }
        }
        if !host.isEmpty, request.host != host { return false }
        if !risk.isEmpty, request.riskLevel != risk { return false }
        if !source.isEmpty, (request.context?.source ?? "") != source { return false }
        return true
    }
}

/// One host's outcome inside a batch refusal.
struct ApprovalBatchOutcome: Identifiable, Equatable, Sendable {
    enum Result: Equatable, Sendable {
        /// This client's rejection was accepted.
        case rejected
        /// Another client had already decided it; not ours to claim.
        case alreadyDecided(String)
        /// The request expired before we sent anything.
        case expired
        /// A fresh snapshot no longer lists it as pending.
        case noLongerPending
        /// The daemon refused, with its own reason.
        case failed(String)
        /// The reply never arrived. Never retried automatically.
        case unknown(String)
        /// Not attempted because the run stopped.
        case notAttempted(String)

        var isRejected: Bool { self == .rejected }
    }

    let id: String
    let host: String
    let command: String
    var result: Result
}

/// Where one frozen id stands right now.
///
/// One definition, used by the batch loop and by the single-card path, so the
/// two cannot disagree about what "may be decided" means. The review's finding
/// was exactly that drift: the batch had its own idea of eligibility and the
/// single path had none, so a request whose reply had been lost could be
/// decided a second time.
enum ApprovalEligibility: Equatable, Sendable {
    case ready
    /// The daemon now reports a status that is not pending.
    case notPending(String)
    /// The fresh snapshot does not list it at all.
    case missing
    /// Its expiry has passed.
    case expired
    /// It carries no expiry, so "still valid" cannot be established. A decision
    /// is not sent on a request whose validity cannot be checked.
    case expiryUnknown
    /// This client is already deciding it.
    case busy
    /// A previous attempt's outcome is unknown. It must be re-read from the
    /// daemon before anything else is sent for this id.
    case uncertain

    var isReady: Bool { self == .ready }

    var message: String {
        switch self {
        case .ready: L("可以提交")
        case .notPending(let status): L("他端已处理（\(ReviewLabels.decision(status))）")
        case .missing: L("已不在待办")
        case .expired: L("已过期")
        case .expiryUnknown: L("有效期未知，未提交")
        case .busy: L("本客户端正在处理")
        case .uncertain: L("上次结果待确认，需先核对")
        }
    }

    /// Decide one frozen id against the daemon's current rows plus this client's
    /// own in-flight sets.
    static func of(_ target: ApprovalBatchTarget, in rows: [Approval],
                   busy: Set<String> = [], uncertain: Set<String> = [],
                   now: Date = .now) -> ApprovalEligibility {
        of(id: target.id, in: rows, busy: busy, uncertain: uncertain, now: now)
    }

    static func of(id: String, in rows: [Approval], busy: Set<String> = [],
                   uncertain: Set<String> = [], now: Date = .now) -> ApprovalEligibility {
        if uncertain.contains(id) { return .uncertain }
        if busy.contains(id) { return .busy }
        guard let row = rows.first(where: { $0.id == id }) else { return .missing }
        if row.status != "pending" { return .notPending(row.status) }
        guard let expiresAt = row.expiresAt else { return .expiryUnknown }
        if expiresAt <= now { return .expired }
        return .ready
    }
}

/// The batch-refusal plan, frozen when the user opens the confirmation.
///
/// Freezing is the point: the set the user saw is the set that is acted on.
/// A request that arrives while the dialog is open is not in the plan, and a
/// request the plan holds is re-checked against a fresh snapshot before each
/// write — never against the cached list it was frozen from.
struct ApprovalBatchPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// The daemon instance the user confirmed against. Every read and every
    /// write in the run is bound to it: ids are only meaningful inside one
    /// instance, so a plan from a previous one must never act on this one.
    let revision: UUID
    let requests: [ApprovalBatchTarget]

    var count: Int { requests.count }
    var hosts: [String] { Array(Set(requests.map(\.host))).sorted() }
    var isEmpty: Bool { requests.isEmpty }
}

struct ApprovalBatchTarget: Identifiable, Equatable, Sendable {
    let id: String
    let host: String
    let source: String?
    let command: String
    /// The expiry the frozen request carried, so the run can tell an expired
    /// request from a still-valid one without re-deriving it from a new row.
    let expiresAt: Date?
}

/// The daemon's current rows plus the instance they belong to.
///
/// The revision is carried with the rows rather than read separately: a batch
/// step must decide on facts from one instance, and a separate read could
/// straddle a restart and mix two.
struct ApprovalSnapshot: Sendable {
    /// Nil when the daemon could not say which instance answered. A run treats
    /// that as "cannot verify" and stops rather than assuming it is the same.
    let revision: UUID?
    let rows: [Approval]
}

/// Batch refusal: one POST per id, serial, each preceded by a fresh check.
///
/// What this deliberately cannot do: approve. There is no `approve` path here
/// and no way to construct one — a batch is a refusal or it does not exist.
@MainActor @Observable
final class ApprovalBatchModel {
    private(set) var running = false
    private(set) var outcomes: [ApprovalBatchOutcome] = []
    private(set) var stoppedEarly = false
    private(set) var report: String?

    /// Freeze the plan from what the user is looking at.
    ///
    /// Two things happen here and nowhere else: the ids are frozen (so a request
    /// arriving while the dialog is open is not in the plan) and they are
    /// de-duplicated (so a repeated row cannot become two POSTs).
    func plan(filtered: [Approval], revision: UUID) -> ApprovalBatchPlan {
        var seen = Set<String>()
        let targets = filtered.compactMap { request -> ApprovalBatchTarget? in
            // Only requests this client may act on: pending, unexpired, and not
            // already in flight or uncertain.
            guard request.status == "pending" else { return nil }
            // An expiry that cannot be established is not a green light: the
            // run has to be able to say "still valid" before it writes.
            guard let expiresAt = request.expiresAt, expiresAt > .now else { return nil }
            guard seen.insert(request.id).inserted else { return nil }
            return ApprovalBatchTarget(
                id: request.id, host: request.host,
                source: request.context?.source,
                command: request.command, expiresAt: request.expiresAt)
        }
        return ApprovalBatchPlan(revision: revision, requests: targets)
    }

    /// Run the plan. `snapshot` is called before **each** id and must return the
    /// daemon's current rows *together with the instance they came from*;
    /// `reject` performs exactly one POST for the id it is given.
    ///
    /// The two are injected so this can be tested without a daemon, and so the
    /// ordering (re-check, then write, then record) is a property of this type
    /// rather than of the view.
    ///
    /// The plan's frozen `revision` is the load-bearing part: the run stops the
    /// moment a snapshot reports a different instance, because the frozen ids
    /// only mean something inside the instance the user confirmed against. It
    /// does **not** adopt the new revision — a stale plan is abandoned, not
    /// re-pointed at whatever answered.
    func run(
        _ plan: ApprovalBatchPlan,
        snapshot: @escaping @MainActor () async -> Result<ApprovalSnapshot, any Error>,
        reject: @escaping @MainActor (String) async -> Result<Void, any Error>
    ) async {
        guard !running, !plan.isEmpty else { return }
        running = true
        outcomes = []
        stoppedEarly = false
        report = nil
        defer { running = false }

        // One POST per id, whatever the plan happens to contain. A duplicate in
        // the plan is a defect, but it must not become a second decision.
        var attempted = Set<String>()

        runLoop: for (index, target) in plan.requests.enumerated() {
            if attempted.contains(target.id) {
                outcomes.append(ApprovalBatchOutcome(
                    id: target.id, host: target.host, command: target.command,
                    result: .notAttempted(L("同一个审批 ID 在计划中重复出现，只处理一次"))))
                continue
            }
            // The instance must not have changed under the plan: those ids may
            // mean different requests now.
            let current: ApprovalSnapshot
            switch await snapshot() {
            case .success(let value): current = value
            case .failure(let error):
                // Without the current facts nothing can be justified.
                stoppedEarly = true
                append(remaining: plan.requests[index...],
                       reason: L("无法读取当前审批状态，已停止：\(error.localizedDescription)"))
                break runLoop
            }
            // A different instance answers with different ids. Stop before any
            // write; the remaining ids are reported as not attempted.
            guard current.revision == plan.revision else {
                stoppedEarly = true
                append(remaining: plan.requests[index...],
                       reason: current.revision == nil
                           ? L("无法确认服务实例，已停止，未提交任何拒绝")
                           : L("daemon 实例已变化，已停止，未提交任何拒绝"))
                break runLoop
            }
            // Re-checked against the snapshot just read, never the cached list.
            switch ApprovalEligibility.of(target, in: current.rows) {
            case .ready:
                break
            case .notPending(let status):
                outcomes.append(ApprovalBatchOutcome(
                    id: target.id, host: target.host, command: target.command,
                    result: .alreadyDecided(status)))
                continue
            case .missing:
                outcomes.append(ApprovalBatchOutcome(id: target.id, host: target.host,
                                                     command: target.command,
                                                     result: .noLongerPending))
                continue
            case .expired:
                outcomes.append(ApprovalBatchOutcome(id: target.id, host: target.host,
                                                     command: target.command, result: .expired))
                continue
            case .expiryUnknown, .busy, .uncertain:
                outcomes.append(ApprovalBatchOutcome(
                    id: target.id, host: target.host, command: target.command,
                    result: .notAttempted(ApprovalEligibility.of(target, in: current.rows).message)))
                continue
            }
            // One POST for this id, now.
            attempted.insert(target.id)
            switch await reject(target.id) {
            case .success:
                outcomes.append(ApprovalBatchOutcome(id: target.id, host: target.host,
                                                     command: target.command, result: .rejected))
            case .failure(let error):
                let daemon = error as? DaemonError
                if daemon?.kind == .resultUnknown {
                    // The decision may have landed. Not retried, and the run
                    // stops rather than deciding the rest on a broken view.
                    outcomes.append(ApprovalBatchOutcome(
                        id: target.id, host: target.host, command: target.command,
                        result: .unknown(daemon?.message ?? error.localizedDescription)))
                    stoppedEarly = true
                    append(remaining: plan.requests[(index + 1)...],
                           reason: L("上一项结果待确认，已停止后续拒绝"))
                    break runLoop
                }
                // A refusal because the instance moved is not a per-request
                // failure: the POST may have landed on the old instance, so this
                // id's outcome is unknown, and nothing further may be sent under
                // this plan.
                if let changed = error as? ApprovalInstanceChanged {
                    outcomes.append(ApprovalBatchOutcome(
                        id: target.id, host: target.host, command: target.command,
                        result: .unknown(changed.message)))
                    stoppedEarly = true
                    append(remaining: plan.requests[(index + 1)...],
                           reason: changed.message)
                    break runLoop
                }
                outcomes.append(ApprovalBatchOutcome(
                    id: target.id, host: target.host, command: target.command,
                    result: .failed(daemon?.message ?? error.localizedDescription)))
            }
        }
        report = summary
    }

    private func append(remaining: ArraySlice<ApprovalBatchTarget>, reason: String) {
        for rest in remaining {
            outcomes.append(ApprovalBatchOutcome(id: rest.id, host: rest.host,
                                                 command: rest.command,
                                                 result: .notAttempted(reason)))
        }
    }

    var rejected: [ApprovalBatchOutcome] { outcomes.filter { $0.result.isRejected } }
    var failed: [ApprovalBatchOutcome] {
        outcomes.filter { if case .failed = $0.result { true } else { false } }
    }
    var unknown: [ApprovalBatchOutcome] {
        outcomes.filter { if case .unknown = $0.result { true } else { false } }
    }
    var skipped: [ApprovalBatchOutcome] {
        outcomes.filter {
            switch $0.result {
            case .alreadyDecided, .expired, .noLongerPending: true
            default: false
            }
        }
    }
    var notAttempted: [ApprovalBatchOutcome] {
        outcomes.filter { if case .notAttempted = $0.result { true } else { false } }
    }

    /// Never claims the batch was atomic, and never counts another client's
    /// decision as this batch's success.
    var summary: String {
        var parts = [L("已拒绝 \(rejected.count) 项")]
        if !skipped.isEmpty { parts.append(L("跳过 \(skipped.count) 项")) }
        if !failed.isEmpty { parts.append(L("失败 \(failed.count) 项")) }
        if !unknown.isEmpty { parts.append(L("结果待确认 \(unknown.count) 项")) }
        if !notAttempted.isEmpty { parts.append(L("未执行 \(notAttempted.count) 项")) }
        let line = parts.joined(separator: " · ")
        if stoppedEarly { return line + L("。已提前停止，剩余项未提交。") }
        if !unknown.isEmpty { return line + L("。待确认项请刷新核对，未自动重试。") }
        return line + L("。")
    }

    func reset() {
        outcomes = []
        report = nil
        stoppedEarly = false
    }
}

/// The decision list's "today" grouping.
///
/// The contract carries one time per request — `requested_at`, the moment it was
/// raised — and no general decision timestamp. `revoked_at` exists but only for
/// the `revoked` status. So the honest heading is **"今日收到且已处理"**: the
/// requests that arrived today and are no longer pending. It is not "decided
/// today", because a request raised yesterday and settled this morning belongs to
/// yesterday's intake, and claiming otherwise would invent a decision time the
/// daemon never sent.
///
/// Day boundaries are the local calendar's, and the range is stated with the
/// bucket so the wording cannot be read as "the last 24 hours".
struct ApprovalDayDigest: Sendable {
    let day: Date
    let calendar: Calendar
    let decided: [Approval]
    let pending: [Approval]
    /// Rows whose `requested_at` could not be parsed. Counted, never bucketed.
    let undated: Int

    var decidedCount: Int { decided.count }

    /// Splits a snapshot into "arrived today" and everything else.
    ///
    /// `rows` is the daemon's whole held set, so a request raised before today
    /// and still pending is *not* in the today bucket — it is not today's intake
    /// — but it also is not lost: `olderPending` keeps it visible.
    static func of(_ rows: [Approval], now: Date = .now,
                   calendar: Calendar = .current) -> ApprovalDayDigest {
        let start = calendar.startOfDay(for: now)
        var decided: [Approval] = []
        var pending: [Approval] = []
        var undated = 0
        for row in rows {
            guard let date = row.requestedDate else {
                undated += 1
                continue
            }
            // A request stamped in the future (clock skew between hosts) is not
            // today's intake either: it cannot be placed without guessing.
            guard date >= start, date <= now else { continue }
            if row.status == "pending" { pending.append(row) } else { decided.append(row) }
        }
        return ApprovalDayDigest(day: start, calendar: calendar,
                                 decided: decided.sorted { $0.requestedAt > $1.requestedAt },
                                 pending: pending, undated: undated)
    }

    /// The heading, with its own scope spelled out.
    var title: String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = L("M月d日")
        let zone = calendar.timeZone.abbreviation(for: day) ?? calendar.timeZone.identifier
        return L("今日收到且已处理（\(formatter.string(from: day))，\(zone)）")
    }

    /// Why the count is what it is. Shown with the list so "今日" is never
    /// mistaken for a decision-time statistic.
    var note: String {
        var text = L("按申请时间归入今日：已处理 \(decidedCount) 项、仍待办 \(pending.count) 项。")
        text += L("daemon 未提供通用的决定时间，因此这里统计的是今日收到并已处理的请求，不是今日做出的决定。")
        if undated > 0 { text += L("另有 \(undated) 条申请时间无法解析，未计入。") }
        return text
    }

    /// True when the daemon's answer is too short to be the whole day. The
    /// approvals route has no pagination, so a truncated list is a fact about
    /// what was loaded, and the count must say so rather than read as complete.
    func isTruncated(loaded: Int, capacity: Int) -> Bool { loaded >= capacity }
}
