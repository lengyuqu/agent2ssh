import SwiftUI

struct ManagedDirectoryRecoveryView: View {
    let workspace: Workspace

    private var recovery: ManagedDirectoryRecovery { workspace.managedFileBatches.recovery }

    var body: some View {
        let rows = workspace.directoryQueueRecovery.saved.filter {
            if case .managed = $0.record.plan { return true }
            return false
        }
        if !rows.isEmpty || workspace.directoryQueueRecovery.issue != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("可恢复的目录队列")).font(.headline)
                ForEach(rows) { queue in
                    if case let .managed(plan) = queue.record.plan {
                        DirectoryQueueRecoveryRow(queue: queue, prefix: "managed-directory-recovery",
                            location: plan.source.title + " → " + plan.destination.title,
                            checking: recovery.checking.contains(queue.id),
                            ready: workspace.supportsShared("sftp.managed_transfers"),
                            canContinue: recovery.checks[queue.id].map {
                                $0.canContinue && $0.reservedSlots < plan.concurrency
                            } ?? false,
                            issue: recovery.errors[queue.id] ?? (recovery.checks[queue.id].map {
                                $0.hasLiveReceipt || $0.reservedSlots >= plan.concurrency
                            } == true ? L("仍有传输需要核对，请稍后重试。") : nil),
                            check: { Task { await recovery.inspect(queue.id, workspace: workspace) } },
                            resume: { Task { await recovery.inspect(queue.id, workspace: workspace, continuing: true) } },
                            discard: { recovery.discard(queue.id, workspace: workspace) })
                    }
                }
                if let issue = workspace.directoryQueueRecovery.issue {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("managed-directory-recovery")
        }
    }
}

struct DirectoryQueueRecoveryRow: View {
    let queue: SavedDirectoryQueue
    let prefix: String
    let location: String
    let checking: Bool
    let ready: Bool
    let canContinue: Bool
    let issue: String?
    let check: () -> Void
    let resume: () -> Void
    let discard: () -> Void

    var body: some View {
        let id = queue.id.uuidString
        let completed = queue.progress.completed
        let total = queue.record.plan.fileCount + queue.record.plan.directoryCount
        let unresolved = queue.progress.unresolved
        VStack(alignment: .leading, spacing: 4) {
            Text(location).font(.caption)
            Text(queue.record.plan.destination).font(.caption.monospaced()).textSelection(.enabled)
            Text(L("已完成 \(completed)/\(total) 项 · \(unresolved) 项待核对")).font(.caption)
            if queue.progress.cancelled {
                Text(L("已取消未开始项")).font(.caption)
            } else if queue.progress.paused {
                Text(L("已暂停")).font(.caption)
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button(L("核对目录队列"), action: check)
                    .disabled(checking || !ready)
                    .accessibilityIdentifier("\(prefix)-check-\(id)")
                Button(L("继续目录队列"), action: resume)
                    .disabled(checking || !ready || !canContinue)
                    .accessibilityIdentifier("\(prefix)-continue-\(id)")
                Button(L("丢弃目录队列"), action: discard)
                    .disabled(checking)
                    .accessibilityIdentifier("\(prefix)-discard-\(id)")
                if checking { ProgressView().controlSize(.small) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(prefix)-\(id)")
    }
}

struct TerminalDirectoryRecoveryView: View {
    let files: TerminalFiles

    var body: some View {
        let queues = files.savedDirectoryQueues
        if !queues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("可恢复的目录队列")).font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(queues) { queue in
                            if case let .terminal(saved) = queue.record.plan {
                                DirectoryQueueRecoveryRow(queue: queue, prefix: "terminal-directory-recovery",
                                    location: saved.host + " · " + saved.name,
                                    checking: files.directoryQueueChecking.contains(queue.id),
                                    ready: files.canCheckDirectoryQueue,
                                    canContinue: files.directoryQueueChecked.contains(queue.id),
                                    issue: files.directoryQueueErrors[queue.id],
                                    check: { Task { await files.inspectDirectoryQueue(queue.id) } },
                                    resume: { Task { await files.inspectDirectoryQueue(queue.id, continuing: true) } },
                                    discard: { files.discardDirectoryQueue(queue.id) })
                            }
                        }
                    }
                }
                .frame(maxHeight: 155)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("terminal-directory-recovery")
        }
    }
}
