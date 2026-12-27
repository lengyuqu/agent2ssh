import Foundation
import Observation

/// The overview samples the newest rows from one bounded, inclusive window.
/// GET /audit returns a plain array and has no cursor or total count.
struct OverviewAuditWindow: Equatable, Sendable {
    static let limit = 5_000
    let since: Date
    let until: Date

    init(endingAt now: Date) {
        // Match the millisecond precision of the timestamps sent over HTTP.
        let milliseconds = (now.timeIntervalSince1970 * 1_000).rounded(.down)
        until = Date(timeIntervalSince1970: milliseconds / 1_000)
        since = until.addingTimeInterval(-86_400)
    }

    var query: [URLQueryItem] {
        let formatter = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return [
            URLQueryItem(name: "limit", value: String(Self.limit)),
            URLQueryItem(name: "since", value: formatter.format(since)),
            URLQueryItem(name: "until", value: formatter.format(until))
        ]
    }
}

struct OverviewAuditSample: Equatable, Sendable {
    let window: OverviewAuditWindow
    let count: Int
    let succeeded: Int
    let failed: Int
    let otherExecutions: Int
    let invalidTimestamps: Int
    let reachedLimit: Bool

    init(rows: [AuditEntry], window: OverviewAuditWindow) {
        self.window = window
        reachedLimit = rows.count >= OverviewAuditWindow.limit
        let precise = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let seconds = Date.ISO8601FormatStyle()
        var count = 0
        var succeeded = 0
        var failed = 0
        var other = 0
        var invalid = 0
        for row in rows.prefix(OverviewAuditWindow.limit) {
            guard let date = (try? precise.parse(row.ts)) ?? (try? seconds.parse(row.ts)) else {
                invalid += 1
                continue
            }
            guard date >= window.since, date <= window.until else { continue }
            count += 1
            // Older rows can lack an action. Preserve their execution result
            // when available, and keep PTY writes out of execution outcomes.
            guard (row.action == "exec" || row.action == nil), !row.terminalInput else { continue }
            switch row.result {
            case "success": succeeded += 1
            case "error": failed += 1
            default: other += 1
            }
        }
        self.count = count
        self.succeeded = succeeded
        self.failed = failed
        otherExecutions = other
        invalidTimestamps = invalid
    }

    var scope: String {
        var text = OverviewAuditSample.scope(for: window)
        if reachedLimit { text += L(" 已达到上限，较早记录可能未计入。") }
        if invalidTimestamps > 0 { text += L(" 已略过 \(invalidTimestamps) 条时间无效的记录。") }
        return text
    }

    static func scope(for window: OverviewAuditWindow) -> String {
        let since = window.since.formatted(date: .numeric, time: .standard)
        let until = window.until.formatted(date: .numeric, time: .standard)
        return L("过去 24 小时：\(since) 至 \(until)（最多 \(OverviewAuditWindow.limit) 条）")
    }
}

struct OverviewAuditClock {
    let now: @MainActor () -> Date
    let sleep: @MainActor (Duration) async throws -> Void

    static let live = OverviewAuditClock(now: { .now }, sleep: { try await Task.sleep(for: $0) })
}

@MainActor @Observable
final class OverviewAuditStore {
    typealias Read = @MainActor (OverviewAuditWindow) async throws -> OverviewAuditSample

    static let refreshInterval: Duration = .seconds(60)
    private(set) var sample: OverviewAuditSample?
    private(set) var requestedWindow: OverviewAuditWindow?
    private(set) var loading = false
    private(set) var error: String?
    @ObservationIgnored private let clock: OverviewAuditClock
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var timerGeneration = UUID()
    @ObservationIgnored private var presented: (revision: UUID, read: Read)?

    init(clock: OverviewAuditClock = .live) {
        self.clock = clock
    }

    isolated deinit {
        task?.cancel()
        timer?.cancel()
    }

    func present(revision: UUID, read: @escaping Read) {
        guard presented?.revision != revision else { return }
        cancel()
        presented = (revision, read)
        refreshVisible()
    }

    func refreshVisible() {
        guard let presented else { return }
        if !loading {
            refresh(revision: presented.revision, now: clock.now(), read: presented.read)
        }
        schedule()
    }

    func maintenanceChanged() {
        sample = nil
        requestedWindow = nil
        error = nil
        cancelRead()
        refreshVisible()
    }

    private func schedule() {
        timer?.cancel()
        let token = UUID()
        timerGeneration = token
        let clock = clock
        timer = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do { try await clock.sleep(Self.refreshInterval) } catch { return }
            guard let self, self.timerGeneration == token, !Task.isCancelled else { return }
            self.timer = nil
            self.refreshVisible()
        }
    }

    @discardableResult
    func refresh(revision: UUID, now: Date = .now, read: @escaping Read) -> Task<Void, Never> {
        if self.revision != revision { sample = nil }
        self.revision = revision
        cancelRead()
        let generation = self.generation
        let window = OverviewAuditWindow(endingAt: now)
        requestedWindow = window
        loading = true
        error = nil
        let request = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let result = try await read(window)
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.sample = result
                self.finishRead()
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.error = error.localizedDescription
                self.finishRead()
            }
        }
        task = request
        return request
    }

    private func finishRead() {
        task = nil
        loading = false
    }

    private func cancelRead() {
        generation = UUID()
        task?.cancel()
        finishRead()
    }

    func reset() {
        cancel()
        revision = nil
        sample = nil
        requestedWindow = nil
        error = nil
    }

    func cancel() {
        presented = nil
        timerGeneration = UUID()
        timer?.cancel()
        timer = nil
        cancelRead()
    }
}

extension Workspace {
    func showOverviewAudit(revision: UUID?) {
        guard let revision, available, hostRevision == revision,
              remoteServiceName == nil || remoteOverviewAuditAvailable else {
            overviewAudit.cancel()
            return
        }
        overviewAudit.present(revision: revision) { [weak self] window in
            guard let self else { throw CancellationError() }
            return try await self.fetchOverviewAudit(window, revision: revision)
        }
    }

    func refreshOverviewAudit() {
        overviewAudit.refreshVisible()
    }
}
