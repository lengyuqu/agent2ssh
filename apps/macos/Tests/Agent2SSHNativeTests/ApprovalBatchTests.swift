import Foundation
import Testing
@testable import Agent2SSHNative

/// PM08: the approval sidebar's filter and batch refusal.
///
/// The rules that matter: a filter is display-only, a batch is frozen at
/// confirmation, and each id gets at most one POST — re-checked against a fresh
/// snapshot first, because another client may have decided it in between.
@Suite @MainActor struct ApprovalFilterTests {
    private func request(_ id: String, host: String = "alpha", risk: String = "low",
                         source: String? = "native", command: String = "uptime",
                         status: String = "pending", ttl: Int = 300) -> Approval {
        let payload: [String: Any] = [
            "id": id, "host": host, "command": command, "risk_level": risk,
            "requested_at": APITime.string(.now), "ttl_secs": ttl, "status": status,
            "context": ["source": source as Any],
        ]
        // Decoded through the real path so the shape stays the daemon's.
        return try! Daemon.decode(Approval.self, from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// An empty filter matches everything; that is what makes it "no filter".
    @Test func anEmptyFilterMatchesEveryRequest() {
        let filter = ApprovalFilter()
        #expect(filter.isEmpty)
        #expect(filter.matches(request("a")))
        #expect(filter.matches(request("b", host: "beta", risk: "high")))
    }

    /// Search covers host, command, reason and change id — the fields the daemon
    /// actually sends.
    @Test func searchLooksAtHostCommandAndContext() {
        var filter = ApprovalFilter()
        filter.search = "beta"
        #expect(filter.matches(request("a", host: "beta")))
        #expect(!filter.matches(request("b", host: "alpha")))

        filter.search = "rm -rf"
        #expect(filter.matches(request("c", command: "rm -rf /tmp/x")))
        #expect(!filter.matches(request("d", command: "uptime")))
    }

    /// Host, risk and source are exact matches, and combine with search.
    @Test func thePickersCombineWithSearch() {
        var filter = ApprovalFilter()
        filter.host = "alpha"
        filter.risk = "high"
        #expect(filter.matches(request("a", host: "alpha", risk: "high")))
        #expect(!filter.matches(request("b", host: "alpha", risk: "low")))
        #expect(!filter.matches(request("c", host: "beta", risk: "high")))

        filter.search = "uptime"
        #expect(filter.matches(request("d", host: "alpha", risk: "high", command: "uptime")))
        #expect(!filter.matches(request("e", host: "alpha", risk: "high", command: "ls")))
    }

    /// The summary is what the folded sidebar shows, so an active filter is
    /// never invisible.
    @Test func theSummaryNamesEveryActiveTerm() {
        var filter = ApprovalFilter()
        #expect(filter.summary == "未筛选")
        filter.search = "db"
        filter.risk = "high"
        #expect(filter.summary.contains("db"))
        #expect(filter.summary.contains("high"))
    }
}

@Suite @MainActor struct ApprovalBatchTests {
    private func request(_ id: String, host: String = "alpha", status: String = "pending",
                         ttl: Int = 300) -> Approval {
        let payload: [String: Any] = [
            "id": id, "host": host, "command": "uptime", "risk_level": "low",
            "requested_at": APITime.string(.now), "ttl_secs": ttl, "status": status,
        ]
        return try! Daemon.decode(Approval.self, from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// The plan freezes exactly what the user saw, and only actionable rows.
    @Test func thePlanFreezesTheVisibleActionableRows() {
        let model = ApprovalBatchModel()
        let plan = model.plan(filtered: [request("a"), request("b", host: "beta")],
                              revision: UUID())
        #expect(plan.count == 2)
        #expect(plan.hosts == ["alpha", "beta"])
        // A row already decided elsewhere is not in the plan.
        let partial = model.plan(filtered: [request("a"), request("c", status: "approved")],
                                 revision: UUID())
        #expect(partial.count == 1)
    }

    /// An expired request is not planned: the batch never sends for it.
    @Test func anExpiredRequestIsNotPlanned() {
        let model = ApprovalBatchModel()
        let plan = model.plan(filtered: [request("old", ttl: -10)], revision: UUID())
        #expect(plan.isEmpty)
    }

    /// The core guarantee: one POST per id, and the count matches the plan.
    @Test func eachIDIsRejectedExactlyOnce() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a"), request("b", host: "beta")],
                              revision: frozen)
        // A snapshot that keeps both pending, from the plan's own instance.
        let pending = [request("a"), request("b", host: "beta")]
        let log = Log()
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen, rows: pending)) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids == ["a", "b"], "每个 ID 恰好一次，顺序与计划一致")
        #expect(model.rejected.count == 2)
        #expect(model.summary.contains("已拒绝 2 项"))
    }

    /// A request another client decided after confirmation is skipped, not
    /// double-decided — and never counted as this batch's success.
    @Test func aRequestDecidedElsewhereIsSkipped() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a"), request("b")], revision: frozen)
        let log = Log()
        // `a` was decided by someone else before the batch reached it.
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(
                            revision: frozen,
                            rows: [self.request("a", status: "rejected"), self.request("b")])) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids == ["b"], "他端已决的 ID 不得再 POST")
        #expect(model.rejected.count == 1)
        #expect(model.skipped.count == 1)
        #expect(!model.summary.contains("已拒绝 2 项"))
    }

    /// A request that vanished from the snapshot is skipped.
    @Test func aVanishedRequestIsSkipped() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a")], revision: frozen)
        let log = Log()
        await model.run(plan, snapshot: { .success(ApprovalSnapshot(revision: frozen, rows: [])) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids.isEmpty, "快照里没有它就不该发请求")
        #expect(model.outcomes.first?.result == .noLongerPending)
    }

    /// A lost reply stops the run: the remaining ids are not attempted, and
    /// nothing is retried.
    @Test func anUnknownReplyStopsTheRunWithoutRetrying() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a"), request("b"), request("c")],
                              revision: frozen)
        let log = Log()
        let pending = [request("a"), request("b"), request("c")]
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen, rows: pending)) },
                        reject: { id in
                            log.append(id)
                            return id == "a"
                                ? .failure(DaemonError(message: "socket closed", kind: .resultUnknown))
                                : .success(())
                        })
        #expect(log.ids == ["a"], "结果未知后不得继续，也不得重发")
        #expect(model.unknown.count == 1)
        #expect(model.notAttempted.count == 2)
        #expect(model.stoppedEarly)
    }

    /// A failed snapshot stops everything: without current facts nothing is
    /// justified.
    @Test func aFailedSnapshotStopsBeforeAnyWrite() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a"), request("b")], revision: frozen)
        let log = Log()
        await model.run(plan,
                        snapshot: { .failure(DaemonError(message: "offline")) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids.isEmpty, "读不到状态时零写入")
        #expect(model.notAttempted.count == 2)
        #expect(model.stoppedEarly)
    }

    /// A per-request failure does not stop the rest, and is reported as failed.
    @Test func aRefusalDoesNotStopTheOthers() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a"), request("b")], revision: frozen)
        let pending = [request("a"), request("b")]
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen, rows: pending)) },
                        reject: { id in
                            id == "a" ? .failure(DaemonError(message: "conflict", status: 409, kind: .response))
                                      : .success(())
                        })
        #expect(model.failed.count == 1)
        #expect(model.rejected.count == 1)
    }

    /// The summary never claims atomicity.
    @Test func theSummaryNeverClaimsAtomicity() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [request("a")], revision: frozen)
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen,
                                                             rows: [self.request("a")])) },
                        reject: { _ in .success(()) })
        let summary = try! #require(model.report)
        #expect(!summary.contains("全部成功"))
        #expect(!summary.contains("原子"))
    }
}

/// Collects the ids a batch actually sent, so a test can assert the count.
@MainActor
final class Log {
    private(set) var ids: [String] = []
    func append(_ id: String) { ids.append(id) }
}
