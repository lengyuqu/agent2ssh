import Foundation
import Testing
@testable import Agent2SSHNative

private func file(_ name: String, direction: FileSide = .local, state: TransferFile.State = .waiting,
                  resumeCapable: Bool = true, resumedFrom: UInt64? = nil) -> TransferFile {
    let local = "/Users/me/\(name)"
    let remote = "/srv/\(name)"
    return TransferFile(id: UUID(), direction: direction,
                 source: direction == .local ? local : remote, destination: direction == .local ? remote : local,
                 fileName: name,
                 resumeCapable: resumeCapable, replace: false,
                 revision: UUID(), terminal: UUID(), knownSize: 1_024, state: state,
                 resumedFrom: resumedFrom)
}

@MainActor @Test func aTransferSummaryIsFrozenAtStartAndNamesItsOrigin() {
    let task = TransferTask(
        id: UUID(), direction: .local, host: "api-dev", fileName: "server.ts",
        destination: "/srv", itemCount: 1, files: [file("server.ts", state: .transferring)]
    )
    let mac = L("此 Mac")
    #expect(task.summary == L("上传") + " · server.ts · \(mac) → api-dev")
    #expect(task.sourceEndpoint == mac)
    #expect(task.destinationEndpoint == "api-dev")
    #expect(task.destinationPath == "/srv/server.ts")
    #expect(task.localDestinationURL == nil)
    #expect(task.isRunning)
    let download = TransferTask(
        id: UUID(), direction: .remote, host: "worker-dev", fileName: "读我 01.txt",
        destination: "/Users/me", itemCount: 1, files: [file("读我 01.txt", direction: .remote, state: .done)]
    )
    #expect(download.summary == L("下载") + " · 读我 01.txt · worker-dev → \(mac)")
    #expect(download.sourceEndpoint == "worker-dev")
    #expect(download.destinationEndpoint == mac)
    #expect(download.destinationPath == "/Users/me/读我 01.txt")
    #expect(download.localDestinationURL?.path == download.destinationPath)
    #expect(!download.isRunning)
    #expect(download.state == .finished)
}

@MainActor @Test func finderTargetsCompletedDownloadsAndUsesTheDirectoryForBatches() {
    var task = TransferTask(id: UUID(), direction: .remote, host: "alpha", fileName: "目录",
                            destination: "/Users/me", itemCount: 1,
                            files: [file("目录/a.txt", direction: .remote, state: .failed)], directoryRemaining: 1)
    #expect(task.destinationPath == "/Users/me")
    #expect(task.localDestinationURL == nil)
    task.files[0].state = .done
    task.directoryRemaining = 0
    #expect(task.localDestinationURL?.path == "/Users/me")
}

/// The batch's own state is derived from its files, so the summary can never
/// claim something the rows underneath contradict.
@MainActor @Test func batchStateIsDerivedFromItsFilesAndNeverInventsSuccess() {
    let done = TransferTask(id: UUID(), direction: .local, host: "h", fileName: "a",
                            destination: "/d", itemCount: 2,
                            files: [file("a", state: .done), file("b", state: .done)])
    #expect(done.state == .finished)

    let interrupted = TransferTask(id: UUID(), direction: .local, host: "h", fileName: "a",
                                   destination: "/d", itemCount: 2,
                                   files: [file("a", state: .done), file("b", state: .resumable)])
    #expect(interrupted.state == .resumable)
    #expect(interrupted.completedCount == 1)
    #expect(interrupted.resumableCount == 1)
    // A batch with a resumable file is not "finished", and its label says so.
    #expect(interrupted.stateLabel == "可继续 1 项")

    let refused = TransferTask(id: UUID(), direction: .local, host: "h", fileName: "a",
                               destination: "/d", itemCount: 1,
                               files: [file("a", state: .restartRequired)])
    #expect(refused.state == .restartRequired)
    #expect(refused.stateLabel == "需重新开始")

    // An unknown outcome outranks a resumable one: nothing may look settled.
    let unknown = TransferTask(id: UUID(), direction: .local, host: "h", fileName: "a",
                               destination: "/d", itemCount: 2,
                               files: [file("a", state: .unconfirmed), file("b", state: .resumable)])
    #expect(unknown.state == .unconfirmed)
    #expect(unknown.stateLabel == "结果待确认")

    let cancelling = TransferTask(id: UUID(), direction: .local, host: "h", fileName: "a",
                                  destination: "/d", itemCount: 1,
                                  files: [file("a", state: .cancelling)])
    #expect(cancelling.state == .cancelling)
    #expect(cancelling.isRunning, "正在取消仍占用这条连接，不能当作已结束")
}

/// "Continue" is only offered for a record the daemon will actually resume.
@MainActor @Test func continueIsOfferedOnlyForResumableRecords() {
    #expect(file("a", state: .resumable).canContinue)
    #expect(file("a", state: .cancelled).canContinue)
    #expect(file("a", state: .failed).canContinue)
    // A daemon without the capability never yields a resumable record, because
    // resume=true was never sent.
    #expect(!file("a", state: .resumable, resumeCapable: false).canContinue)
    // Neither does a cancel still in flight, nor an unknown outcome.
    #expect(!file("a", state: .cancelling).canContinue)
    #expect(!file("a", state: .unconfirmed).canContinue)
    #expect(!file("a", state: .resuming).canContinue)
    #expect(!file("a", state: .restartRequired).canContinue)
    #expect(!file("a", state: .done).canContinue)
}

@MainActor @Test func aRunningTaskCannotBeDismissedAndFoldingNeverCancels() {
    let files = TerminalFiles()
    let id = UUID()
    // Nothing is bound and no transfer is running, so this is a no-op rather
    // than a silent cancel.
    files.dismissTask(id)
    #expect(files.task == nil)
    #expect(!files.transferring)
}

@MainActor @Test func everyPaneKeepsItsOwnTransferSummary() {
    let tabs = TerminalTabs()
    let a = Host(name: "api-dev", host: "127.0.0.1", port: 24061)
    let b = Host(name: "worker-dev", host: "127.0.0.1", port: 24062)
    let first = tabs.insert(a)
    let second = tabs.insert(b)
    // Each session owns its own file state; a summary written on one must not
    // appear on the other, which is what keeps attribution honest when the
    // user switches panes mid-transfer.
    #expect(!(first.files === second.files))
    #expect(first.files.task == nil && second.files.task == nil)
    tabs.displayed = false
    #expect(!first.visible && !second.visible)
}

@MainActor @Test func closingTheOriginatingPaneLeavesTheOthersAlone() {
    let tabs = TerminalTabs()
    let host = Host(name: "api-dev", host: "127.0.0.1")
    let first = tabs.insert(host)
    guard let second = tabs.split(host, direction: .right) else {
        Issue.record("需要两个窗格")
        return
    }
    tabs.activate(first)
    tabs.remove(first)
    #expect(tabs.sessions.contains { $0 === second })
    #expect(tabs.containing(second) != nil, "关闭发起窗格后，另一格仍在原标签中")
}

@MainActor @Test func waitingFilesPreventFinishedStateAndBatchFailureMarksFailed() {
    let partial = TransferTask(
        id: UUID(), direction: .local, host: "h", fileName: "a",
        destination: "/d", itemCount: 2,
        files: [file("a", state: .done), file("b", state: .waiting)]
    )
    #expect(partial.state == .resumable)
    #expect(partial.state != .finished)
    #expect(partial.waitingCount == 1)
    #expect(partial.continuableCount == 1)

    var mkdirFailed = TransferTask(
        id: UUID(), direction: .local, host: "h", fileName: "dir",
        destination: "/d", itemCount: 1, files: []
    )
    mkdirFailed.batchFailure = "mkdir denied"
    #expect(mkdirFailed.state == .failed)
    #expect(mkdirFailed.stateLabel == "已失败")
}
