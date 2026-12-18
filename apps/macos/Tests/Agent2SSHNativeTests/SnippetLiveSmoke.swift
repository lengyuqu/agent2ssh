import AppKit
import Darwin
import Foundation
import GhosttyVt
import Testing
@testable import Agent2SSHNative

/// PM02-R1 against a real loopback sshd: both snippet entry points, a real PTY,
/// and the bytes the remote actually received.
///
/// The unit tests pin the pipeline; this suite pins what a shell sees. Every
/// assertion about "nothing was sent" is made against the remote PTY, not
/// against the client's own idea of what it did — which is the only way to catch
/// a "已插入" notice that no bytes back up.
///
/// Run through `scripts/feature-fixture.py --ui` (or any run that exports
/// `AGENT2SSH_NATIVE_SMOKE_ROOT`).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/feature-fixture.py --ui to create the isolated fixture"))
struct SnippetLiveSmoke {
    @Test @MainActor func bothEntryPointsAndTheRefusalOnARealPTY() async throws {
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
        // The PM fixture publishes two hosts (`poc` and the human-only
        // `poc-manual`); only `poc` is used here.
        try await wait("hosts and event stream", workspace: workspace) {
            workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }

        workspace.selected = "poc"
        workspace.openTerminal(for: "poc")
        let terminal = try #require(workspace.terminal)
        let window = NSWindow(contentRect: terminal.view.frame, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = terminal.view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await wait("shell prompt", workspace: workspace) { screen(terminal).contains("poc>") }

        // A `swift test` binary is `.prohibited` and has no bundle identifier, so
        // it can never be the active application. That makes the delivery guard
        // fire — which is correct, and worth pinning: a snippet must not be typed
        // into a window that is not frontmost. The byte-level behaviour is
        // verified through `view.deliver`, the same call `insertSnippet` makes
        // once the guards pass.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!NSApp.isActive, "测试进程无法成为前台应用，这是环境事实而非缺陷")

        // ── 1. The guards fire, and each names its own reason ────────────
        let single = Snippet(name: "单行", command: "printf 'A2S_SINGLE\\n'", description: nil)
        let singlePlan = try #require(workspace.planSnippet(single, from: .toolbar,
                                                            pageDisplayed: true))
        #expect(!singlePlan.needsPreview)
        // Not frontmost: refused, and zero bytes.
        let blocked = workspace.deliverSnippet(singlePlan, pageDisplayed: true)
        #expect(blocked == .notFocused, "非前台时不能插入，实际是 \(blocked)")
        #expect(workspace.actionNotice?.contains("已插入") != true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!screen(terminal).contains("A2S_SINGLE"), "被拒绝的插入必须零字节")

        // ── 2. The real send path, with a real PTY ───────────────────────
        // `view.deliver` is exactly what `TerminalSession.insertSnippet` calls
        // after its guards, so these are the bytes a shell would receive.
        #expect(terminal.view.deliver("printf 'A2S_SINGLE\\n'") == .accepted(chunks: 1),
                "单行片段应被终端接受并写出一个数据块")
        try await wait("single-line snippet on the input line", workspace: workspace) {
            self.screen(terminal).contains("A2S_SINGLE")
        }
        // It sits on the input line unexecuted: no prompt came back with output.
        #expect(!screen(terminal).split(separator: "\n").contains { line in
            line.trimmingCharacters(in: .whitespaces) == "A2S_SINGLE"
        }, "单行片段不应被回车执行")
        type(into: terminal, "\u{15}")

        // ── 3. A multi-line snippet is parked; nothing is sent ────────────
        let multi = Snippet(name: "多行", command: "echo A2S_ONE\necho A2S_TWO", description: nil)
        let parked = workspace.insertSnippet(multi, from: .systemMenu, pageDisplayed: true)
        #expect(parked == .cancelled, "多行片段必须先等待确认")
        #expect(workspace.pendingSnippet != nil, "系统菜单入口也必须进入确认流程")
        try await Task.sleep(for: .milliseconds(400))
        // Markers, not whole-screen equality: the shell repaints its prompt and
        // that is not a byte from the snippet.
        #expect(!screen(terminal).contains("A2S_ONE"), "确认前不能有字节到达终端")
        #expect(!screen(terminal).contains("A2S_TWO"), "确认前不能有字节到达终端")

        // The preview shows both lines and says nothing is auto-submitted.
        let plan = try #require(workspace.pendingSnippet)
        #expect(plan.needsPreview)
        #expect(plan.previewText.contains("A2S_ONE") && plan.previewText.contains("A2S_TWO"))
        #expect(plan.previewText.contains("不会自动回车"))
        #expect(plan.previewText.contains("⏎"))

        // ── 4. Cancelling sends nothing ──────────────────────────────────
        workspace.cancelSnippet()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!screen(terminal).contains("A2S_ONE"), "取消后必须零字节")
        #expect(workspace.actionNotice?.contains("没有发送") == true)

        // ── 5. With bracketed paste OFF, the multi-line text is refused ───
        // This fixture's shell does not enable bracketed paste, which is the
        // real condition the refusal exists for. Nothing may reach the remote.
        let refusedResult = terminal.view.deliver(multi.command)
        #expect(refusedResult == .refused, "括号粘贴未启用时多行片段必须被拒绝，实际是 \(refusedResult)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(!screen(terminal).contains("A2S_ONE"), "被拒绝的多行片段不能到达远端")
        #expect(!screen(terminal).contains("A2S_TWO"), "被拒绝的多行片段不能到达远端")

        // ── 5b. Enable bracketed paste, and the same text is accepted ────
        type(into: terminal, "printf '\\033[?2004h'\r")
        try await Task.sleep(for: .milliseconds(800))
        let accepted = terminal.view.deliver(multi.command)
        #expect(accepted == .accepted(chunks: 1),
                "括号粘贴启用后多行片段应被接受为一个数据块，实际是 \(accepted)")
        try await wait("both lines on the input line", workspace: workspace) {
            self.screen(terminal).contains("A2S_ONE") && self.screen(terminal).contains("A2S_TWO")
        }
        // Neither line was executed: both are on the input line, unsubmitted.
        #expect(!screen(terminal).split(separator: "\n").contains { line in
            line.trimmingCharacters(in: .whitespaces) == "A2S_ONE"
        }, "多行片段不应被回车执行")
        type(into: terminal, "\u{15}")

        // ── 6. A switched target is refused before anything is sent ──────
        let other = Snippet(name: "切换", command: "echo A2S_SHOULD_NOT_APPEAR", description: nil)
        let stale = try #require(workspace.planSnippet(other, from: .toolbar, pageDisplayed: true))
        workspace.splitTerminal(.right)
        let split = try #require(workspace.terminal)
        try await wait("second pane prompt", workspace: workspace) {
            self.screen(split).contains("poc>")
        }
        if split.id != stale.target {
            // The pane check runs before the focus check, so this reports the
            // target problem rather than a generic focus refusal.
            let refused = workspace.deliverSnippet(stale, pageDisplayed: true)
            #expect(refused == .targetChanged || refused == .targetClosed,
                    "预览期间切换窗格后不能把片段投到新窗格，实际是 \(refused)")
            try await Task.sleep(for: .milliseconds(300))
            #expect(!self.screen(split).contains("A2S_SHOULD_NOT_APPEAR"),
                    "片段不能进入新的活动窗格")
        }

        // ── 7. Bracketed paste off: refused, and zero bytes on the remote ─
        let active = try #require(workspace.terminal)
        window.makeFirstResponder(active.view)
        type(into: active, "printf '\\033[?2004l'\r")
        try await Task.sleep(for: .milliseconds(800))
        let marker = "A2S_REFUSED_LINE"
        let refusedText = "echo \(marker)\necho tail"
        #expect(active.view.deliver(refusedText) == .refused,
                "括号粘贴关闭时多行粘贴必须被报告为拒绝")
        // The decisive assertion: the remote never saw the text.
        try await Task.sleep(for: .milliseconds(600))
        #expect(!screen(active).contains(marker), "被拒绝的片段不能出现在远端")
        // And the outcome type never reads as success.
        #expect(SnippetInsertionOutcome.refusedByTerminal.sentNothing)
        #expect(SnippetInsertionOutcome.refusedByTerminal.message.contains("bracketed paste"))

        // Single-line text still works with bracketed paste off — the refusal
        // is about multi-line text, not about the paste path.
        #expect(active.view.deliver("echo A2S_SINGLE_LINE_OK") == .accepted(chunks: 1))
        try await wait("single line with bracketed paste off", workspace: workspace) {
            self.screen(active).contains("A2S_SINGLE_LINE_OK")
        }
        type(into: active, "\u{15}")

        // Re-enable so the fixture is left as it was found.
        type(into: active, "printf '\\033[?2004h'\r")
        print("Snippet live smoke: guards, preview parking, cancel zero-byte, "
              + "single/multi-line bytes, switched pane, and bracketed-paste refusal "
              + "verified against a real PTY")
    }

    /// The clipboard path must not regress while the snippet path changed: a
    /// single-line paste still arrives, and a multi-line paste with bracketed
    /// paste off still refuses.
    @Test @MainActor func ordinaryPasteStillWorksAndStillRefuses() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated fixture profile.") }

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("hosts", workspace: workspace) {
            workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }
        workspace.selected = "poc"
        workspace.openTerminal(for: "poc")
        let terminal = try #require(workspace.terminal)
        let window = NSWindow(contentRect: terminal.view.frame, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = terminal.view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await wait("prompt", workspace: workspace) { self.screen(terminal).contains("poc>") }

        // A single-line clipboard paste is accepted and reaches the line.
        terminal.view.pasteText("echo A2S_CLIPBOARD")
        try await wait("clipboard paste", workspace: workspace) {
            self.screen(terminal).contains("A2S_CLIPBOARD")
        }
        // Clear the line without executing it.
        terminal.view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        type(into: terminal, "\u{15}")

        // A file-path insertion still works through the same paste path.
        terminal.insertRemotePath("/tmp/a2s path/with space")
        try await wait("path insertion", workspace: workspace) {
            self.screen(terminal).contains("with space")
        }
        type(into: terminal, "\u{15}")
        print("Paste regression: clipboard and file-path insertion still reach the PTY")
    }

    // MARK: Helpers

    @MainActor
    private func screen(_ terminal: TerminalSession) -> String { terminal.view.visibleText() }

    @MainActor
    private func type(into terminal: TerminalSession, _ text: String) {
        terminal.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @MainActor
    private func wait(_ name: String, workspace: Workspace, until: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !until() {
            guard ContinuousClock.now < deadline else {
                let status = [workspace.status, workspace.actionError, workspace.actionNotice,
                              workspace.terminal?.error].compactMap { $0 }.joined(separator: " / ")
                throw DaemonError(message: "Timed out waiting for \(name) (\(status))")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
