import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M9_01_ROOT"] != nil,
                "Run scripts/m9-01-live.py with the candidate app"))
@MainActor
struct M9ClipboardLiveTests {
    @Test func realPTYClipboardConsentAndRedaction() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M9_01_ROOT"])
        let root = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let settings = try DaemonSettings()
        try #require(root.lastPathComponent.hasPrefix("a9-01-"))
        try #require(["/private/tmp", "/tmp"].contains(root.deletingLastPathComponent().path))
        let profile = root.appending(path: "profile").resolvingSymlinksInPath()
        try #require(profile.path == settings.directory.resolvingSymlinksInPath().path)
        let daemon = Daemon(settings: settings)
        let health = try await daemon.prepare()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == profile.path)
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await until("workspace and copy redaction ready") {
            workspace.available && workspace.supports(.redactClipboard) && workspace.hosts.contains { $0.name == "poc" }
        }
        let host = try #require(workspace.hosts.first)
        let board = NSPasteboard(name: .init("a2s.m9-01.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let clipboard = ClipboardCopyCenter()
        clipboard.redact = { try await workspace.redactClipboard($0) }
        clipboard.writeClipboard = { text in
            board.clearContents()
            return board.setString(text, forType: .string)
        }
        try #require(clipboard.writeClipboard("before"))

        let first = TerminalSession(profile: host, number: 1, clipboardWindowReady: { _, _ in true })
        let second = TerminalSession(profile: host, number: 2, clipboardWindowReady: { _, _ in true })
        defer {
            first.close()
            second.close()
        }
        first.view.copyCenter = clipboard
        second.view.copyCenter = clipboard
        first.start(on: daemon)
        second.visible = false
        second.start(on: daemon)
        try await until("two real SSH PTYs") {
            first.isAttached && second.isAttached && first.cwd != nil && second.cwd != nil
        }
        #expect(first.terminalId != second.terminalId)
        let a = try pane(first, under: root)
        let b = try pane(second, under: root)

        let secret = "M9_SECRET 中文"
        let encoded = Data(secret.utf8).base64EncodedString()
        try send(["\u{1B}", "]52;c;\(encoded.prefix(3))", "\(encoded.dropFirst(3))\u{1B}", "\\",
                  "M9_ACTIVE_END\r\n"], to: a)
        try await until("split ST request") { first.clipboardRequest?.byteCount == secret.utf8.count }
        let allow = try #require(first.clipboardRequest?.id)
        #expect(board.string(forType: .string) == "before")
        await first.confirmClipboardRequest(allow)
        #expect(board.string(forType: .string) == "[redacted] 中文")
        try await finished("M9_ACTIVE_END", on: first, pipe: a)
        #expect(!first.view.visibleText().contains(encoded))

        try send(["\u{1B}]52;;VEVTVC1ERU5Z\u{07}", "M9_DENY_END\r\n"], to: a)
        try await until("BEL request with default selector") { first.clipboardRequest != nil }
        first.denyClipboardRequest(try #require(first.clipboardRequest?.id))
        #expect(first.clipboardRequest == nil)
        #expect(board.string(forType: .string) == "[redacted] 中文")
        try await finished("M9_DENY_END", on: first, pipe: a)

        try send(["\u{1B}]52;c;?\u{07}", "\u{1B}]52;cc;YQ==\u{07}", "\u{1B}]52;c;/w==\u{07}",
                  "M9_REJECT_END\r\n"], to: a)
        try send(["\u{1B}]52;c;YQ==\u{07}", "M9_BACKGROUND_END\r\n"], to: b)
        try await finished("M9_REJECT_END", on: first, pipe: a)
        try await finished("M9_BACKGROUND_END", on: second, pipe: b)
        #expect(first.clipboardRequest == nil)
        #expect(second.clipboardRequest == nil)
        #expect(!FileManager.default.fileExists(atPath: a.appending(path: "received").path))
        #expect(board.string(forType: .string) == "[redacted] 中文")

        try send(["\u{1B}]52;c;YQ==\u{07}", "M9_STALE_END\r\n"], to: a)
        try await until("request before switching panes") { first.clipboardRequest != nil }
        let stale = try #require(first.clipboardRequest?.id)
        first.visible = false
        second.visible = true
        await first.confirmClipboardRequest(stale)
        #expect(first.clipboardRequest == nil)
        #expect(board.string(forType: .string) == "[redacted] 中文")

        try send(["\u{1B}]52;c;WQ==\u{07}", "M9_REDACTION_END\r\n"], to: b)
        try await until("request before redaction") { second.clipboardRequest != nil }
        let inflight = try #require(second.clipboardRequest?.id)
        var redactionStarted = false
        var redactContinuation: CheckedContinuation<Void, Never>?
        defer { redactContinuation?.resume() }
        clipboard.redact = { text in
            await withCheckedContinuation {
                redactContinuation = $0
                redactionStarted = true
            }
            return try await workspace.redactClipboard(text)
        }
        let copying = Task { await second.confirmClipboardRequest(inflight) }
        try await until("copy is in the redaction pipeline") { redactionStarted }
        second.view.clipboardWindowLost()
        redactContinuation?.resume()
        redactContinuation = nil
        await copying.value
        #expect(board.string(forType: .string) == "[redacted] 中文")
        try await finished("M9_REDACTION_END", on: second, pipe: b)

        try send(["\u{1B}]52;c;Yg==\u{07}", "M9_DISCONNECT_END\r\n"], to: b)
        try await until("request before disconnect") { second.clipboardRequest != nil }
        let disconnected = try #require(second.clipboardRequest?.id)
        try await finished("M9_DISCONNECT_END", on: second, pipe: b)
        try "exit\n".write(to: b.appending(path: "commands"), atomically: true, encoding: .utf8)
        try await until("remote PTY closed") { second.isClosed }
        await second.confirmClipboardRequest(disconnected)
        #expect(second.clipboardRequest == nil)
        #expect(board.string(forType: .string) == "[redacted] 中文")
    }

    private func pane(_ session: TerminalSession, under root: URL) throws -> URL {
        let path = try #require(session.cwd)
        let pane = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        try #require(pane.deletingLastPathComponent().path == root.path && pane.lastPathComponent.hasPrefix("pty-"))
        return pane
    }

    private func send(_ frames: [String], to pane: URL) throws {
        let hex = frames.map { Data($0.utf8).map { String(format: "%02x", $0) }.joined() }
        try hex.joined(separator: "\n").write(to: pane.appending(path: "commands"), atomically: true, encoding: .utf8)
    }

    private func finished(_ marker: String, on pane: TerminalSession, pipe: URL) async throws {
        try await until(marker) {
            pane.view.visibleText().contains(marker)
                && !FileManager.default.fileExists(atPath: pipe.appending(path: "working").path)
        }
    }

    private func until(_ description: String, _ ready: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(12)
        while !ready() {
            guard clock.now < deadline else { throw DaemonError(message: "Timed out: " + description) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
