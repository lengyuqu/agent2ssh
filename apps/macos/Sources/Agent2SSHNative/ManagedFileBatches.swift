import Foundation
import Observation

enum ManagedFileState: String, Sendable {
    case waiting, submitting, running, paused, succeeded, failed, unknown, cancelled

    var title: String {
        switch self {
        case .waiting: L("等待执行")
        case .submitting: L("等待服务确认…")
        case .running: L("传输中")
        case .paused: L("已暂停")
        case .succeeded: L("成功")
        case .failed: L("失败")
        case .unknown: L("结果待确认")
        case .cancelled: L("已取消")
        }
    }
}

struct ManagedFileRow: Identifiable, Sendable {
    let unit: ManagedFileUnit
    var state: ManagedFileState = .waiting
    var transfer: ManagedTransfer?
    var error: String?
    var id: UUID { unit.id }
}

/// The daemon owns the dispatched files. This native queue owns only the
/// bounded scheduling of files that have not yet been dispatched.
@MainActor @Observable
final class ManagedFileBatchRun {
    let plan: ManagedFileBatchPlan
    let concurrency: Int
    private(set) var rows: [ManagedFileRow]
    private(set) var createdDirectories = 0
    private(set) var dispatchGroup = 0
    private(set) var running = false
    private(set) var pauseRequested = false
    private(set) var error: String?
    private(set) var reconciling = false
    private var abandoned = false
    private(set) var pausingFiles: Set<UUID> = []
    private(set) var cancelRequested = false

    init(plan: ManagedFileBatchPlan, concurrency: Int) {
        self.plan = plan
        self.concurrency = max(1, min(3, concurrency))
        self.rows = plan.files.map { ManagedFileRow(unit: $0) }
    }

    var completed: Int { rows.filter { $0.state == .succeeded }.count + createdDirectories }
    var activeCount: Int { rows.filter { $0.state == .running || $0.state == .submitting }.count }
    var hasUnknown: Bool { rows.contains { $0.state == .unknown } }
    var hasPending: Bool {
        (!cancelRequested && createdDirectories < plan.directories.count) || rows.contains { [.waiting, .failed, .paused].contains($0.state) }
    }
    var canContinue: Bool { !running && !reconciling && hasPending && !hasUnknown && !abandoned }

    func start(workspace: Workspace) {
        guard !running, !reconciling, !abandoned, !hasUnknown, hasPending,
              workspace.available, workspace.hostRevision == plan.revision else { return }
        for index in rows.indices where rows[index].state == .paused || rows[index].state == .failed {
            rows[index].state = .waiting
            rows[index].error = nil
        }
        pausingFiles.removeAll()
        launch(workspace: workspace)
    }

    private func launch(workspace: Workspace) {
        pauseRequested = false
        cancelRequested = false
        error = nil
        running = true
        Task { await execute(workspace: workspace) }
    }

    func pauseFile(_ id: UUID) {
        guard running, rows.contains(where: { $0.id == id && [.running, .submitting].contains($0.state) }) else { return }
        pausingFiles.insert(id)
    }

    func resumeFile(_ id: UUID, workspace: Workspace) {
        guard !abandoned, !hasUnknown, !reconciling, !pauseRequested, !cancelRequested, workspace.available, workspace.hostRevision == plan.revision,
              let index = rows.firstIndex(where: { $0.id == id && [.paused, .failed].contains($0.state) }) else { return }
        pausingFiles.remove(id)
        rows[index].state = .waiting
        rows[index].error = nil
        if !running { launch(workspace: workspace) }
    }

    func pause() {
        guard running else { return }
        pauseRequested = true
    }

    func cancelRemaining() {
        cancelRequested = true
        for index in rows.indices where rows[index].state == .waiting {
            rows[index].state = .cancelled
        }
    }

    func stopScheduling() {
        abandoned = true
    }

    private func execute(workspace: Workspace) async {
        defer {
            running = false
            workspace.refreshBatchDestination(plan)
        }
        do {
            try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
            // Create parents in order before dispatching files. An uncertain
            // directory response is never blindly retried as an exclusive mkdir.
            while createdDirectories < plan.directories.count {
                guard !pauseRequested, !cancelRequested, !abandoned, workspace.hostRevision == plan.revision else { return }
                if try await createNextDirectory(workspace: workspace) { createdDirectories += 1 }
                else { return }
            }
            while !pauseRequested && !cancelRequested && !abandoned && !hasUnknown,
                  workspace.hostRevision == plan.revision,
                  let first = rows.firstIndex(where: { $0.state == .waiting }) {
                let size = ManagedFileBatchPlan.dispatchGroupSize
                let start = first / size * size
                let group = start ..< min(start + size, rows.count)
                dispatchGroup = first / size + 1
                let workers = (0..<min(concurrency, group.count)).map { _ in
                    Task { @MainActor in await worker(group: group, workspace: workspace) }
                }
                for worker in workers { await worker.value }
            }
            if workspace.hostRevision != plan.revision { error = L("服务实例已变化，结果待确认。") }
        } catch {
            self.error = error.localizedDescription
            // Directory failure invalidates the plan's parent structure. Do
            // not rebuild it implicitly with different collision decisions.
            let failure = error as? DaemonError
            if failure?.status != 429 || failure?.sftpRetryAfterSecs == nil { abandoned = true }
        }
    }

    private func createNextDirectory(workspace: Workspace) async throws -> Bool {
        var waits = 0
        while !pauseRequested && !cancelRequested && !abandoned && workspace.hostRevision == plan.revision {
            do {
                try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
                if pauseRequested || cancelRequested || abandoned { return false }
                try await ManagedFilePlanner.createDirectory(workspace: workspace, endpoint: plan.destination,
                    path: plan.directories[createdDirectories], revision: plan.revision)
                return true
            } catch let failure as DaemonError {
                guard failure.kind == .response, failure.status == 429, waits < 3,
                      let delay = failure.sftpRetryAfterSecs, (1...300).contains(delay) else { throw failure }
                waits += 1
                if try await !waitForRateLimit(delay, workspace: workspace) { return false }
            }
        }
        return false
    }

    private func waitForRateLimit(_ delay: Int, workspace: Workspace, fileId: UUID? = nil) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(delay)
        while ContinuousClock.now < deadline {
            guard !pauseRequested, !cancelRequested, !abandoned, workspace.hostRevision == plan.revision,
                  fileId.map({ !pausingFiles.contains($0) }) ?? true else { return false }
            try await Task.sleep(for: .milliseconds(250))
        }
        return !pauseRequested && !cancelRequested && !abandoned && workspace.hostRevision == plan.revision &&
            (fileId.map { !pausingFiles.contains($0) } ?? true)
    }

    private func worker(group: Range<Int>, workspace: Workspace) async {
        while !pauseRequested && !cancelRequested && !abandoned && !hasUnknown && workspace.hostRevision == plan.revision {
            guard let index = group.first(where: { rows[$0].state == .waiting }) else { return }
            let previous = rows[index].transfer
            rows[index].state = .submitting
            let unit = rows[index].unit
            do {
                try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
                if pauseRequested || cancelRequested || abandoned {
                    rows[index].state = cancelRequested ? .cancelled : .waiting
                    return
                }
                if pausingFiles.contains(unit.id) {
                    rows[index].state = .paused
                    pausingFiles.remove(unit.id)
                    continue
                }
                let row = try await dispatch(unit: unit, previous: previous, workspace: workspace)
                apply(row, at: index)
                await observe(index: index, workspace: workspace)
            } catch {
                if error is CancellationError, pauseRequested || cancelRequested || abandoned || pausingFiles.contains(unit.id) {
                    let individualPause = pausingFiles.remove(unit.id) != nil
                    rows[index].state = cancelRequested ? .cancelled : (individualPause || previous != nil ? .paused : .waiting)
                } else if let daemon = error as? DaemonError, daemon.kind == .resultUnknown {
                    // The reservation may have succeeded. Query this receipt,
                    // never manufacture a second file transfer.
                    if let row = await recover(id: unit.id, workspace: workspace) {
                        apply(row, at: index)
                        await observe(index: index, workspace: workspace)
                    } else {
                        markUnknown(index: index, error: error)
                    }
                } else if previous != nil, (error as? DaemonError)?.status == 409,
                          let row = await recover(id: unit.id, workspace: workspace) {
                    apply(row, at: index)
                    await observe(index: index, workspace: workspace)
                } else {
                    rows[index].state = .failed
                    rows[index].error = error.localizedDescription
                }
            }
        }
    }

    private func dispatch(unit: ManagedFileUnit, previous: ManagedTransfer?,
                          workspace: Workspace) async throws -> ManagedTransfer {
        var waits = 0
        while true {
            if pauseRequested || cancelRequested || abandoned || pausingFiles.contains(unit.id) {
                throw CancellationError()
            }
            do {
                if let previous, previous.id == unit.id, previous.canResume {
                    return try await workspace.sharedPost(ManagedTransfer.self,
                        "/transfers/\(unit.id.uuidString)/resume", capability: "sftp.managed_transfers",
                        revision: plan.revision, timeout: 600)
                }
                let transfer = try await workspace.sharedPost(ManagedTransfer.self, "/transfers",
                    capability: "sftp.managed_transfers", revision: plan.revision, body: unit.request, timeout: 600)
                if workspace.remoteServiceName != nil && (transfer.id != unit.id || transfer.host != unit.request.host
                    || transfer.operation.path != unit.request.path
                    || transfer.operation.destinationHost != unit.request.destinationHost
                    || transfer.operation.destinationPath != unit.request.destinationPath) {
                    throw DaemonError(message: L("无法核对服务返回的传输回执。"), kind: .resultUnknown)
                }
                return transfer
            } catch var failure as DaemonError {
                if failure.code == "remote_unavailable" {
                    failure.kind = .resultUnknown
                    throw failure
                }
                // A marked 429 is emitted only before the server reserves a
                // transfer. It is the only start error we may retry.
                guard failure.kind == .response, failure.status == 429, waits < 3,
                      let delay = failure.sftpRetryAfterSecs, (1...300).contains(delay) else { throw failure }
                waits += 1
                guard try await waitForRateLimit(delay, workspace: workspace, fileId: unit.id) else { throw CancellationError() }
                try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
            }
        }
    }

    private func recover(id: UUID, workspace: Workspace) async -> ManagedTransfer? {
        for _ in 0..<8 {
            guard workspace.hostRevision == plan.revision, !abandoned else { return nil }
            if let row = try? await workspace.sharedGet(ManagedTransfer.self, "/transfers/\(id.uuidString)",
                capability: "sftp.managed_transfers", revision: plan.revision) { return row }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    private func observe(index: Int, workspace: Workspace) async {
        var pauseSent = false
        var failures = 0
        let id = rows[index].id
        while rows[index].state == .running && !abandoned {
            guard workspace.hostRevision == plan.revision else {
                markUnknown(index: index, error: DaemonError(message: L("服务实例已变化，结果待确认。")))
                return
            }
            do {
                if (pauseRequested || pausingFiles.contains(id)) && !pauseSent {
                    let response = try await workspace.sharedPost(ManagedTransfer.self,
                        "/transfers/\(id.uuidString)/pause", capability: "sftp.managed_transfers",
                        revision: plan.revision)
                    pauseSent = true
                    apply(response, at: index)
                } else {
                    let response = try await workspace.sharedGet(ManagedTransfer.self, "/transfers/\(id.uuidString)",
                        capability: "sftp.managed_transfers", revision: plan.revision)
                    apply(response, at: index)
                }
                failures = 0
            } catch {
                failures += 1
                if failures >= 8 {
                    markUnknown(index: index, error: error)
                    return
                }
            }
            if rows[index].state == .running { try? await Task.sleep(for: .milliseconds(350)) }
        }
    }

    private func apply(_ transfer: ManagedTransfer, at index: Int) {
        rows[index].transfer = transfer
        rows[index].state = ManagedFileState(rawValue: transfer.status) ?? .unknown
        rows[index].error = transfer.error
        if rows[index].state != .running { pausingFiles.remove(transfer.id) }
    }

    private func markUnknown(index: Int, error: any Error) {
        rows[index].state = .unknown
        rows[index].error = error.localizedDescription
        // There may still be an active channel: do not release this slot to
        // dispatch another file and exceed the chosen concurrency.
    }

    func reconcile(workspace: Workspace) async {
        guard hasUnknown, !running, !reconciling, workspace.hostRevision == plan.revision else { return }
        reconciling = true
        defer { reconciling = false }
        for index in rows.indices where rows[index].state == .unknown {
            if let row = await recover(id: rows[index].id, workspace: workspace) {
                apply(row, at: index)
                if rows[index].state == .running {
                    running = true
                    await observe(index: index, workspace: workspace)
                    running = false
                }
            }
        }
    }
}

@MainActor @Observable
final class ManagedFileBatches {
    private(set) var runs: [ManagedFileBatchRun] = []

    @discardableResult
    func start(_ plan: ManagedFileBatchPlan, concurrency: Int, workspace: Workspace) -> ManagedFileBatchRun {
        if let previous = runs.first(where: { $0.plan.id == plan.id }) { return previous }
        let run = ManagedFileBatchRun(plan: plan, concurrency: concurrency)
        runs.insert(run, at: 0)
        run.start(workspace: workspace)
        return run
    }

    func remove(_ run: ManagedFileBatchRun) {
        guard !run.running, !run.reconciling else { return }
        runs.removeAll { $0 === run }
    }

    func stopScheduling() { runs.forEach { $0.stopScheduling() } }
}
