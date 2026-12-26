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

    @Test func hotAppearanceAcrossRealSplitPTYs() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_TERMINAL_COMMAND_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-sh-"))
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_EVIDENCE"]))
        let prefs = AppearancePreferences.shared
        let saved = (prefs.terminalFontID, prefs.terminalFontSize, prefs.terminalPalette)
        let workspace = Workspace()
        workspace.start()
        defer {
            workspace.stop()
            prefs.setTerminalFontID(saved.0)
            prefs.setTerminalFontSize(saved.1)
            prefs.setTerminalPalette(saved.2)
        }
        try await until("fixture online") { workspace.available && workspace.hosts.contains { $0.name == "poc" } }
        _ = NSApplication.shared
        workspace.tabs.displayed = true
        prefs.setTerminalFontID(nil)
        prefs.setTerminalFontSize(13)
        prefs.setTerminalPalette(.dark)
        workspace.openTerminal(for: "poc")
        let first = try #require(workspace.terminal)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalSplitView(
            tab: try #require(workspace.tabs.currentTab), workspace: workspace, layout: testLayoutPreferences()))
        window.orderFrontRegardless()
        defer { window.close() }
        try await until("first pane") { first.commandInputReady && first.view.bounds.width > 900 }
        workspace.splitTerminal(.right, host: "poc-b")
        let second = try #require(workspace.terminal)
        try #require(first !== second)
        try await until("two panes") { second.commandInputReady && first.view.bounds.width < 600 }
        let panes = [first, second]
        let ids = panes.map(\.terminalId)
        let sample = "printf '\\033[1;32mF24\\033[0m \\033[31mred\\033[0m \\033[3;34mblue\\033[0m\\n" +
            "中文 🙂 e\u{301}\\tTAB\\n┌────┐\\n│ ABC│\\n└────┘\\n\\033[38;5;208m256\\033[0m " +
            "\\033[38;2;90;200;150mRGB\\033[0m\\n" + String(repeating: "abcdefghij", count: 8) + "\\n'"
        for pane in panes {
            workspace.selectTerminal(pane)
            type(sample + "\r", into: pane)
            try await until("sample output") {
                pane.commandInputReady && pane.view.visibleText().contains("└────┘")
            }
        }
        let block = try #require(first.commandBlocks.last)
        let raw = try #require(first.view.terminal.commandBlockText(block.id))
        let replay = ReplayTerminalView(cols: 56, rows: 10)
        replay.frame = NSRect(x: 0, y: 0, width: 620, height: 260)
        replay.feed(Data("\u{1b}[1;32mF24\u{1b}[0m 中文 🙂 e\u{301}\tTAB\r\n┌────┐\r\n│ ABC│\r\n└────┘".utf8))
        let replayText = replay.visibleText
        var pids: [String] = []
        let modes: [(String?, Int, TerminalPaletteChoice)] = [
            (nil, 13, .dark), ("Menlo-Regular", 13, .githubDark),
            ("Menlo-Regular", 16, .tokyoNight), ("Menlo-Regular", 16, .dracula),
            ("Menlo-Regular", 16, .nord), ("Menlo-Regular", 16, .solarizedLight),
            ("Menlo-Regular", 16, .amber), (nil, 13, .system)
        ]
        for (index, mode) in modes.enumerated() {
            let (font, size, palette) = mode
            let before = panes.map { $0.view.terminalDimensions }
            first.view.selectAll(nil)
            let selection = try #require(first.view.terminal.copySelection())
            prefs.setTerminalPalette(palette)
            #expect(first.view.terminal.copySelection() == selection)
            for (i, pane) in panes.enumerated() {
                #expect(pane.view.terminalDimensions == before[i])
            }
            prefs.setTerminalFontID(font)
            prefs.setTerminalFontSize(size)
            #expect(first.view.terminal.copySelection()?.contains("└────┘") == true)
            #expect(replay.visibleText == replayText && !replay.acceptsFirstResponder)
            #expect(first.view.terminal.commandBlockText(block.id) == raw)
            try await Task.sleep(for: .milliseconds(250))
            let tag = "\(index)-\(palette.rawValue)-\(size)"
            first.view.terminal.clearSelection()
            first.view.feed(Data())
            try capture(first.view, to: evidence.appending(path: "terminal-\(tag).png"))
            if index == 6 {
                try capture(replay, to: evidence.appending(path: "replay-\(tag).png"))
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                let result = await first.view.copyCommandBlock(block.id, image: true, imagePasteboard: board)
                guard case .copied = result else { throw DaemonError(message: "F24 PNG failed") }
                let png = try #require(board.data(forType: .png))
                try png.write(to: evidence.appending(path: "image-\(tag).png"))
            }
            for (i, pane) in panes.enumerated() {
                let dims = pane.view.terminalDimensions
                let grid = prefs.terminalMetrics(scale: window.backingScaleFactor)
                #expect(dims.cols == Int((pane.view.bounds.width - 26) / grid.cellWidth))
                #expect(dims.rows == Int((pane.view.bounds.height - 16) / grid.cellHeight))
                let prefix = "GRID\(index)_"
                workspace.selectTerminal(pane)
                type("echo \(prefix)$$; stty size\r", into: pane)
                try await until("shell and grid \(tag) pane \(i)") {
                    let lines = pane.view.visibleText().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                    return lines.contains { $0.hasPrefix(prefix) } && lines.contains("\(dims.rows) \(dims.cols)")
                }
                let lines = pane.view.visibleText().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                let pid = try #require(lines.first { $0.hasPrefix(prefix) })
                let shell = String(pid.dropFirst(prefix.count))
                if index == 0 { pids.append(shell) }
                #expect(shell == pids[i] && pane.terminalId == ids[i])
                print("F24 \(tag) pane=\(i) PID=\(shell) stty=\(dims.rows) \(dims.cols) grid=\(grid.cellWidth)x\(grid.cellHeight) scale=\(grid.scale)")
            }
            // Repeat the same fixture output before the next appearance change.
            if index + 1 < modes.count {
                for pane in panes {
                    workspace.selectTerminal(pane)
                    type(sample + "\r", into: pane)
                    try await until("same sample") {
                        pane.commandInputReady && pane.view.visibleText().contains("└────┘")
                    }
                }
            }
        }
        #expect(pids[0] != pids[1])
    }

    private func capture(_ view: NSView, to url: URL) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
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
