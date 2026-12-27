import AppKit
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M8_05_ROOT"] != nil,
                "Run scripts/m9-06-live.py --swift-live"))
@MainActor
struct M9SystemConnectionLiveTests {
    @Test func simulatedWakeAndNetworkRecoveryWithRealDaemonAndSSH() async throws {
        let settings = try DaemonSettings()
        let fixturePath = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M8_05_ROOT"])
        let fixture = URL(fileURLWithPath: fixturePath).resolvingSymlinksInPath()
        let scratch = fixture.deletingLastPathComponent()
        try #require(scratch.lastPathComponent.hasPrefix("a8-05-"))
        try #require(["/private/tmp", "/tmp"].contains(scratch.deletingLastPathComponent().path))
        let profile = settings.directory.resolvingSymlinksInPath()
        try #require(fixture.appending(path: "profile").path == profile.path)

        let daemon = Daemon(settings: settings)
        let health = try await daemon.prepare()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == profile.path)

        _ = NSApplication.shared
        let workspace = Workspace(daemon: daemon)
        workspace.start()
        let notifications = NotificationCenter()
        let monitor = SystemConnectionMonitor(notifications: notifications, settle: .milliseconds(20))
        monitor.start(observeNetwork: false) { workspace.recoverSystemConnection($0) }
        defer {
            monitor.stop()
            workspace.stop()
        }

        try await until("verified local binding") {
            workspace.eventStreamOnline && workspace.syncedAt != nil && workspace.hosts.contains { $0.name == "poc" }
        }
        workspace.openTerminal(for: "poc", newTab: true)
        let pane = try #require(workspace.terminal)
        try await until("attached terminal and prompt") { pane.commandInputReady }
        let terminalID = try #require(pane.terminalId)
        let marker = fixture.appending(path: "files/m9-explicit-input")
        let draft = SnippetWorkDraft(name: "m9 draft", command: "printf 'draft only'", detail: "")
        workspace.recoveredSnippet = draft
        type("echo awake >> m9-explicit-input", into: pane)
        let before = try #require(workspace.syncedAt)

        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await until("wake snapshot pass finished") {
            workspace.systemConnectionRecoveryTitle == verifiedTitle(.wake)
        }
        #expect(workspace.eventStreamOnline && workspace.daemonPID == health.pid)
        #expect((workspace.syncedAt ?? .distantPast) > before)
        #expect(workspace.recoveredSnippet == draft)
        #expect(workspace.terminal === pane && pane.isAttached && pane.terminalId == terminalID)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        type("\r", into: pane)
        try await until("explicit Enter submits the pre-wake terminal line once") {
            (try? String(contentsOf: marker, encoding: .utf8)) == "awake\n"
        }
        print("SIMULATED wake: new event subscription and fresh snapshots; live pane, input and draft retained")

        let fault = fixture.appending(path: "swift-ssh-silent")
        try Data().write(to: fault)
        defer { try? FileManager.default.removeItem(at: fault) }
        try await until("real SSH keepalive closes the silently lost pane", seconds: 28) { pane.isClosed }
        try FileManager.default.removeItem(at: fault)
        monitor.schedule(.network)
        try await until("network recovery snapshot pass finished") {
            workspace.systemConnectionRecoveryTitle == verifiedTitle(.network)
        }
        #expect(workspace.daemonPID == health.pid && workspace.eventStreamOnline)
        #expect(workspace.recoveredSnippet == draft)
        #expect(workspace.terminal === pane && workspace.tabs.live.isEmpty)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "awake\n")

        workspace.openTerminal(for: pane.host, reopening: pane)
        let replacement = try #require(workspace.terminal)
        try await until("user explicitly reopens terminal") { replacement.commandInputReady }
        #expect(replacement !== pane && replacement.terminalId != terminalID)
        type("echo recovered >> m9-explicit-input\r", into: replacement)
        try await until("fresh shell executes the new input") {
            (try? String(contentsOf: marker, encoding: .utf8)) == "awake\nrecovered\n"
        }
        #expect(workspace.recoveredSnippet == draft)
        print("SIMULATED network change: same daemon recovered, old pane stayed offline until explicit reopen, previous input ran once")
        workspace.removeTerminal(replacement)
    }

    private func verifiedTitle(_ trigger: SystemConnectionTrigger) -> String {
        "\(trigger.title) · \(SystemConnectionRecovery<Int>.Phase.verified.title)"
    }

    private func type(_ text: String, into pane: TerminalSession) {
        pane.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func until(_ label: String, seconds: Int = 10, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
