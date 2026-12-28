import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M07505TransferQueueTests {
    @Test func successfulSummariesDoNotRepeatCompletionOrShowEmptyWarnings() {
        let done = file("saved", state: .done)
        var transfer = task([done])
        let single = TransferQueuePresentation(task: transfer)
        #expect(single.statusSummary(stopping: false) == single.completedLabel)
        transfer.directoryRemaining = 0
        let run = DirectoryTransferRun(taskID: transfer.id, direction: .remote, destination: "/tmp",
            steps: [step(for: done)], skipped: 2, hostKey: nil, terminal: done.terminal, next: 1)
        let directory = TransferQueuePresentation(task: transfer, directoryRun: run)
        #expect(directory.statusSummary(stopping: false) == directory.completedLabel)
        #expect(directory.completedLabel.contains(L("跳过 \(2) 项")))
        #expect(TransferQueuePresentation(task: task([done]), directoryRun: run).skipped == 0)
    }

    @Test func newFileNoticeDoesNotChangeAnEarlierTransferResult() {
        let files = TerminalFiles()
        let finished = task([file("saved", state: .done)])
        files.seedForTest(task: finished)
        files.note("Skipped")
        #expect(files.showsFileNotice && !files.failed)
        files.report(DaemonError(message: "A different operation failed"))
        #expect(files.showsFileNotice && files.failed)
        #expect(files.task?.id == finished.id && files.task?.state == .finished)
    }

    @Test func mixedStatesKeepSeparateRecoveryAndFilterSemantics() {
        let done = file("done", state: .done)
        let cancelling = file("stopping", state: .cancelling)
        let failed = file("failed", state: .failed, reason: "Permission denied")
        let resumable = file("partial", state: .resumable, canResume: true)
        let unknown = file("unknown", state: .unconfirmed)
        let restart = file("changed", state: .restartRequired)
        let waiting = file("waiting", state: .waiting)
        let queue = TransferQueuePresentation(task: task([done, cancelling, failed, resumable, unknown, restart, waiting]))
        #expect(queue.completed == 1)
        #expect(queue.total == 7)
        #expect(queue.attentionCount == 4)
        #expect(queue.rows.map(\.state) == [.done, .cancelling, .failed, .resumable, .unconfirmed, .restartRequired, .waiting])
        #expect(queue.rows[2].reason == "Permission denied")
        #expect(queue.rows[2].destination == "/tmp/failed")
        #expect(queue.rows[4].nextStep == L("先核对目标，再决定下一步。"))
        #expect(queue.rows[1].nextStep == nil)
        #expect(queue.task.sourceEndpoint == "fixture-remote")
        #expect(queue.task.destinationEndpoint == L("此 Mac"))

        var selection = TransferQueueSelection()
        selection.select(.failures, taskID: queue.task.id)
        #expect(selection.rows(in: queue).map(\.id) == [.file(failed.id), .file(restart.id)])
        selection.select(.unconfirmed, taskID: queue.task.id)
        #expect(selection.rows(in: queue).map(\.id) == [.file(unknown.id)])
        #expect(selection.locateIssue(in: queue) == .file(failed.id))
        #expect(selection.rows(in: queue).map(\.index) == [2, 3, 4, 5])
    }

    @Test func directoryProgressCountsFoldersAndRequiresConfirmedFileCompletion() {
        let done = file("logs/saved", state: .done)
        let unknown = file("logs/unknown", state: .unconfirmed)
        var transfer = task([done, unknown], itemCount: 3)
        transfer.directoryRemaining = 0
        let folder = DirectoryTransferStep(kind: .createDirectory, relativePath: "logs",
            source: "/srv/logs", destination: "/tmp/logs", version: version, overwriteSHA256: nil)
        let run = DirectoryTransferRun(taskID: transfer.id, direction: .remote, destination: "/tmp",
            steps: [folder, step(for: done), step(for: unknown)], skipped: 0, hostKey: nil, terminal: done.terminal, next: 3)
        let queue = TransferQueuePresentation(task: transfer, directoryRun: run)
        #expect(queue.completed == 2)
        #expect(queue.total == 3)
        #expect(queue.attentionCount == 1)
        #expect(!queue.countsKnownFilesOnly)

        transfer = task([], itemCount: 1)
        transfer.directoryRemaining = 1
        transfer.batchFailure = "logs · Permission denied"
        let failedRun = DirectoryTransferRun(taskID: transfer.id, direction: .remote, destination: "/tmp",
            steps: [folder], skipped: 0, hostKey: nil, terminal: done.terminal)
        let failedQueue = TransferQueuePresentation(task: transfer, directoryRun: failedRun)
        #expect(failedQueue.completed == 0 && failedQueue.total == 1)
        #expect(failedQueue.attentionCount == 1)
        #expect(failedQueue.rows.first?.source == "/srv/logs")
        #expect(failedQueue.rows.first?.destination == "/tmp/logs")

        let otherTaskRun = TransferQueuePresentation(task: transfer, directoryRun: run)
        #expect(otherTaskRun.rows.first?.source == nil)
        #expect(otherTaskRun.rows.first?.destination == "/tmp")

        let legacy = TransferQueuePresentation(task: task([done], itemCount: 1))
        #expect(legacy.countsKnownFilesOnly, "The older folder transfer has no frozen count of all copy steps")
    }

    @Test func locatingAnIssueAndFilteringStayWithTheOwningTask() {
        let sharedName = "report"
        let first = file(sharedName, state: .unconfirmed)
        let other = file(sharedName, state: .done)
        let a = TransferQueuePresentation(task: task([first]))
        let b = TransferQueuePresentation(task: task([other]))
        let empty = TransferQueuePresentation(task: task([]))
        var selection = TransferQueueSelection()
        #expect(selection.locateIssue(in: a) == .file(first.id))
        #expect(selection.location(for: a.task.id) == .file(first.id))
        #expect(selection.filter(for: a.task.id) == .attention)
        #expect(selection.filter(for: b.task.id) == .all)
        #expect(selection.location(for: b.task.id) == nil)
        #expect(selection.rows(in: b).map(\.id) == [.file(other.id)])
        #expect(selection.locateIssue(in: b) == nil)

        selection.select(.failures, taskID: empty.task.id)
        #expect(selection.rows(in: empty).isEmpty)
        #expect(!empty.hasRows)
        #expect(empty.completed == 0 && empty.total == 0 && empty.attentionCount == 0)
        #expect(selection.filter(for: a.task.id) == .all)
        #expect(selection.location(for: a.task.id) == nil)
    }

    @Test func byteProgressUsesTheReportedResumeOffsetAndClampsOnlyTheBar() throws {
        var resumable = file("logs/capture", state: .resuming, canResume: true)
        resumable.bytes = 65
        resumable.total = 100
        resumable.resumedFrom = 40
        let queue = TransferQueuePresentation(task: task([resumable]))
        let row = try #require(queue.rows.first)
        let progress = try #require(TransferQueueByteProgress(row.file))
        #expect(row.file?.resumedFrom == 40)
        #expect(progress.fraction == 0.65)

        resumable.bytes = 110
        let overrun = try #require(TransferQueueByteProgress(resumable))
        #expect(overrun.bytes == 110)
        #expect(overrun.fraction == 1)
        #expect(TransferQueueByteProgress(file("new", state: .transferring)) == nil)
    }

    private var version: FileVersionHint {
        FileVersionHint(FileEntry(name: "fixture", kind: .regular, size: 100, modifiedUnix: nil))
    }

    private func step(for file: TransferFile) -> DirectoryTransferStep {
        DirectoryTransferStep(id: file.id, kind: .file, relativePath: file.fileName,
            source: file.source, destination: file.destination, version: version, overwriteSHA256: nil)
    }

    private func task(_ files: [TransferFile], itemCount: Int? = nil) -> TransferTask {
        TransferTask(id: UUID(), direction: .remote, host: "fixture-remote", fileName: "test queue",
                     destination: "/tmp", itemCount: itemCount ?? files.count, files: files)
    }

    private func file(_ name: String, state: TransferFile.State, canResume: Bool = false,
                      reason: String? = nil) -> TransferFile {
        TransferFile(id: UUID(), direction: .remote, source: "/srv/" + name, destination: "/tmp/" + name,
                     fileName: name, resumeCapable: canResume, replace: false,
                     revision: UUID(), terminal: UUID(), knownSize: 100, state: state, reason: reason)
    }
}
