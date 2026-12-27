import Foundation
import Observation

struct CheckedManagedDirectory {
    let plan: ManagedFileBatchPlan
    let progress: DirectoryQueueProgress
    let receipts: [UUID: ManagedTransfer]
    let reservedSlots: Int
    let hasLiveReceipt: Bool

    var canContinue: Bool {
        !progress.cancelled && !hasLiveReceipt &&
            (progress.waiting > 0 || receipts.values.contains(where: \.canResume) ||
             progress.directoriesCompleted < plan.directories.count)
    }
}

@MainActor @Observable
final class ManagedDirectoryRecovery {
    private(set) var checking: Set<UUID> = []
    private(set) var checks: [UUID: CheckedManagedDirectory] = [:]
    private(set) var errors: [UUID: String] = [:]

    func inspect(_ id: UUID, workspace: Workspace, continuing: Bool = false) async {
        let store = workspace.directoryQueueRecovery
        guard let queue = store.saved.first(where: { $0.id == id }),
              case let .managed(saved) = queue.record.plan,
              checking.insert(id).inserted else { return }
        defer { checking.remove(id) }
        checks[id] = nil
        errors[id] = nil
        do {
            guard let revision = workspace.hostRevision, workspace.matchesDirectoryQueueProfile,
                  workspace.supportsShared("sftp.managed_transfers") else { throw DirectoryQueueIssue.stale }
            let plan = try saved.resolve(id: id, workspace: workspace, revision: revision)
            try await workspace.verifySharedHostRoutes(plan.routes, revision: revision, strict: true)
            var progress = queue.progress
            var receipts: [UUID: ManagedTransfer] = [:]
            var reservedSlots = 0
            var hasLiveReceipt = false
            let instance = workspace.directoryQueueInstance
            let sameInstance = progress.serviceInstance == nil || instance == nil || progress.serviceInstance == instance
            for index in plan.files.indices where [.sent, .unknown].contains(progress[index]) {
                let unit = plan.files[index]
                let result = try await readReceipt(unit, workspace: workspace, revision: revision)
                if let receipt = result.receipt {
                    switch receipt.status {
                    case "succeeded": progress[index] = .succeeded
                    case "cancelled": progress[index] = .cancelled
                    case "running", "active", "submitting": hasLiveReceipt = true
                    case "paused", "failed": break
                    default: progress[index] = .unknown
                    }
                    receipts[unit.id] = receipt
                } else if result.previousStatus == .succeeded {
                    progress[index] = .succeeded
                } else {
                    progress[index] = .unknown
                    if sameInstance { reservedSlots += 1 }
                }
            }
            guard store.saved.contains(where: { $0.id == id }), workspace.hostRevision == revision else {
                throw DirectoryQueueIssue.stale
            }
            try store.save(progress)
            // Disk receipts already settle attempted files even if the target
            // verification later finds a stale directory.
            guard !progress.directorySent else { throw DirectoryQueueIssue.uncertainDirectory }
            if !progress.cancelled && !hasLiveReceipt &&
                (progress.waiting > 0 || receipts.values.contains(where: \.canResume) ||
                 progress.directoriesCompleted < plan.directories.count) {
                try await validateTargets(saved, plan: plan, progress: progress, receipts: receipts, workspace: workspace)
            }
            try await workspace.verifySharedHostRoutes(plan.routes, revision: revision, strict: true)
            guard workspace.hostRevision == revision,
                  let current = store.saved.first(where: { $0.id == id }),
                  current.progress.matches(queue.record) else { throw DirectoryQueueIssue.stale }
            let checked = CheckedManagedDirectory(plan: plan, progress: progress, receipts: receipts,
                reservedSlots: min(saved.concurrency, reservedSlots), hasLiveReceipt: hasLiveReceipt)
            checks[id] = checked
            if !current.needsAttention {
                try store.discard(id)
                return
            }
            if continuing && checked.canContinue && checked.reservedSlots < saved.concurrency {
                workspace.managedFileBatches.restore(checked, concurrency: saved.concurrency, workspace: workspace)
            }
        } catch { errors[id] = error.localizedDescription }
    }

    func discard(_ id: UUID, workspace: Workspace) {
        guard !checking.contains(id) else { return }
        do {
            try workspace.directoryQueueRecovery.discard(id)
            checks[id] = nil
            errors[id] = nil
        } catch { errors[id] = error.localizedDescription }
    }

    private func readReceipt(_ unit: ManagedFileUnit, workspace: Workspace,
                             revision: UUID) async throws
        -> (receipt: ManagedTransfer?, previousStatus: DirectoryTransferReceipt.Status?) {
        do {
            let receipt = try await workspace.sharedGet(ManagedTransfer.self, "/transfers/\(unit.id.uuidString)",
                capability: "sftp.managed_transfers", revision: revision)
            return (ManagedFileBatchRun.matches(receipt, unit: unit) ? receipt : nil, nil)
        } catch let failure as DaemonError where failure.status == 404 {
            let previous = failure.code == "transfer_result_unavailable" ? failure.transferPreviousStatus : nil
            return (nil, previous)
        }
    }

    private func validateTargets(_ saved: SavedManagedDirectory, plan: ManagedFileBatchPlan,
                                 progress: DirectoryQueueProgress, receipts: [UUID: ManagedTransfer],
                                 workspace: Workspace) async throws {
        let revision = plan.revision
        var source = DirectoryQueuePathInspection { path in
            try await ManagedFilePlanner.list(workspace: workspace, endpoint: plan.source,
                                              path: path, revision: revision, resolve: true)
        }
        let names = try plan.destination.route == nil ? DirectoryQueuePathInspection.localNames(plan.destinationDirectory)
            : DirectoryTargetNames(local: false)
        var target = DirectoryQueuePathInspection(keys: names) { path in
            try await ManagedFilePlanner.list(workspace: workspace, endpoint: plan.destination,
                                              path: path, revision: revision, resolve: true)
        }
        try await target.requireDirectory(plan.destinationDirectory)
        for directory in saved.directories.prefix(progress.directoriesCompleted) {
            try await target.requireDirectory(directory)
        }
        var pendingDirectories = Set<Data>()
        for directory in saved.directories.dropFirst(progress.directoriesCompleted) {
            if !pendingDirectories.contains(Data(FilePath.parent(directory).utf8)),
               try await target.entry(directory) != nil { throw DirectoryQueueIssue.stale }
            pendingDirectories.insert(Data(directory.utf8))
        }
        for (index, file) in saved.files.enumerated() where progress[index] == .waiting || receipts[file.id]?.canResume == true {
            guard let actual = try await source.entry(file.sourcePath), actual.kind == .regular,
                  file.size.map({ actual.size == $0 }) ?? true,
                  file.directoryCopy?.source.map({ FileVersionHint(actual) == $0 }) ?? true else {
                throw DirectoryQueueIssue.stale
            }
            if pendingDirectories.contains(Data(FilePath.parent(file.targetPath).utf8)) { continue }
            let existing = try await target.entry(file.targetPath)
            if file.replace {
                guard let existing, existing.kind == .regular,
                      file.expectedDestination.map({ ManagedTransferRequest.DestinationHint(existing) == $0 }) ?? true,
                      file.directoryCopy?.destination.map({ FileVersionHint(existing) == $0 }) ?? true,
                      file.expectedDestination != nil || file.directoryCopy?.overwriteHash != nil ||
                      file.directoryCopy?.destination != nil else { throw DirectoryQueueIssue.stale }
            } else if existing != nil {
                throw DirectoryQueueIssue.stale
            }
        }
    }
}
