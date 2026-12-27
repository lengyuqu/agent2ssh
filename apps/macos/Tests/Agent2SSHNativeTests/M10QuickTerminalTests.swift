import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M10QuickTerminalTests {
    @Test func transfersTheLiveModelViewFilesAndPrefillIntoOneTab() throws {
        let tabs = TerminalTabs()
        let profile = Host(name: "poc", host: "192.0.2.1")
        let quick = tabs.makeQuickTerminal(for: profile)
        let files = quick.files
        let inputView = quick.view
        let prefill = try #require(QuickTerminalPlan.prepare("printf 'draft'\n"))
        quick.prepareQuickPrefill(prefill)
        inputView.feed(Data("before migration".utf8))
        #expect(tabs.sessions.isEmpty)
        #expect(tabs.insert(profile).number == 2)

        tabs.displayed = false
        tabs.adoptQuickTerminal(quick)
        #expect(tabs.current === quick && !quick.visible)
        tabs.displayed = true
        #expect(quick.visible && !quick.isClosed)
        #expect(tabs.sessions.count == 2 && tabs.sessions.filter { $0 === quick }.count == 1)
        #expect(tabs.current?.files === files && tabs.current?.view === inputView)
        #expect(tabs.current?.quickPrefill == prefill)
        #expect(inputView.visibleText().contains("before migration"))

        quick.insertQuickPrefill(pageDisplayed: true)
        #expect(quick.quickPrefill == prefill && quick.quickPrefillOutcome == .notConnected)
        tabs.remove(quick)
        #expect(quick.isClosed && tabs.sessions.allSatisfy { $0 !== quick })
    }

    @Test func refusesTerminalControlBytesAndStripsTrailingSubmits() {
        #expect(QuickTerminalPlan.prepare("echo ok\r\n\n")?.text == "echo ok")
        #expect(QuickTerminalPlan.prepare("echo ok\necho next")?.needsPreview == true)
        #expect(QuickTerminalPlan.prepare("\r\n") == nil)
        #expect(QuickTerminalPlan.prepare("echo ok\u{001B}[201~") == nil)
        #expect(QuickTerminalPlan.prepare("printf 'a\tb'") == nil)
        #expect(QuickTerminalPlan.prepare("echo ok\u{0003}") == nil)
    }

    @Test func rejectsUnavailableAndNonSSHQuickTargets() {
        let workspace = Workspace()
        workspace.hosts = [Host(name: "poc", host: "192.0.2.1"), Host(name: "local", host: "192.0.2.2")]
        #expect(!workspace.canOpenQuickTerminal(host: "poc"))
        #expect(!workspace.canOpenQuickTerminal(host: "local"))
        #expect(!workspace.canOpenQuickTerminal(host: "local:probe"))
        workspace.openQuickTerminal(host: "poc", command: nil)
        #expect(workspace.quickTerminal.session == nil && workspace.tabs.sessions.isEmpty)
    }
}
