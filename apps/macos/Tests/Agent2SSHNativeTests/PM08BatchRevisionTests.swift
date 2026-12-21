import Foundation
import Testing
@testable import Agent2SSHNative

/// PM08: the frozen plan's instance, and the eligibility rule the batch and the
/// single card share.
///
/// The acceptance finding was that `ApprovalBatchPlan` stored a revision that
/// nothing read: a plan confirmed against an old daemon instance still called
/// the reject callback. These assertions pin the revision to the read path, the
/// write path, and the abort — and pin the single-card path to the same rule,
/// because the same finding said `rejectApproval` lacked the `uncertainApprovals`
/// guard the single path already had.
@Suite @MainActor struct PM08BatchRevisionTests {
    private func approval(_ id: String, host: String = "poc", status: String = "pending",
                          ttl: Int = 300, requestedAt: Date = .now) -> Approval {
        let payload: [String: Any] = [
            "id": id, "host": host, "command": "echo hi", "risk_level": "low",
            "requested_at": APITime.string(requestedAt), "ttl_secs": ttl, "status": status,
        ]
        return try! Daemon.decode(Approval.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    // MARK: - Instance binding

    /// The headline defect: a plan frozen against instance A must not send a
    /// single request when instance B answers. Zero POSTs, and every id is
    /// reported as not attempted rather than as a per-request failure.
    @Test func aPlanFromAnotherInstanceSendsNothing() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [approval("a"), approval("b")], revision: frozen)
        let log = Log()
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: UUID(),
                                                             rows: [self.approval("a"),
                                                                    self.approval("b")])) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids.isEmpty, "换代后旧计划必须零拒绝请求")
        #expect(model.notAttempted.count == 2)
        #expect(model.stoppedEarly)
        #expect(model.summary.contains("已提前停止"))
    }

    /// A snapshot that cannot say which instance it came from is not the same
    /// instance. It stops the run instead of being optimistically accepted.
    @Test func anUnverifiableInstanceStopsTheRun() async {
        let model = ApprovalBatchModel()
        let plan = model.plan(filtered: [approval("a")], revision: UUID())
        let log = Log()
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: nil,
                                                             rows: [self.approval("a")])) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids.isEmpty)
        #expect(model.notAttempted.count == 1)
        #expect(model.stoppedEarly)
    }

    /// A new instance's revision must never be adopted mid-run: the ids were
    /// frozen under the old one, so the plan is abandoned, not re-pointed.
    @Test func aStalePlanDoesNotAdoptTheNewRevision() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let fresh = UUID()
        let plan = model.plan(filtered: [approval("a")], revision: frozen)
        let log = Log()
        var observed: [UUID?] = []
        await model.run(plan,
                        snapshot: {
                            observed.append(fresh)
                            return .success(ApprovalSnapshot(revision: fresh,
                                                             rows: [self.approval("a")]))
                        },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids.isEmpty)
        // The plan still holds what the user confirmed against.
        #expect(plan.revision == frozen)
        #expect(observed == [fresh])
    }

    /// The instance can also move *during* the write. That is not a per-request
    /// failure and not a success: it is reported as an instance change and the
    /// remaining ids are not attempted.
    @Test func anInstanceChangeDuringTheWriteStopsTheRest() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [approval("a"), approval("b")], revision: frozen)
        let log = Log()
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen,
                                                             rows: [self.approval("a"),
                                                                    self.approval("b")])) },
                        reject: { id in
                            log.append(id)
                            return id == "a" ? .failure(ApprovalInstanceChanged()) : .success(())
                        })
        #expect(log.ids == ["a"], "换代后不得继续提交")
        // The in-flight POST may have landed on the old instance, so that id's
        // outcome is unknown; the ones after it were never attempted.
        #expect(model.unknown.count == 1)
        #expect(model.notAttempted.count == 1)
        #expect(model.stoppedEarly)
        #expect(model.rejected.isEmpty)
    }

    // MARK: - One POST per id

    /// A duplicated id in a plan still produces at most one POST.
    @Test func aDuplicatedIDIsSentOnce() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [approval("a"), approval("a")], revision: frozen)
        // The plan itself de-duplicates…
        #expect(plan.count == 1)
        // …and a hand-built duplicate is still refused a second POST.
        let duplicated = ApprovalBatchPlan(revision: frozen, requests: [
            ApprovalBatchTarget(id: "a", host: "poc", source: nil, command: "echo hi",
                                expiresAt: Date().addingTimeInterval(300)),
            ApprovalBatchTarget(id: "a", host: "poc", source: nil, command: "echo hi",
                                expiresAt: Date().addingTimeInterval(300)),
        ])
        let log = Log()
        await model.run(duplicated,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen,
                                                             rows: [self.approval("a")])) },
                        reject: { id in log.append(id); return .success(()) })
        #expect(log.ids == ["a"], "同一 ID 只允许一次 POST")
    }

    /// A lost reply is never retried, and the rest of the plan is not attempted
    /// on a view this client cannot trust.
    @Test func aLostReplyIsNeverResent() async {
        let model = ApprovalBatchModel()
        let frozen = UUID()
        let plan = model.plan(filtered: [approval("a"), approval("b")], revision: frozen)
        let log = Log()
        await model.run(plan,
                        snapshot: { .success(ApprovalSnapshot(revision: frozen,
                                                             rows: [self.approval("a"),
                                                                    self.approval("b")])) },
                        reject: { id in
                            log.append(id)
                            return .failure(DaemonError(message: "socket closed",
                                                        kind: .resultUnknown))
                        })
        #expect(log.ids == ["a"], "结果未知不得自动重发")
        #expect(model.unknown.count == 1)
        #expect(model.notAttempted.count == 1)
    }

    // MARK: - Shared eligibility

    /// The batch and the single card agree on what may be decided. Each case is
    /// asserted through the one shared function, so a future divergence shows up
    /// here rather than in production.
    @Test func theEligibilityRuleIsOneDefinition() {
        let target = ApprovalBatchTarget(id: "a", host: "poc", source: nil,
                                         command: "echo hi", expiresAt: nil)
        #expect(ApprovalEligibility.of(target, in: [approval("a")]) == .ready)
        #expect(ApprovalEligibility.of(target, in: [approval("a", status: "rejected")])
                == .notPending("rejected"))
        #expect(ApprovalEligibility.of(target, in: []) == .missing)
        #expect(ApprovalEligibility.of(target, in: [approval("a", ttl: -5)]) == .expired)
        #expect(ApprovalEligibility.of(target, in: [approval("a")], busy: ["a"]) == .busy)
        #expect(ApprovalEligibility.of(target, in: [approval("a")], uncertain: ["a"])
                == .uncertain)
    }

    /// An expiry that cannot be established is not a green light. The plan drops
    /// it, so the run never has to guess whether a request is still valid.
    @Test func anUnconfirmableExpiryIsNotPlanned() {
        let model = ApprovalBatchModel()
        let payload: [String: Any] = [
            "id": "no-time", "host": "poc", "command": "echo hi", "risk_level": "low",
            "requested_at": "not-a-date", "ttl_secs": 300, "status": "pending",
        ]
        let row = try! Daemon.decode(Approval.self,
                                     from: try! JSONSerialization.data(withJSONObject: payload))
        #expect(model.plan(filtered: [row], revision: UUID()).isEmpty,
                "无法确认有效期时不得进入计划")
    }

    // MARK: - Today's decided records

    /// "Today" is the local day, and the split is by *requested_at* — the only
    /// time the contract carries. A request raised yesterday and settled today
    /// belongs to yesterday's intake; calling it today's decision would invent a
    /// timestamp the daemon never sent.
    @Test func theDigestCountsTodaysIntakeNotTodaysDecisions() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21,
                                                     hour: 10))!
        let yesterdayLate = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20,
                                                               hour: 23, minute: 40))!
        let todayEarly = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21,
                                                           hour: 0, minute: 5))!
        let digest = ApprovalDayDigest.of([
            approval("today-rejected", status: "rejected", requestedAt: todayEarly),
            approval("today-approved", status: "approved", requestedAt: todayEarly),
            approval("today-pending", status: "pending", requestedAt: todayEarly),
            // Crosses midnight: raised yesterday, decided today.
            approval("yesterday-decided", status: "rejected", requestedAt: yesterdayLate),
        ], now: now, calendar: calendar)
        #expect(digest.decidedCount == 2, "今日收到且已处理 2 项")
        #expect(digest.pending.count == 1)
        #expect(!digest.decided.contains { $0.id == "yesterday-decided" },
                "昨日收到的记录不得计入今日")
        // The heading names its own scope and zone, so "今日" cannot be read as
        // "the last 24 hours" or as a decision-time statistic.
        #expect(digest.title.contains("今日收到且已处理"))
        // The zone is named so "今日" cannot be read against another clock.
        #expect(digest.title.contains("12月21日"))
        #expect(digest.title.contains("GMT+8"))
        #expect(digest.note.contains("不是今日做出的决定"))
    }

    /// A row whose time cannot be parsed is counted, never bucketed by guesswork.
    @Test func anUndatedRowIsCountedNotBucketed() {
        let payload: [String: Any] = [
            "id": "broken", "host": "poc", "command": "echo hi", "risk_level": "low",
            "requested_at": "yesterday-ish", "ttl_secs": 300, "status": "rejected",
        ]
        let broken = try! Daemon.decode(Approval.self,
                                        from: try! JSONSerialization.data(withJSONObject: payload))
        let digest = ApprovalDayDigest.of([broken, approval("ok", status: "rejected")])
        #expect(digest.undated == 1)
        #expect(digest.decidedCount == 1)
        #expect(digest.note.contains("无法解析"))
    }

    /// A revoked request is decided, not pending, and its own timestamp is the
    /// only decision time the contract has.
    @Test func aRevokedRequestCountsAsDecided() {
        let payload: [String: Any] = [
            "id": "revoked", "host": "poc", "command": "echo hi", "risk_level": "low",
            "requested_at": APITime.string(.now), "ttl_secs": 300, "status": "revoked",
            "revoked_at": APITime.string(.now),
        ]
        let row = try! Daemon.decode(Approval.self,
                                     from: try! JSONSerialization.data(withJSONObject: payload))
        #expect(row.revokedAt != nil)
        #expect(ApprovalDayDigest.of([row]).decidedCount == 1)
    }

    /// A decision this client just acknowledged counts as processed even before
    /// the next snapshot arrives — the same view the cards show.
    @Test func anAcknowledgedDecisionCountsWithoutWaitingForTheSnapshot() {
        let store = ReviewStore()
        store.replaceApprovals([approval("a")])
        #expect(store.digest().pending.count == 1)
        store.markDecided("a", status: "rejected")
        #expect(store.digest().decidedCount == 1)
        #expect(store.digest().pending.isEmpty)
    }

    /// The rewritten command is kept distinct from the requested one, so a
    /// decision list never shows the rewrite as if it were the request.
    @Test func aRewrittenCommandStaysDistinctFromTheRequestedOne() {
        let payload: [String: Any] = [
            "id": "rw", "host": "poc", "command": "rm -rf /tmp/x", "risk_level": "high",
            "requested_at": APITime.string(.now), "ttl_secs": 300, "status": "approved",
            "rewritten_command": "rm -rf /tmp/x-dry",
        ]
        let row = try! Daemon.decode(Approval.self,
                                     from: try! JSONSerialization.data(withJSONObject: payload))
        #expect(row.command == "rm -rf /tmp/x")
        #expect(row.effectiveCommand == "rm -rf /tmp/x-dry")
    }
}
