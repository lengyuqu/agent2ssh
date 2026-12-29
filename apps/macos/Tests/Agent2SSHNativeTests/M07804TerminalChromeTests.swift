import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07804TerminalChromeTests {
    @Test func onlyAnAttachedFirstResponderInTheKeyWindowReceivesInput() {
        func selection(selected: Bool = true, displayed: Bool = true, attached: Bool = true,
                       key: Bool = true, firstResponder: Bool = true) -> TerminalPaneSelection {
            TerminalPaneSelection.resolve(selected: selected, displayed: displayed, attached: attached,
                                          windowIsKey: key, firstResponder: firstResponder)
        }
        #expect(selection() == .receivingInput)
        #expect(selection(key: false) == .selected)
        #expect(selection(firstResponder: false) == .selected)
        #expect(selection(attached: false) == .selected)
        #expect(selection(displayed: false) == .selected)
        #expect(selection(selected: false) == .unselected)
        #expect(TerminalPaneSelection.receivingInput.icon != TerminalPaneSelection.selected.icon)
        #expect(TerminalPaneSelection.receivingInput.detail != TerminalPaneSelection.selected.detail)
    }

    @Test func connectionFailureAndBackgroundOutputAreBothReportedForASplitTab() throws {
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory(),
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50001",
        ])
        let daemon = Daemon(settings: settings)
        let tabs = TerminalTabs()
        let host = Host(name: "same", host: "192.0.2.1")
        let original = tabs.insert(host)
        let tab = try #require(tabs.currentTab)
        let replacement = try #require(tabs.split(host, direction: .right))

        #expect(TerminalTabPresentation(tab: tab).connection == .opening)
        original.handleControl(#"{"type":"connected"}"#, daemon: daemon, revision: nil, capabilities: [])
        replacement.handleControl(#"{"type":"error","error":"connection refused"}"#,
                                  daemon: daemon, revision: nil, capabilities: [])
        original.receiveOutput(Data("background output".utf8))
        let failed = TerminalTabPresentation(tab: tab)
        #expect(failed.connection == .failed)
        #expect(failed.unread)
        #expect(failed.summary.contains(host.address))
        #expect(failed.summary.contains(L("后台有新输出")))
        #expect(failed.summary.contains(L("\(2) 个分屏窗格")))

        let independent = tabs.insert(host)
        let other = try #require(tabs.currentTab)
        #expect(tab.stripTitle == other.stripTitle)
        #expect(failed.sessionNumber != TerminalTabPresentation(tab: other).sessionNumber)
        independent.close()
        #expect(TerminalTabPresentation(tab: other).connection == .closed)
    }

    @Test func narrowStripCanRevealACompleteTabAndWideStripCapsItsWidth() {
        let minimum = TerminalTabStripSizing.minimumWidth
        #expect(TerminalTabStripSizing.width(available: minimum, count: 8) == minimum)
        #expect(TerminalTabStripSizing.width(available: 200, count: 2) == 98)
        #expect(TerminalTabStripSizing.width(available: 410, count: 1) == 205)
        #expect(TerminalTabStripSizing.width(available: 800, count: 4) >= TerminalTabStripSizing.detailWidth)
    }
}
