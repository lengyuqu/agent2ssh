import Foundation

/// A read-only presentation of one task. Paths and identities come from the
/// transfer records, so a directory or pane switch cannot redirect a row.
struct TransferQueuePresentation {
    let task: TransferTask
    private let batchRow: TransferQueueRow?
    let skipped: Int
    let attentionCount: Int
    let completed: Int
    let total: Int
    let countsKnownFilesOnly: Bool
    let hasPartialDirectoryCount: Bool

    init(task: TransferTask, directoryRun: DirectoryTransferRun? = nil) {
        self.task = task
        let run = directoryRun.flatMap { $0.taskID == task.id ? $0 : nil }

        skipped = run?.skipped ?? task.directorySkipped
        if task.batchUnconfirmed || task.batchFailure != nil || task.batchCancelled {
            let step = run.flatMap { $0.steps.indices.contains($0.next) ? $0.steps[$0.next] : nil }
            // A recheck can fail on an earlier directory. Use the current
            // step's paths only when its name matches the reported failure.
            let directory = step.flatMap { step in
                step.kind != .file && task.batchFailure?.hasPrefix(step.relativePath + " · ") == true ? step : nil
            }
            batchRow = TransferQueueRow(
                id: .batch(task.id), index: nil,
                title: directory?.relativePath ?? task.fileName,
                state: task.batchUnconfirmed ? .unconfirmed : (task.batchFailure != nil ? .failed : .cancelled),
                source: directory?.source, destination: directory?.destination ?? task.destination,
                reason: task.batchFailure, file: nil
            )
        } else {
            batchRow = nil
        }
        attentionCount = task.files.count { file in
            TransferQueueRow.needsAttention(state: file.state, canContinue: file.canContinue)
        } + (batchRow?.needsAttention == true ? 1 : 0)

        if let remaining = task.directoryRemaining {
            total = task.itemCount
            countsKnownFilesOnly = false
            let crossed = max(0, total - remaining)
            let confirmedDirectories = run.map {
                $0.steps.prefix($0.next).lazy.filter { $0.kind != .file }.count
            } ?? max(0, crossed - task.files.count)
            // A recovered queue can move past file steps that remain unknown
            // or cancelled. Count those files only after a verified success.
            completed = min(total, task.completedCount + confirmedDirectories)
            hasPartialDirectoryCount = run == nil && remaining > 0 && crossed > 0 && task.files.count < total
        } else {
            total = task.files.count
            completed = task.completedCount
            // The older directory protocol discovers file records as it goes.
            // Its selection count and its discovered file count are different units.
            countsKnownFilesOnly = task.itemCount != total || task.files.contains {
                FilePath.parent($0.destination) != task.destination
            }
            hasPartialDirectoryCount = false
        }
    }

    func statusSummary(stopping: Bool) -> String {
        var parts = [String]()
        if stopping || task.state != .finished {
            parts.append(stopping ? L("正在取消…") : task.stateLabel)
        }
        parts.append(completedLabel)
        if attentionCount > 0 { parts.append(attentionLabel) }
        return parts.joined(separator: " · ")
    }

    var completedLabel: String {
        if skipped > 0 {
            let note = L("跳过 \(skipped) 项")
            return total == 0 ? note : progressLabel + " · " + note
        }
        return progressLabel
    }

    private var progressLabel: String {
        if countsKnownFilesOnly { return L("已记录文件：已完成 \(completed)/\(total)") }
        if hasPartialDirectoryCount { return L("已确认完成 \(completed)/\(total) 项") }
        return L("已完成 \(completed)/\(total) 项")
    }

    var hasRows: Bool { batchRow != nil || !task.files.isEmpty }

    var rows: [TransferQueueRow] {
        var rows = batchRow.map { [$0] } ?? []
        rows += task.files.enumerated().map { index, file in
            TransferQueueRow(id: .file(file.id), index: index, title: file.fileName, state: file.state,
                             source: file.source, destination: file.destination, reason: file.reason, file: file)
        }
        return rows
    }

    var attentionLabel: String { L("\(attentionCount) 项需处理") }
    var help: String { L("\(task.summary)\n目标 \(task.destinationPath)") }
}

struct TransferQueueRow: Identifiable {
    enum ID: Hashable {
        case batch(UUID)
        case file(UUID)
    }

    let id: ID
    let index: Int?
    let title: String
    let state: TransferFile.State
    let source: String?
    let destination: String
    let reason: String?
    let file: TransferFile?

    var isFailure: Bool { state == .failed || state == .restartRequired }
    var needsAttention: Bool { Self.needsAttention(state: state, canContinue: file?.canContinue == true) }

    static func needsAttention(state: TransferFile.State, canContinue: Bool) -> Bool {
        state == .failed || state == .restartRequired || state == .unconfirmed || state == .resumable || canContinue
    }

    var stateLabel: String {
        switch state {
        case .waiting: L("等待执行")
        case .transferring: L("传输中")
        case .resuming: L("正在继续传输…")
        case .cancelling: L("正在取消…")
        case .cancelled: L("已取消")
        case .failed: L("已失败")
        case .resumable: L("可继续")
        case .restartRequired: L("需重新开始")
        case .unconfirmed: L("结果待确认")
        case .done: L("已完成")
        }
    }

    var nextStep: String? {
        switch state {
        case .unconfirmed: L("先核对目标，再决定下一步。")
        case .restartRequired: L("刷新目录后重新选择文件并确认目标。")
        case .failed where file?.canContinue != true: L("查看失败原因并核对目标后，再决定是否重试。")
        case .resumable, .failed, .cancelled:
            file?.canContinue == true ? L("核对原目标后，可手动继续。") : nil
        default: nil
        }
    }
}

/// Scope the filter to the selected task even when SwiftUI keeps the enclosing
/// panel alive as its owner switches between tasks.
struct TransferQueueSelection {
    enum Filter: String, CaseIterable {
        case all, failures, unconfirmed, attention

        var label: String {
            switch self {
            case .all: L("全部")
            case .failures: L("仅失败")
            case .unconfirmed: L("结果待确认")
            case .attention: L("需处理")
            }
        }

        func includes(_ row: TransferQueueRow) -> Bool {
            switch self {
            case .all: true
            case .failures: row.isFailure
            case .unconfirmed: row.state == .unconfirmed
            case .attention: row.needsAttention
            }
        }
    }

    private var taskID: UUID?
    private var selectedFilter = Filter.all
    private var locatedRow: TransferQueueRow.ID?

    func filter(for taskID: UUID) -> Filter { self.taskID == taskID ? selectedFilter : .all }
    func location(for taskID: UUID) -> TransferQueueRow.ID? { self.taskID == taskID ? locatedRow : nil }

    mutating func select(_ filter: Filter, taskID: UUID) {
        self.taskID = taskID
        selectedFilter = filter
        locatedRow = nil
    }

    @discardableResult
    mutating func locateIssue(in queue: TransferQueuePresentation) -> TransferQueueRow.ID? {
        guard let row = queue.rows.first(where: \.needsAttention) else { return nil }
        select(.attention, taskID: queue.task.id)
        locatedRow = row.id
        return row.id
    }

    func rows(in queue: TransferQueuePresentation) -> [TransferQueueRow] {
        let current = filter(for: queue.task.id)
        return queue.rows.filter { current.includes($0) }
    }
}

struct TransferQueueByteProgress {
    let bytes: UInt64
    let total: UInt64

    init?(_ file: TransferFile?) {
        guard let file, let bytes = file.bytes, let total = file.total ?? file.knownSize, total > 0
        else { return nil }
        self.bytes = bytes
        self.total = total
    }

    var fraction: Double { Double(min(bytes, total)) / Double(total) }
    var label: String { L("\(Self.bytes(bytes)) / \(Self.bytes(total))") }

    static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}
