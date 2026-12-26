import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct OverviewAuditTests {
    private let begin = "2026-12-24T10:00:00.250Z"
    private let end = "2026-12-25T10:00:00.250Z"

    private func entry(_ id: Int, at ts: String, exit: Int? = 0, action: String? = "exec",
                       decision: String? = nil) -> AuditEntry {
        AuditEntry(id: String(id), ts: ts, host: "fixture", command: "fixture command",
                   exitCode: exit, durationMs: 13, riskLevel: "low", reason: nil,
                   changeId: nil, source: "fixture", action: action, outcome: nil, decision: decision,
                   decidedBy: nil, originalCommand: nil, riskUnclassified: nil)
    }

    private func time() throws -> Date {
        try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(end)
    }

    @Test func requestFreezesBothInclusiveBoundariesAndDoesNotReuseAuditFilters() throws {
        let window = OverviewAuditWindow(endingAt: try time())
        let query = Dictionary(uniqueKeysWithValues: window.query.map { ($0.name, $0.value) })
        #expect(query == ["limit": "5000", "since": begin, "until": end])
        let workbench = try #require(AuditQuery(host: "alpha", range: .month).resolved(now: try time()))
        #expect(workbench.parameters.contains(.init(name: "host", value: "alpha")))
        #expect(workbench.since != window.since)
        #expect(query["host"] == nil)
        let rows = [
            entry(1, at: "2026-12-24T10:00:00.249999Z"), entry(2, at: begin),
            entry(3, at: "2026-12-24T10:00:00.250001Z"),
            entry(4, at: "2026-12-25T10:00:00.249999Z"), entry(5, at: end),
            entry(6, at: "2026-12-25T10:00:00.250001Z"),
            entry(7, at: "2026-12-25T10:00:00Z"), entry(8, at: "invalid")
        ]
        let sample = OverviewAuditSample(rows: rows, window: window)
        #expect(sample.count == 5)
        #expect(sample.succeeded == 5)
        #expect(sample.invalidTimestamps == 1)
    }

    @Test func overFiftyAndCappedSamplesKeepAuditAndExecutionOutcomesDistinct() throws {
        let window = OverviewAuditWindow(endingAt: try time())
        let rows = (0..<75).map { entry($0, at: end) } + [
            entry(80, at: end, exit: 7), entry(81, at: end, exit: nil, decision: "rejected"),
            entry(82, at: end, action: "terminal_send"), entry(83, at: end, action: "sftp_read")
        ]
        let sample = OverviewAuditSample(rows: rows, window: window)
        #expect(sample.count == 79)
        #expect(sample.succeeded == 75)
        #expect(sample.failed == 1)
        #expect(sample.otherExecutions == 1)
        #expect(!sample.reachedLimit)

        let overCap = (0..<5_010).map { entry($0, at: end) }
        let capped = OverviewAuditSample(rows: overCap, window: window)
        #expect(capped.count == 5_000)
        #expect(capped.reachedLimit)
        #expect(capped.scope.contains(L(" 已达到上限，较早记录可能未计入。")))
        let exactlyAtCap = OverviewAuditSample(rows: Array(overCap.prefix(5_000)), window: window)
        #expect(exactlyAtCap.reachedLimit)
    }

    @Test func failedRefreshRecoversAndDoesNotShowOfflineAsZero() async throws {
        let store = OverviewAuditStore()
        let revision = UUID()
        let now = try time()
        var inputs = OverviewInputs()
        let offline = try #require(OverviewModel.build(inputs).card(.executions))
        #expect(offline.state == .offline && !offline.value.contains("0"))
        inputs.available = true
        let failed = store.refresh(revision: revision, now: now) { _ in
            throw DaemonError(message: "fixture denied", status: 500)
        }
        await failed.value
        #expect(store.sample == nil)
        inputs.auditError = store.error
        let failure = try #require(OverviewModel.build(inputs).card(.executions))
        #expect(failure.state == .failed("HTTP 500 · fixture denied"))
        #expect(!failure.value.contains("0"))

        let recovered = store.refresh(revision: revision, now: now) { OverviewAuditSample(rows: [], window: $0) }
        await recovered.value
        #expect(store.error == nil)
        inputs.auditError = store.error
        inputs.audit = store.sample
        let empty = try #require(OverviewModel.build(inputs).card(.executions))
        #expect(empty.state == .empty && empty.value.contains("0"))
    }

    @Test func olderPageCannotReplaceNewerOverviewAndReviewFiltersAreUntouched() async throws {
        let workspace = Workspace()
        workspace.seedForTest(online: false)
        let applied = AuditQuery(host: "keep-host", agent: "keep-agent", search: "keep-search")
        workspace.queryAudit(applied)
        workspace.review.audit = [entry(7, at: end)]
        let store = workspace.overviewAudit
        let oldRead = SuspendedRead()
        let now = try time()
        let firstRevision = UUID()
        let older = store.refresh(revision: firstRevision, now: now) { window in
            await oldRead.wait(for: OverviewAuditSample(rows: [self.entry(8, at: self.end)], window: window))
        }
        await oldRead.waitUntilStarted()
        let later = now.addingTimeInterval(60)
        let newer = store.refresh(revision: UUID(), now: later) { window in
            OverviewAuditSample(rows: [self.entry(9, at: self.end), self.entry(10, at: self.end)], window: window)
        }
        await newer.value
        oldRead.release()
        await older.value
        #expect(store.sample?.count == 2)
        #expect(store.sample?.window == OverviewAuditWindow(endingAt: later))
        #expect(workspace.review.auditQuery == applied)
        #expect(workspace.review.audit.map(\.id) == ["7"])
    }

    @MainActor private final class SuspendedRead {
        private var pending: CheckedContinuation<Void, Never>?
        private var started: CheckedContinuation<Void, Never>?

        func wait(for sample: OverviewAuditSample) async -> OverviewAuditSample {
            await withCheckedContinuation { continuation in
                pending = continuation
                started?.resume()
                started = nil
            }
            return sample
        }

        func waitUntilStarted() async {
            if pending != nil { return }
            await withCheckedContinuation { started = $0 }
        }

        func release() {
            pending?.resume()
            pending = nil
        }
    }
}
