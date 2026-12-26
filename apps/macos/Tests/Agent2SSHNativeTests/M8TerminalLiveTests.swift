import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M8_05_ROOT"] != nil,
                "Run scripts/m8-05-live.py --swift-live"))
@MainActor
struct M8TerminalLiveTests {
    @Test func silentSSHEndsThePaneAndExplicitReopenDoesNotReplay() async throws {
        let settings = try DaemonSettings()
        let rootPath = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M8_05_ROOT"])
        let root = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath()
        let scratch = root.deletingLastPathComponent()
        try #require(scratch.lastPathComponent.hasPrefix("a8-05-"))
        try #require(["/private/tmp", "/tmp"].contains(scratch.deletingLastPathComponent().path))
        try #require(root.appending(path: "profile").path == settings.directory.resolvingSymlinksInPath().path)
        let service = Daemon(settings: settings)
        let health = try await service.prepare()
        await service.cancel()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path ==
                     settings.directory.resolvingSymlinksInPath().path)
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await until("workspace ready") {
            workspace.available && workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }

        for _ in 0..<3 {
            workspace.openTerminal(for: "poc", newTab: true)
            let first = try #require(workspace.terminal)
            workspace.openTerminal(for: "poc", newTab: true)
            let second = try #require(workspace.terminal)
            try await until("both workspace tabs attached") { first.isAttached && second.isAttached }
            #expect(first.terminalId != second.terminalId)
            workspace.removeTerminal(first)
            #expect(first.isClosed && second.isAttached && workspace.terminal === second)
            workspace.removeTerminal(second)
            #expect(second.isClosed && workspace.tabs.live.isEmpty)
        }

        workspace.openTerminal(for: "poc", newTab: true)
        let original = try #require(workspace.terminal)
        try await until("interactive prompt") { original.isAttached && original.commandInputReady }
        let marker = root.appending(path: "files/native-unknown")
        type("echo dispatched >> native-unknown; sleep 35\r", into: original)
        try await until("shell started command") {
            (try? String(contentsOf: marker, encoding: .utf8)) == "dispatched\n"
        }
        let lostLink = root.appending(path: "swift-ssh-silent")
        try Data().write(to: lostLink)
        defer { try? FileManager.default.removeItem(at: lostLink) }
        let lostAt = ContinuousClock.now
        try await until("silent terminal closed", seconds: 28) { original.isClosed }
        #expect(original.commandBlocks.last?.state == .connectionEnded)
        #expect(workspace.available && workspace.eventStreamOnline)
        let oldID = try #require(original.terminalId)
        try FileManager.default.removeItem(at: lostLink)

        workspace.openTerminal(for: original.host, reopening: original)
        let replacement = try #require(workspace.terminal)
        try await until("fresh terminal attached") { replacement.isAttached && replacement.commandInputReady }
        #expect(replacement !== original && replacement.terminalId != oldID)
        type("printf 'NATIVE_%s\\n' WORKS\r", into: replacement)
        try await until("fresh terminal executes explicit input") {
            replacement.view.visibleText().contains("NATIVE_WORKS")
        }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "dispatched\n")
        print("M8 native silent-link detection plus explicit reopen took \(lostAt.duration(to: .now))")
        workspace.removeTerminal(replacement)
        #expect(replacement.isClosed && workspace.tabs.live.isEmpty)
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
