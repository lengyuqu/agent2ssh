import Foundation
import Observation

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
        if !search.isEmpty { parts.append("搜索「\(search)」") }
        if !host.isEmpty { parts.append("主机 \(host)") }
        if !risk.isEmpty { parts.append("风险 \(risk)") }
        if !source.isEmpty { parts.append("来源 \(source)") }
        return parts.isEmpty ? "未筛选" : parts.joined(separator: " · ")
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

/// The batch-refusal plan, frozen when the user opens the confirmation.
///
/// Freezing is the point: the set the user saw is the set that is acted on.
/// A request that arrives while the dialog is open is not in the plan, and a
/// request the plan holds is re-checked against a fresh snapshot before each
/// write — never against the cached list it was frozen from.
struct ApprovalBatchPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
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
    func plan(filtered: [Approval], revision: UUID) -> ApprovalBatchPlan {
        let targets = filtered.compactMap { request -> ApprovalBatchTarget? in
            // Only requests this client may act on: pending, unexpired, and not
            // already in flight or uncertain.
            guard request.status == "pending" else { return nil }
            if let expiresAt = request.expiresAt, expiresAt <= .now { return nil }
            return ApprovalBatchTarget(
                id: request.id, host: request.host,
                source: request.context?.source,
                command: request.command, expiresAt: request.expiresAt)
        }
        return ApprovalBatchPlan(revision: revision, requests: targets)
    }

    /// Run the plan. `snapshot` is called before **each** id and must return the
    /// daemon's current pending set; `reject` performs exactly one POST.
    ///
    /// The two are injected so this can be tested without a daemon, and so the
    /// ordering (re-check, then write, then record) is a property of this type
    /// rather than of the view.
    func run(
        _ plan: ApprovalBatchPlan,
        snapshot: @escaping @MainActor () async -> Result<[Approval], any Error>,
        reject: @escaping @MainActor (String) async -> Result<Void, any Error>
    ) async {
        guard !running, !plan.isEmpty else { return }
        running = true
        outcomes = []
        stoppedEarly = false
        report = nil
        defer { running = false }

        runLoop: for (index, target) in plan.requests.enumerated() {
            // The instance must not have changed under the plan: those ids may
            // mean different requests now.
            let current: [Approval]
            switch await snapshot() {
            case .success(let rows): current = rows
            case .failure(let error):
                // Without the current facts nothing can be justified.
                stoppedEarly = true
                append(remaining: plan.requests[index...],
                       reason: "无法读取当前审批状态，已停止：\(error.localizedDescription)")
                break runLoop
            }
            guard let row = current.first(where: { $0.id == target.id }) else {
                outcomes.append(ApprovalBatchOutcome(id: target.id, host: target.host,
                                                     command: target.command,
                                                     result: .noLongerPending))
                continue
            }
            if row.status != "pending" {
                outcomes.append(ApprovalBatchOutcome(
                    id: target.id, host: target.host, command: target.command,
                    result: .alreadyDecided(row.status)))
                continue
            }
            if let expiresAt = row.expiresAt, expiresAt <= .now {
                outcomes.append(ApprovalBatchOutcome(id: target.id, host: target.host,
                                                     command: target.command, result: .expired))
                continue
            }
            // One POST for this id, now.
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
                           reason: "上一项结果待确认，已停止后续拒绝")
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
        var parts = ["已拒绝 \(rejected.count) 项"]
        if !skipped.isEmpty { parts.append("跳过 \(skipped.count) 项") }
        if !failed.isEmpty { parts.append("失败 \(failed.count) 项") }
        if !unknown.isEmpty { parts.append("结果待确认 \(unknown.count) 项") }
        if !notAttempted.isEmpty { parts.append("未执行 \(notAttempted.count) 项") }
        let line = parts.joined(separator: " · ")
        if stoppedEarly { return line + "。已提前停止，剩余项未提交。" }
        if !unknown.isEmpty { return line + "。待确认项请刷新核对，未自动重试。" }
        return line + "。"
    }

    func reset() {
        outcomes = []
        report = nil
        stoppedEarly = false
    }
}
