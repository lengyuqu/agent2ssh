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
    @ObservationIgnored private weak var recovery: DirectoryQueueRecovery?
    @ObservationIgnored private var checkpoint: DirectoryQueueProgress?
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var reservedSlots = 0

    init(plan: ManagedFileBatchPlan, concurrency: Int) {
        self.plan = plan
        self.concurrency = max(1, min(3, concurrency))
        self.rows = plan.files.map { ManagedFileRow(unit: $0) }
    }

    func bindRecovery(_ recovery: DirectoryQueueRecovery, checkpoint: DirectoryQueueProgress?) {
        self.recovery = recovery
        self.checkpoint = checkpoint
    }

    func restore(_ checked: CheckedManagedDirectory) {
        restored = true
        reservedSlots = checked.reservedSlots
        createdDirectories = checked.progress.directoriesCompleted
        cancelRequested = checked.progress.cancelled
        for index in rows.indices {
            if let receipt = checked.receipts[rows[index].id] {
                rows[index].transfer = receipt
                rows[index].state = ManagedFileState(rawValue: receipt.status) ?? .unknown
            } else {
                switch checked.progress[index] {
                case .waiting: rows[index].state = .waiting
                case .sent, .unknown: rows[index].state = .unknown
                case .succeeded: rows[index].state = .succeeded
                case .cancelled: rows[index].state = .cancelled
                }
            }
        }
    }

    func storageFailed(_ failure: any Error) {
        error = failure.localizedDescription
        abandoned = true
    }

    private func persist(_ change: (inout DirectoryQueueProgress) -> Void) throws {
        guard var checkpoint, let recovery else { return }
        change(&checkpoint)
        do {
            try recovery.save(checkpoint)
            self.checkpoint = checkpoint
        } catch {
            storageFailed(error)
            throw error
        }
    }

    private func persistState(_ state: DirectoryQueueProgress.State, at index: Int) {
        guard checkpoint?[index] != state else { return }
        try? persist { $0[index] = state }
    }

    private var recoveryBlocked: Bool {
        restored ? reservedSlots >= concurrency : hasUnknown
    }

    var completed: Int { rows.filter { $0.state == .succeeded }.count + createdDirectories }
    var activeCount: Int { rows.filter { $0.state == .running || $0.state == .submitting }.count }
    var hasUnknown: Bool { rows.contains { $0.state == .unknown } }
    var hasPending: Bool {
        !cancelRequested && (createdDirectories < plan.directories.count || rows.contains { [.waiting, .failed, .paused].contains($0.state) })
    }
    var canContinue: Bool { !running && !reconciling && hasPending && !recoveryBlocked && !abandoned }

    func start(workspace: Workspace) {
        guard canContinue,
              workspace.available, workspace.hostRevision == plan.revision else { return }
        for index in rows.indices where rows[index].state == .paused || rows[index].state == .failed {
            rows[index].state = .waiting
            rows[index].error = nil
        }
        pausingFiles.removeAll()
        launch(workspace: workspace)
    }

    private func launch(workspace: Workspace) {
        if checkpoint?.paused == true {
            do { try persist { $0.paused = false } }
            catch { return }
        }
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
        guard !abandoned, !recoveryBlocked, !reconciling, !pauseRequested, !cancelRequested, workspace.available, workspace.hostRevision == plan.revision,
              let index = rows.firstIndex(where: { $0.id == id && [.paused, .failed].contains($0.state) }) else { return }
        pausingFiles.remove(id)
        rows[index].state = .waiting
        rows[index].error = nil
        if !running { launch(workspace: workspace) }
    }

    func pause() {
        guard running else { return }
        pauseRequested = true
        try? persist { $0.paused = true }
    }

    func cancelRemaining() {
        cancelRequested = true
        let remaining = rows.indices.filter { rows[$0].state == .waiting }
        try? persist {
            $0.cancelled = true
            for index in remaining { $0[index] = .cancelled }
        }
        for index in remaining { rows[index].state = .cancelled }
    }

    func stopScheduling() {
        closed = true
        abandoned = true
        if !running && !reconciling { recovery?.release(plan.id) }
    }

    private func removeCompletedCheckpoint() {
        guard !abandoned, !hasPending, !hasUnknown, activeCount == 0,
              let checkpoint, checkpoint.unresolved == 0, let recovery else { return }
        do {
            try recovery.discard(plan.id)
            self.checkpoint = nil
        } catch { storageFailed(error) }
    }

    private func execute(workspace: Workspace) async {
        defer {
            running = false
            removeCompletedCheckpoint()
            if closed { recovery?.release(plan.id) }
            workspace.refreshBatchDestination(plan)
        }
        do {
            try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
            // Create parents in order before dispatching files. An uncertain
            // directory response is never blindly retried as an exclusive mkdir.
            while createdDirectories < plan.directories.count {
                guard !pauseRequested, !cancelRequested, !abandoned, workspace.hostRevision == plan.revision else { return }
                guard try await createNextDirectory(workspace: workspace) else { return }
                createdDirectories += 1
                try persist {
                    $0.directoriesCompleted = createdDirectories
                    $0.directorySent = false
                }
            }
            while !pauseRequested && !cancelRequested && !abandoned && !recoveryBlocked,
                  workspace.hostRevision == plan.revision,
                  let first = rows.firstIndex(where: { $0.state == .waiting }) {
                let size = ManagedFileBatchPlan.dispatchGroupSize
                let start = first / size * size
                let group = start ..< min(start + size, rows.count)
                dispatchGroup = first / size + 1
                let workers = (0..<min(concurrency - reservedSlots, group.count)).map { _ in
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
                try persist {
                    $0.serviceInstance = workspace.directoryQueueInstance
                    $0.directorySent = true
                }
                try await ManagedFilePlanner.createDirectory(workspace: workspace, endpoint: plan.destination,
                    path: plan.directories[createdDirectories], revision: plan.revision)
                return true
            } catch let failure as DaemonError {
                guard failure.kind == .response, failure.status == 429, waits < 3,
                      let delay = failure.sftpRetryAfterSecs, (1...300).contains(delay) else { throw failure }
                try persist { $0.directorySent = false }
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
        while !pauseRequested && !cancelRequested && !abandoned && !recoveryBlocked && workspace.hostRevision == plan.revision {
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
                let row = try await dispatch(unit: unit, previous: previous, index: index, workspace: workspace)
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

    private func dispatch(unit: ManagedFileUnit, previous: ManagedTransfer?, index: Int,
                          workspace: Workspace) async throws -> ManagedTransfer {
        var waits = 0
        while true {
            if pauseRequested || cancelRequested || abandoned || pausingFiles.contains(unit.id) {
                throw CancellationError()
            }
            do {
                let wasSent = checkpoint?[index] == .sent
                try persist {
                    $0.serviceInstance = workspace.directoryQueueInstance
                    $0[index] = .sent
                }
                let transfer: ManagedTransfer
                if let previous, previous.id == unit.id, previous.canResume {
                    transfer = try await workspace.sharedPost(ManagedTransfer.self,
                        "/transfers/\(unit.id.uuidString)/resume", capability: "sftp.managed_transfers",
                        revision: plan.revision, timeout: 600)
                } else {
                    do {
                        transfer = try await workspace.sharedPost(ManagedTransfer.self, "/transfers",
                            capability: "sftp.managed_transfers", revision: plan.revision, body: unit.request, timeout: 600)
                    } catch let failure as DaemonError where !wasSent && failure.kind == .response &&
                        failure.status == 429 && failure.sftpRetryAfterSecs != nil {
                        try persist { $0[index] = .waiting }
                        throw failure
                    }
                }
                if !Self.matches(transfer, unit: unit) {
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

    static func matches(_ receipt: ManagedTransfer, unit: ManagedFileUnit) -> Bool {
        let request = unit.request
        return receipt.id == unit.id && receipt.host == request.host && receipt.terminalId == nil &&
            receipt.operation.operation == request.operation &&
            Data(receipt.operation.path.utf8) == Data(request.path.utf8) &&
            receipt.operation.localPath.map { Data($0.utf8) } == request.localPath.map { Data($0.utf8) } &&
            receipt.operation.destinationHost == request.destinationHost &&
            receipt.operation.destinationPath.map { Data($0.utf8) } == request.destinationPath.map { Data($0.utf8) }
    }

    private func recover(id: UUID, workspace: Workspace) async -> ManagedTransfer? {
        guard let unit = rows.first(where: { $0.id == id })?.unit else { return nil }
        for _ in 0..<8 {
            guard workspace.hostRevision == plan.revision, !abandoned else { return nil }
            if let row = try? await workspace.sharedGet(ManagedTransfer.self, "/transfers/\(id.uuidString)",
                capability: "sftp.managed_transfers", revision: plan.revision),
               Self.matches(row, unit: unit) { return row }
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
        guard Self.matches(transfer, unit: rows[index].unit) else {
            markUnknown(index: index, error: DaemonError(message: L("无法核对服务返回的传输回执。")))
            return
        }
        rows[index].transfer = transfer
        rows[index].state = ManagedFileState(rawValue: transfer.status) ?? .unknown
        rows[index].error = transfer.error
        switch rows[index].state {
        case .succeeded: persistState(.succeeded, at: index)
        case .unknown: persistState(.unknown, at: index)
        case .cancelled: persistState(.cancelled, at: index)
        default: break
        }
        if rows[index].state != .running { pausingFiles.remove(transfer.id) }
    }

    private func markUnknown(index: Int, error: any Error) {
        if restored && rows[index].state != .unknown { reservedSlots += 1 }
        rows[index].state = .unknown
        persistState(.unknown, at: index)
        rows[index].error = error.localizedDescription
        // There may still be an active channel: do not release this slot to
        // dispatch another file and exceed the chosen concurrency.
    }

    func reconcile(workspace: Workspace) async {
        guard hasUnknown, !running, !reconciling, workspace.hostRevision == plan.revision else { return }
        reconciling = true
        defer {
            reconciling = false
            removeCompletedCheckpoint()
            if closed { recovery?.release(plan.id) }
        }
        for index in rows.indices where rows[index].state == .unknown {
            if let row = await recover(id: rows[index].id, workspace: workspace) {
                apply(row, at: index)
                if rows[index].state != .unknown { reservedSlots = max(0, reservedSlots - 1) }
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
    let recovery = ManagedDirectoryRecovery()

    @discardableResult
    func start(_ plan: ManagedFileBatchPlan, concurrency: Int, workspace: Workspace) -> ManagedFileBatchRun {
        if let previous = runs.first(where: { $0.plan.id == plan.id }) { return previous }
        let run = ManagedFileBatchRun(plan: plan, concurrency: concurrency)
        guard plan.preview == nil else {
            run.storageFailed(DirectoryQueueIssue.stale)
            return run
        }
        runs.insert(run, at: 0)
        do {
            guard workspace.matchesDirectoryQueueProfile else { throw DirectoryQueueIssue.stale }
            if plan.itemCount > 0 {
                let recovery = workspace.directoryQueueRecovery
                let checkpoint = try recovery.start(id: plan.id, plan: .managed(
                    SavedManagedDirectory(plan, concurrency: concurrency)),
                    serviceInstance: workspace.directoryQueueInstance)
                run.bindRecovery(recovery, checkpoint: checkpoint)
            }
            run.start(workspace: workspace)
        } catch { run.storageFailed(error) }
        return run
    }

    func restore(_ checked: CheckedManagedDirectory, concurrency: Int, workspace: Workspace) {
        let plan = checked.plan
        let store = workspace.directoryQueueRecovery
        guard workspace.hostRevision == plan.revision, store.activate(plan.id) else { return }
        let run = ManagedFileBatchRun(plan: plan, concurrency: concurrency)
        run.bindRecovery(store, checkpoint: checked.progress)
        run.restore(checked)
        runs.insert(run, at: 0)
        run.start(workspace: workspace)
    }

    func remove(_ run: ManagedFileBatchRun, workspace: Workspace) {
        guard !run.running, !run.reconciling else { return }
        do {
            try workspace.directoryQueueRecovery.discard(run.plan.id)
            runs.removeAll { $0 === run }
        } catch { run.storageFailed(error) }
    }

    func stopScheduling() {
        runs.forEach { $0.stopScheduling() }
        runs.removeAll()
    }
}
