import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor @Suite("Scheduled overview audit")
struct OverviewAuditSchedulingTests {
    @Test func clockAdvancesVisibleWindowAndHiddenOverviewCancelsTimer() async {
        let clock = ManualClock()
        let store = OverviewAuditStore(clock: clock.source)
        let revision = UUID()
        var reads: [OverviewAuditWindow] = []
        let read: OverviewAuditStore.Read = { window in
            reads.append(window)
            return OverviewAuditSample(rows: [], window: window)
        }

        store.present(revision: revision, read: read)
        await eventually { reads.count == 1 && clock.pending == 1 && !store.loading }
        #expect(clock.delays == [.seconds(60)])
        clock.advance(59)
        #expect(reads.count == 1)
        clock.advance(1)
        await eventually { reads.count == 2 && clock.pending == 1 && !store.loading }
        #expect(reads.map(\.until) == [clock.now.addingTimeInterval(-60), clock.now])
        #expect(reads.allSatisfy { $0.query.first?.value == "5000" })
        #expect(reads.allSatisfy { $0.until.timeIntervalSince($0.since) == 86_400 })

        store.cancel()
        await eventually { clock.pending == 0 }
        clock.advance(120)
        store.refreshVisible()
        #expect(reads.count == 2)
        #expect(store.sample?.window == reads.last)

        store.present(revision: revision, read: read)
        await eventually { reads.count == 3 && !store.loading }
        #expect(reads.last?.until == clock.now)
        store.cancel()
        await eventually { clock.pending == 0 }
    }

    @Test func manualRefreshCoalescesAndMaintenanceSupersedesLateReplies() async {
        let clock = ManualClock()
        let store = OverviewAuditStore(clock: clock.source)
        let revision = UUID()
        let first = Suspended()
        var readCount = 0
        store.present(revision: revision) { window in
            readCount += 1
            if readCount == 1 { await first.wait() }
            return OverviewAuditSample(rows: [], window: window)
        }
        await eventually { first.started && clock.pending == 1 }
        store.refreshVisible()
        store.refreshVisible()
        await eventually { clock.pending == 1 }
        #expect(readCount == 1)

        clock.advance(5)
        store.maintenanceChanged()
        await eventually { readCount == 2 && !store.loading && clock.pending == 1 }
        #expect(store.sample?.window.until == clock.now)
        first.resume()
        for _ in 0..<5 { await Task.yield() }
        #expect(store.sample?.window.until == clock.now)

        store.cancel()
        await eventually { clock.pending == 0 }
        store.maintenanceChanged()
        #expect(store.sample == nil)
        #expect(readCount == 2)
    }

    @Test func offlineAndInstanceReplacementCannotShowEarlierResponse() async {
        let clock = ManualClock()
        let store = OverviewAuditStore(clock: clock.source)
        let first = Suspended()
        var reads = 0
        store.present(revision: UUID()) { window in
            reads += 1
            await first.wait()
            return OverviewAuditSample(rows: [], window: window)
        }
        await eventually { first.started }
        store.cancel()
        await eventually { clock.pending == 0 }
        clock.advance(110)
        #expect(reads == 1)
        store.present(revision: UUID()) { window in
            reads += 1
            return OverviewAuditSample(rows: [], window: window)
        }
        await eventually { reads == 2 && !store.loading }
        first.resume()
        for _ in 0..<5 { await Task.yield() }
        #expect(store.sample?.window.until == clock.now)
        store.cancel()
        await eventually { clock.pending == 0 }
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            await Task.yield()
        }
        #expect(condition())
    }

    @MainActor private final class Suspended {
        private var continuation: CheckedContinuation<Void, Never>?
        var started: Bool { continuation != nil }

        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor private final class ManualClock {
        private struct Waiter {
            let deadline: Date
            let continuation: CheckedContinuation<Void, any Error>
        }

        var now = Date(timeIntervalSince1970: 1_750_000_000)
        private var sleepers: [UUID: Waiter] = [:]
        private(set) var delays: [Duration] = []
        var pending: Int { sleepers.count }
        var source: OverviewAuditClock {
            OverviewAuditClock(now: { self.now }, sleep: { try await self.sleep($0) })
        }

        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
            let due = sleepers.filter { $0.value.deadline <= now }.keys
            for id in due { sleepers.removeValue(forKey: id)?.continuation.resume() }
        }

        private func sleep(_ duration: Duration) async throws {
            let id = UUID()
            let components = duration.components
            let deadline = now.addingTimeInterval(Double(components.seconds) + Double(components.attoseconds) / 1e18)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        delays.append(duration)
                        sleepers[id] = Waiter(deadline: deadline, continuation: continuation)
                    }
                }
            } onCancel: {
                Task { @MainActor in
                    self.sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }
}
