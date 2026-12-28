import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07405FooterTests {
    @Test func aFinishedTaskCannotHideAnInFlightTransferOnAnotherPane() throws {
        let tabs = TerminalTabs()
        let active = tabs.insert(Host(name: "app", host: "192.0.2.1"))
        let origin = tabs.insert(Host(name: "files", host: "192.0.2.2"))
        let finished = task("app", filename: "old.txt", state: .done)
        let cancelling = task("files", filename: "current.txt", state: .cancelling)
        active.files.seedForTest(task: finished)
        origin.files.seedForTest(task: cancelling)
        tabs.activate(active)
        tabs.displayed = false

        let entries = FooterTransfer.ordered(in: tabs)
        #expect(entries.map(\.task.id) == [cancelling.id, finished.id])
        let primary = try #require(entries.first)
        #expect(primary.session === origin)
        #expect(primary.detail.contains("/srv/current.txt"))
        #expect(primary.isCurrent(in: tabs))
        #expect(tabs.current === active)
    }

    @Test func transferringOrUnsettledTasksRetainTheirOwnFailureAndDestination() throws {
        let tabs = TerminalTabs()
        let done = tabs.insert(Host(name: "app", host: "192.0.2.1"))
        let failed = tabs.insert(Host(name: "files", host: "192.0.2.2"))
        done.files.seedForTest(task: task("app", filename: "old.txt", state: .done))
        failed.files.seedForTest(task: task("files", filename: "denied.txt", state: .resumable,
                                            reason: "fixture: destination permission denied"))

        let primary = try #require(FooterTransfer.ordered(in: tabs).first)
        #expect(primary.session === failed)
        #expect(primary.detail.contains("/srv/denied.txt"))
        #expect(primary.detail.contains("fixture: destination permission denied"))
        #expect(primary.needsAttention)
    }

    @Test func aReplacedTaskOrSameNamedPaneCannotReceiveAStaleNavigation() throws {
        let tabs = TerminalTabs()
        let host = Host(name: "same-host", host: "192.0.2.1")
        let first = tabs.insert(host)
        let second = try #require(tabs.split(host, direction: .right))
        let pending = task(host.name, filename: "one.txt", state: .transferring)
        first.files.seedForTest(task: pending)
        second.files.seedForTest(task: task(host.name, filename: "two.txt", state: .transferring))
        let entry = try #require(FooterTransfer.ordered(in: tabs).first)

        #expect(entry.session === first)
        #expect(entry.isCurrent(in: tabs))
        first.files.seedForTest(task: task(host.name, filename: "replacement.txt", state: .transferring))
        #expect(!entry.isCurrent(in: tabs))

        tabs.remove(first)
        let replacement = tabs.insert(host)
        replacement.files.seedForTest(task: pending)
        #expect(!entry.isCurrent(in: tabs))
        #expect(tabs.containing(second) != nil)
    }

    @Test func longTargetAndTransferLabelsFitTheMinimumWindowInEveryMode() {
        let workspace = Workspace()
        let host = Host(name: String(repeating: "long-terminal-name-", count: 7),
                        host: "2001:db8:0000:0000:0000:0000:0000:1234")
        workspace.seedForTest(hosts: [host], gate: Gate(mode: "paused", reason: nil, updatedAt: nil, updatedBy: nil))
        let pane = workspace.tabs.insert(host)
        pane.files.seedForTest(task: task(host.name, filename: String(repeating: "long-file-name-", count: 9),
                                          state: .transferring))
        let layout = testLayoutPreferences()
        for mode in LayoutMode.allCases {
            layout.select(mode)
            let view = FootChrome(workspace: workspace, layout: layout, retry: {}, openTerminal: {},
                                  locate: { _ in }, page: .terminal, revealApprovals: {},
                                  showLayout: {}, showTasks: {})
            let size = NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: 950, height: 90))
            #expect(size.width <= 950, "The status row overflowed in \(mode)")
            #expect(size.height <= 36, "The status row grew in \(mode)")
        }
    }

    private func task(_ host: String, filename: String, state: TransferFile.State,
                      reason: String? = nil) -> TransferTask {
        let file = TransferFile(id: UUID(), direction: .local, source: "/tmp/" + filename,
                                destination: "/srv/" + filename, fileName: filename,
                                resumeCapable: true, replace: false, revision: UUID(),
                                terminal: UUID(), knownSize: 1_024, state: state, reason: reason)
        return TransferTask(id: UUID(), direction: .local, host: host, fileName: filename,
                            destination: "/srv", itemCount: 1, files: [file])
    }
}
