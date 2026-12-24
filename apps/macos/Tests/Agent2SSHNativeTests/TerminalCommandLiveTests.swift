import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_TERMINAL_COMMAND_ROOT"] != nil,
                              "Run scripts/shared-core-live.py --terminal-commands"))
@MainActor
struct TerminalCommandLiveTests {
    private func until(_ label: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "Timeout: " + label) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func type(_ text: String, into session: TerminalSession) {
        session.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @Test func actualSSHCommandBoundariesCopyAndPaneHistory() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_TERMINAL_COMMAND_ROOT"])
        try #require(path.hasPrefix("/private/tmp/a2s-sh-"))
        let root = URL(fileURLWithPath: path)
        let settings = try DaemonSettings(environment: ProcessInfo.processInfo.environment)
        try #require(settings.directory.resolvingSymlinksInPath().path == root.appending(path: "profile").resolvingSymlinksInPath().path)
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await until("fixture online") { workspace.available && workspace.hosts.contains { $0.name == "poc" } }
        _ = NSApplication.shared
        workspace.openTerminal(for: "poc")
        let first = try #require(workspace.terminal)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 890, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalSplitView(
            tab: try #require(workspace.tabs.currentTab), workspace: workspace, layout: testLayoutPreferences()))
        window.orderFrontRegardless()
        defer { window.close() }
        try await until("plain Bash prompt") { first.isAttached && first.commandInputReady }
        let command = "printf 'LIVE_%s\\n' OUTPUT_ONLY; printf 'password=fixture-secret\\n'"
        type(command + "\r", into: first)
        try await until("actual completed inferred block") {
            first.commandBlocks.last?.state == .promptReturned && first.commandInputReady
        }
        let block = try #require(first.commandBlocks.last)
        #expect(block.command == command)
        #expect(block.origin == .inferred)
        let output = try #require(first.view.terminal.commandBlockText(block.id))
        #expect(output.contains("LIVE_OUTPUT_ONLY"))
        #expect(output.contains("password=fixture-secret"))
        #expect(first.commandHistory.first?.text == command)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        workspace.clipboard.writeClipboard = { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        let copy = await first.view.copyCommandBlock(block.id, image: false)
        guard case .copied = copy else { throw DaemonError(message: "Command block copy failed") }
        let redacted = try #require(pasteboard.string(forType: .string))
        #expect(redacted.contains("LIVE_OUTPUT_ONLY"))
        #expect(redacted.contains("[REDACTED:password]"))
        #expect(!redacted.contains("fixture-secret"))
        let imageCopy = await first.view.copyCommandBlock(block.id, image: true, imagePasteboard: pasteboard)
        guard case .copied = imageCopy else { throw DaemonError(message: "Command image copy failed") }
        let png = try #require(pasteboard.data(forType: .png))
        #expect(png.count > 1000)
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_EVIDENCE"]))
        try png.write(to: evidence.appending(path: "redacted-command-block.png"))

        // Advance the actual scrollback, then locate the original block.
        type("seq 1 90\r", into: first)
        try await until("scrolling command complete") {
            first.commandBlocks.count == 2 && first.commandInputReady
        }
        #expect(first.view.terminal.commandBlockText(block.id)?.contains("LIVE_OUTPUT_ONLY") == true)
        #expect(first.view.locateCommandBlock(block.id))
        #expect(first.view.visibleText().contains("LIVE_OUTPUT_ONLY"))
        #expect(first.commandHistory.count == 2)
        let longBlock = try #require(first.commandBlocks.last)
        let uncompressed = try #require(first.view.terminal.commandBlockText(longBlock.id))
        let dimensions = first.view.terminalDimensions
        #expect(first.view.locateCommandBlock(longBlock.id))
        #expect(first.view.toggleCommandFold(longBlock.id))
        #expect(first.view.terminal.commandFoldStates[longBlock.id] == .folded(hiddenRows: 90))
        #expect(!first.view.visibleText().split(separator: "\n").contains("10"))
        #expect(first.view.terminal.commandBlockText(longBlock.id) == uncompressed)
        #expect(first.view.terminalDimensions == dimensions)
        #expect(first.view.toggleCommandFold(longBlock.id))
        #expect(first.view.visibleText().split(separator: "\n").contains("10"))
        #expect(first.view.toggleCommandFold(longBlock.id))

        // An interactive program may print a prompt-like line; only the
        // original shell prompt can re-arm inferred history.
        let readCommand = "printf 'Answer> '; read answer; printf 'GOT_%s\\n' \"$answer\""
        type(readCommand + "\r", into: first)
        try await until("interactive program prompt") {
            first.view.visibleText().trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("Answer>")
        }
        #expect(!first.commandInputReady)
        type("program-input\r", into: first)
        try await until("interactive program returned to Bash") {
            first.commandInputReady && first.view.visibleText().contains("GOT_program-input")
        }
        #expect(first.commandHistory.first?.text == readCommand)
        #expect(!first.commandHistory.contains { $0.text == "program-input" })

        // Repainting an active row can reuse the same Ghostty reference.
        // The new screen content must be visible without an explicit unfold.
        let watched = "printf 'OLD_FOLD_WATCH\\n'"
        type(watched + "\r", into: first)
        try await until("repaint fixture block completed") {
            first.commandHistory.first?.text == watched && first.commandInputReady
        }
        let watchedID = try #require(first.commandBlocks.last?.id)
        try #require(first.view.toggleCommandFold(watchedID))
        #expect(!first.view.visibleText().split(separator: "\n").contains("OLD_FOLD_WATCH"))
        let repaint = "printf '\\033[2A\\r\\033[2KREPAINTED\\033[2B\\r\\n'"
        type(repaint + "\r", into: first)
        try await until("replacement in former folded row is visible") {
            first.commandInputReady && first.view.visibleText().split(separator: "\n").contains("REPAINTED")
        }
        #expect(first.view.terminal.commandFoldStates[watchedID] == nil)
        #expect(!first.view.toggleCommandFold(watchedID))

        // New SSH shell with real Bash prompt integration. The marker file
        // only exists within this disposable fixture and selects its rcfile.
        let marker = root.appending(path: "semantic-mode")
        try Data().write(to: marker)
        defer { try? FileManager.default.removeItem(at: marker) }
        first.openCommandPanel(.history)
        workspace.splitTerminal(.right, host: "poc-b")
        let second = try #require(workspace.terminal)
        try #require(second !== first)
        #expect(first.commandPanel == nil)
        try await until("semantic prompt on distinct SSH terminal") {
            second.isAttached && second.commandInputReady && second.view.visibleText().contains("semantic>")
        }
        #expect(second.commandHistory.isEmpty)
        type("false\r", into: second)
        try await until("shell-reported command exit") {
            second.commandBlocks.last?.state == .finished && second.commandInputReady
        }
        let semantic = try #require(second.commandBlocks.last)
        #expect(semantic.origin == .shell)
        #expect(semantic.exitCode == 1)
        #expect(semantic.command == "false")
        #expect(second.commandHistory.map(\.text) == ["false"])
        let firstLine = "printf '%s\\n' 'line one"
        let secondLine = "line two'"
        type(firstLine + "\r", into: second)
        try await until("semantic Bash continuation prompt") {
            second.view.visibleText().trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("continuation>")
        }
        #expect(!second.commandInputReady)
        type(secondLine + "\r", into: second)
        try await until("one multiline shell command finished") {
            second.commandInputReady && second.commandBlocks.last?.state == .finished
        }
        #expect(second.commandBlocks.count == 2)
        #expect(second.commandBlocks.last?.exitCode == 0)
        #expect(second.commandHistory.map(\.text) == [firstLine + "\n" + secondLine, "false"])
        #expect(first.commandHistory.map(\.text) == [repaint, watched, readCommand, "seq 1 90", command])
        print("PASS native command blocks: real SSH fallback and interactive input, in-place fold and unfold, active-row repaint, redacted copy PNG, OSC 133 exit code and multiline continuation, independent split history")
    }
}
