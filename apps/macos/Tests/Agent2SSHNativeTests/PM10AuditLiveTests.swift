import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM10 against a real PTY and a real daemon.
///
/// The unit tests pin the rules; this suite pins what a shell actually receives.
/// Every assertion about "nothing was sent" is made against the remote terminal,
/// not against the client's own idea of what it did — which is the only way to
/// catch an "已插入" notice that no bytes back up.
///
/// Run through `scripts/feature-fixture.py --tests PM10AuditLiveTests`, which
/// creates the isolated profile this suite requires.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/feature-fixture.py to create the isolated fixture"))
struct PM10AuditLiveTests {
    @MainActor private func wait(_ label: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "等待超时：\(label)")
            }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    /// The screen the remote PTY actually shows.
    @MainActor private func screen(_ session: TerminalSession) -> String {
        session.view.visibleText()
    }

    private func entry(_ command: String, host: String) -> AuditEntry {
        let payload: [String: Any] = [
            "id": UUID().uuidString, "ts": APITime.string(.now), "host": host,
            "command": command, "duration_ms": 12, "risk_level": "low", "action": "exec",
        ]
        return try! Daemon.decode(AuditEntry.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    @Test @MainActor func auditInsertionReachesTheRealPTYWithoutSubmitting() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated fixture profile.") }

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("hosts and event stream") {
            workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }

        workspace.selected = "poc"
        workspace.openTerminal(for: "poc")
        let terminal = try #require(workspace.terminal)
        let window = NSWindow(contentRect: terminal.view.frame,
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = terminal.view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await wait("shell prompt") { self.screen(terminal).contains("poc>") }

        // ── 1. The audit page cannot deliver while it is showing ─────────
        // This is the state the audit page is in when the user clicks "insert":
        // the terminal page is hidden. The guard must refuse — the fix is the
        // page switch, never removing the guard.
        workspace.tabs.displayed = false
        let plan = try #require(workspace.planSnippet(
            Snippet(name: "审计命令", command: "echo A2S_PM10_AUDIT", description: nil),
            from: .other, pageDisplayed: workspace.tabs.displayed))
        let hidden = workspace.deliverSnippet(plan, pageDisplayed: workspace.tabs.displayed)
        #expect(hidden == .pageHidden, "审计页隐藏终端时必须拒绝投递，实际 \(hidden)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(!screen(terminal).contains("A2S_PM10_AUDIT"), "被拒绝的投递必须零字节")

        // ── 2. After switching back, the same text reaches the real PTY ──
        workspace.tabs.displayed = true
        window.makeFirstResponder(terminal.view)
        // The delivery guard also requires the app to be frontmost, which a test
        // process cannot be; `view.deliver` is exactly the call `insertSnippet`
        // makes once the guards pass, so the bytes below are what a shell sees.
        let delivered = terminal.view.deliver("echo A2S_PM10_AUDIT")
        #expect(delivered == .accepted(chunks: 1), "单行审计命令应被终端接受，实际 \(delivered)")
        try await wait("audit command on the input line") {
            self.screen(terminal).contains("A2S_PM10_AUDIT")
        }
        // It sits unexecuted: no output line, and no prompt came back.
        #expect(!screen(terminal).split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "A2S_PM10_AUDIT"
        }, "插入不得自动回车执行")
        terminal.view.deliver("\u{15}")

        // ── 3. The insertion never carries a line terminator ────────────
        let insertion = try #require(SnippetInsertion.prepare("echo A2S_PM10_NO_NEWLINE"))
        #expect(!insertion.text.hasSuffix("\n"))
        #expect(!insertion.text.hasSuffix("\r"))
        #expect(!insertion.needsPreview, "单行命令不需要预览")

        // ── 4. A multi-line command keeps its breaks and demands a preview ─
        let multi = try #require(SnippetInsertion.prepare("echo A2S_PM10_ONE\necho A2S_PM10_TWO"))
        #expect(multi.needsPreview)
        #expect(multi.lineBreaks == 1)
        #expect(multi.text.contains("A2S_PM10_TWO"))

        // ── 5. A `local` record never lands on the SSH pane ─────────────
        // The acceptance scenario: `poc` open, a local audit record opened. The
        // mapping has to say "local", not "whatever pane is active".
        let localEntry = entry("echo A2S_PM10_LOCAL_ONLY", host: "local")
        let mapping = AuditTargetMapping.of(host: localEntry.host, hosts: workspace.hosts)
        #expect(mapping == .local)
        #expect(mapping.target == .local)
        #expect(mapping.target != .host("poc"), "本机记录不得映射到 SSH 主机")

        // ── 6. A missing alias is refused, not guessed ──────────────────
        let staleEntry = entry("echo A2S_PM10_STALE", host: "poc-deleted")
        let stale = AuditTargetMapping.of(host: staleEntry.host, hosts: workspace.hosts)
        #expect(stale == .missingHost("poc-deleted"))
        #expect(stale.target == nil, "失效别名不得映射到任何目标")

        // ── 7. Two panes on one host are two targets ────────────────────
        workspace.splitTerminal(.right)
        let second = try #require(workspace.terminal)
        try await wait("second pane prompt") { self.screen(second).contains("poc>") }
        #expect(second.id != terminal.id, "同名窗格必须是不同身份")
        // The frozen pane id is what identifies the target; a host comparison
        // would treat these two as one.
        #expect(second.host == terminal.host)

        // ── 8. A non-command record is not replayed ────────────────────
        let ptyRow = try! Daemon.decode(AuditEntry.self,
            from: try! JSONSerialization.data(withJSONObject: [
                "id": UUID().uuidString, "ts": APITime.string(.now), "host": "poc",
                "command": "terminal command echo A2S_PM10_PTY", "duration_ms": 0,
                "risk_level": "low", "action": "terminal_send", "outcome": "submitted",
            ]))
        #expect(!AuditReplay.of(ptyRow).isReplayable, "PTY 记录不得被当作可重放命令")
        #expect(!screen(terminal).contains("A2S_PM10_PTY"), "PTY 记录不得被插入")
    }
}
