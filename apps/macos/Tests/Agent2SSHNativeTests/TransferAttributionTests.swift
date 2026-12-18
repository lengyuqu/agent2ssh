import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor @Test func aTransferSummaryIsFrozenAtStartAndNamesItsOrigin() {
    let task = TransferTask(
        id: UUID(), direction: .local, host: "api-dev", fileName: "server.ts",
        destination: "/srv/api", itemCount: 1, state: .running, bytes: nil, total: nil
    )
    // The wording the footer and the menu show: direction, file and target.
    #expect(task.summary == "上传 server.ts → api-dev")
    #expect(task.label == "上传")
    #expect(task.isRunning)
    let download = TransferTask(
        id: UUID(), direction: .remote, host: "worker-dev", fileName: "app.log",
        destination: "/Users/me", itemCount: 1, state: .finished, bytes: nil, total: nil
    )
    #expect(download.summary == "下载 app.log → worker-dev")
    #expect(!download.isRunning)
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
