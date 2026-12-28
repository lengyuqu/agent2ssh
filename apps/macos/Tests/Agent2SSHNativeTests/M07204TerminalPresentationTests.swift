import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07204TerminalPresentationTests {
    private let alpha = Host(name: "alpha", host: "192.0.2.1")
    private let beta = Host(name: "beta", host: "192.0.2.2")
    private let revision = UUID()

    private func daemon() throws -> Daemon {
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory(),
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50001",
        ])
        return Daemon(settings: settings)
    }

    @Test func oldAndNewTerminalsLocalizeTogetherWithoutChangingTheirContents() throws {
        let preferences = AppearancePreferences.shared
        let originalLanguage = preferences.language
        defer { preferences.setLanguage(originalLanguage) }
        let daemon = try daemon()
        let tabs = TerminalTabs()
        preferences.setLanguage(.zhHans)
        let first = tabs.insert(alpha)
        first.handleControl(#"{"type":"connected"}"#, daemon: daemon, revision: nil, capabilities: [])
        first.handleControl(#"{"type":"error","error":"远端: permission denied — résumé.txt"}"#,
                            daemon: daemon, revision: nil, capabilities: [])
        first.receiveOutput(Data("遠端 résumé.txt".utf8))
        first.view.terminal.selectAll()
        let selection = first.view.terminal.copySelection()
        #expect(selection?.contains("遠端 résumé.txt") == true)
        #expect(first.status == "SSH 已连接")
        #expect(first.accessibilityTitle == "SSH 终端 alpha")

        preferences.setLanguage(.en)
        let second = tabs.insert(alpha)
        second.handleControl(#"{"type":"connected"}"#, daemon: daemon, revision: nil, capabilities: [])
        #expect(first.status == "SSH Connected" && second.status == first.status)
        #expect(first.accessibilityTitle == "SSH Terminal alpha")
        #expect(first.error == "远端: permission denied — résumé.txt")
        #expect(first.view.terminal.copySelection() == selection)

        preferences.setLanguage(.zhHans)
        #expect(first.status == "SSH 已连接" && second.status == first.status)
        #expect(second.accessibilityTitle == "SSH 终端 alpha · 2")
        #expect(first.error == "远端: permission denied — résumé.txt")
        #expect(first.view.terminal.copySelection() == selection)
    }

    @Test func fileAvailabilityTracksTheServicePermissionAndReplacementAttachment() throws {
        let daemon = try daemon()
        let tabs = TerminalTabs()
        let old = tabs.insert(alpha)
        func availability(_ pane: TerminalSession, online: Bool = true, declared: Bool = true,
                          permitted: Bool = true) -> TerminalSession.FileAvailability {
            pane.fileAvailability(serviceAvailable: online, declaresFiles: declared, allowsFiles: permitted)
        }
        #expect(availability(old) == .attaching)
        old.close()
        #expect(availability(old, declared: false, permitted: false) == .disconnected)
        let restored = TerminalSession(recovery: .init(host: alpha.name, number: 1, route: nil, remoteInstance: nil))
        #expect(availability(restored) == .disconnected)

        let replacement = tabs.insert(alpha, reopening: old)
        #expect(availability(replacement) == .attaching)
        let attachment = UUID()
        replacement.handleControl(#"{"type":"connected","terminal_id":"\#(attachment.uuidString)"}"#,
                                  daemon: daemon, revision: revision, capabilities: ["sftp.terminal"])
        #expect(replacement.files.sessionID == attachment)
        #expect(replacement.files.revision == revision)
        #expect(availability(replacement) == .available)
        #expect(availability(replacement, permitted: false) == .restricted)
        #expect(availability(replacement, declared: false, permitted: false) == .unsupported)
        #expect(availability(replacement, online: false) == .serviceUnavailable)

        let noAttachment = tabs.insert(alpha)
        noAttachment.handleControl(#"{"type":"connected"}"#, daemon: daemon,
                                   revision: revision, capabilities: ["sftp.terminal"])
        #expect(availability(noAttachment) == .attachmentUnavailable)
        replacement.handleControl(#"{"type":"shutdown","message":"server shutting down"}"#,
                                  daemon: daemon, revision: revision, capabilities: ["sftp.terminal"])
        #expect(availability(replacement) == .disconnected)
        #expect(replacement.files.sessionID == nil)
    }

    @Test func tabTitlePaneCountAndUnreadOutputTrackDifferentState() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(alpha)
        let tab = try #require(tabs.currentTab)
        let second = try #require(tabs.split(alpha, direction: .right))
        #expect(second.number == 2)
        #expect(tabs.tabs.count == 1 && tab.stripTitle == "alpha" && tab.displayedPaneCount == 2)
        #expect(!tab.hasUnreadOutput)
        first.receiveOutput(Data("output".utf8))
        #expect(tab.hasUnreadOutput && tab.displayedPaneCount == 2)
        tabs.activate(first)
        #expect(!tab.hasUnreadOutput)

        tabs.remove(second)
        let otherHost = try #require(tabs.split(beta, direction: .right))
        #expect(otherHost.number == 1 && tab.stripTitle == "beta" && tab.displayedPaneCount == 2)
        tabs.activate(first)
        #expect(tab.stripTitle == "alpha" && tab.displayedPaneCount == 2)

        let separate = tabs.insert(alpha)
        let separateTab = try #require(tabs.currentTab)
        #expect(tabs.tabs.count == 2 && separateTab.stripTitle == "alpha")
        #expect(separate.number != first.number && separateTab.displayedPaneCount == 1)
        first.receiveOutput(Data("background".utf8))
        #expect(tab.hasUnreadOutput && !separateTab.hasUnreadOutput)
    }
}
