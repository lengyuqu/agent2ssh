import Foundation
import GhosttyVt
import Testing
@testable import Agent2SSHNative

@Test func foldProjectionMapsCompressedRowsAndKeepsBottomPinned() {
    let a = UUID(), b = UUID()
    let spans = [
        TerminalCommandSpan(id: a, rows: 2...8, lastFoldableRow: 8),
        TerminalCommandSpan(id: b, rows: 10...14, lastFoldableRow: 13)
    ]
    let history = TerminalScrollbackLayout(total: 19, height: 5, rawTop: 6, spans: spans, folded: [a, b])
    #expect(history.screenRows == [2, 9, 10, 14, 15])
    #expect(history.visibleRow(for: 5) == 2)
    #expect(history.rawRow(for: 3) == 9)
    let bottom = TerminalScrollbackLayout(total: 19, height: 5, rawTop: 14, spans: spans, folded: [a, b])
    #expect(bottom.screenRows == [14, 15, 16, 17, 18])
    let short = TerminalScrollbackLayout(total: 9, height: 9, rawTop: 0, spans: Array(spans.prefix(1)), folded: [a])
    #expect(short.screenRows == [0, 1, 2])
}

@MainActor @Test func foldingMultipleGhosttyBlocksKeepsCursorAndOriginalOutput() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    let run: (String, [String]) -> Void = { command, output in
        vt.acceptedCommandInput(Data((command + "\r").utf8))
        vt.feed(command + "\r\n" + output.map { $0 + "\r\n" }.joined() + "poc> ")
    }
    run("alpha", (1...17).map { "ALPHA-\($0)" })
    run("beta", (1...20).map { "BETA-\($0)" })
    run("gamma", ["GAMMA-1", "GAMMA-2"])
    let blocks = vt.commands.summaries
    try #require(blocks.count == 3)
    let original = try #require(vt.commandBlockText(blocks[0].id))
    #expect(vt.toggleCommandFold(blocks[0].id))
    #expect(vt.toggleCommandFold(blocks[1].id))
    let folded = vt.frame()
    #expect(folded.cursorInViewport)
    #expect(folded.cursorY == 5)
    #expect(zip(folded.screenRows, folded.screenRows.dropFirst()).contains { $1 > $0 + 1 })
    #expect(folded.grid.map { $0.map(\.text).joined() }.prefix(6) ==
            ["poc> alpha", "poc> beta", "poc> gamma", "GAMMA-1", "GAMMA-2", "poc> "])
    #expect(vt.commandBlockText(blocks[0].id) == original)
    vt.selectAll()
    let copied = try #require(vt.copySelection())
    #expect(copied.contains("poc> alpha\npoc> beta\npoc> gamma"))
    #expect(!copied.contains("ALPHA-1") && !copied.contains("BETA-1"))

    // Typing immediately after the fold still reaches the same logical prompt.
    run("next", ["NEXT-RESULT"])
    #expect(vt.frame().cursorInViewport)
    #expect(vt.commands.history.first?.text == "next")
    #expect(vt.locateCommandBlock(blocks[0].id))
    #expect(vt.toggleCommandFold(blocks[0].id))
    #expect(vt.frame().grid.contains { $0.map(\.text).joined() == "ALPHA-1" })
    vt.scroll(lines: 4)
    #expect(vt.frame().grid.first?.map(\.text).joined() == "ALPHA-4")
    vt.scroll(lines: -4)
    #expect(vt.frame().grid.first?.map(\.text).joined() == "poc> alpha")
}

@MainActor @Test func foldingProtectsSharedPromptAndSuspendsForRemoteMouse() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 7, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("printf output\r".utf8))
    vt.feed("printf output\r\nONLY_BODY\r\nTAILpoc> ")
    let block = try #require(vt.commands.summaries.first)
    #expect(vt.toggleCommandFold(block.id))
    #expect(vt.commandFoldStates[block.id] == .folded(hiddenRows: 1))
    var lines = vt.frame().grid.map { $0.map(\.text).joined() }
    #expect(!lines.contains("ONLY_BODY"))
    #expect(lines.contains("TAILpoc> "))

    vt.feed("\u{1b}[?1000h")
    #expect(vt.commandFoldStates.isEmpty)
    #expect(vt.frame().grid.contains { $0.map(\.text).joined() == "ONLY_BODY" })
    vt.feed("\u{1b}[?1000l\u{1b}[?1049h\u{1b}[HSCREEN")
    #expect(vt.commandFoldStates.isEmpty)
    #expect(vt.frame().grid.first?.map(\.text).joined() == "SCREEN")
    vt.feed("\u{1b}[?1049l")
    #expect(vt.commandFoldStates[block.id] == .folded(hiddenRows: 1))
    vt.resize(cols: 36, rows: 8, cellWidth: 8, cellHeight: 18)
    #expect(vt.commandFoldStates[block.id] == .folded(hiddenRows: 1))
    #expect(vt.toggleCommandFold(block.id))
    lines = vt.frame().grid.map { $0.map(\.text).joined() }
    #expect(lines.contains("ONLY_BODY"))
    #expect(lines.contains("TAILpoc> "))
    #expect(vt.frame().cursorInViewport)
}

@MainActor @Test func runningAndEvictedBlocksCannotFold() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 5, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("seq 1 40\r".utf8))
    vt.feed("seq 1 40\r\n" + (1...40).map { "ROW-\($0)\r\n" }.joined())
    let block = try #require(vt.commands.summaries.first)
    #expect(!vt.toggleCommandFold(block.id))
    vt.feed("poc> ")
    #expect(vt.toggleCommandFold(block.id))
    vt.feed("\u{1b}[3J")
    #expect(vt.commandFoldStates[block.id] == nil)
    #expect(!vt.toggleCommandFold(block.id))
    #expect(vt.frame().cursorInViewport)
}

@MainActor @Test func pointerSelectionAcrossFoldUsesVisibleScreenRows() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("first\r".utf8))
    vt.feed("first\r\n" + String(repeating: "HIDDEN-ROW\r\n", count: 20) + "poc> ")
    vt.acceptedCommandInput(Data("second\r".utf8))
    vt.feed("second\r\nVISIBLE\r\npoc> ")
    let block = try #require(vt.commands.summaries.first)
    #expect(vt.toggleCommandFold(block.id))
    let snapshot = vt.frame()
    #expect(snapshot.screenRows.prefix(3) == [0, 21, 22])
    // The visible first and third rows are outside one raw viewport window.
    let geometry = GhosttySelectionGestureGeometry(columns: 40, cell_width: 8, padding_left: 18, screen_height: 108)
    vt.selectionEvent(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_PRESS,
        at: .init(x: 0, y: UInt32(snapshot.screenRows[0])), space: GHOSTTY_POINT_TAG_SCREEN,
        x: 19, y: 9, geometry: geometry, timestamp: 1, repeatInterval: 500_000_000)
    vt.selectionEvent(GHOSTTY_SELECTION_GESTURE_EVENT_TYPE_DRAG,
        at: .init(x: 6, y: UInt32(snapshot.screenRows[2])), space: GHOSTTY_POINT_TAG_SCREEN,
        x: 73, y: 45, geometry: geometry, timestamp: 2, repeatInterval: 500_000_000)
    let text = try #require(vt.copySelection())
    #expect(text.contains("poc> first\npoc> second\nVISIBLE"))
    #expect(!text.contains("HIDDEN-ROW"))
    #expect(vt.frame().grid[2].contains { $0.selected })
}

@MainActor @Test func rewritingFoldedLiveRowsRevealsTheNewScreenContent() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("first\r".utf8))
    vt.feed("first\r\nOLD-BODY\r\nOLD-TAIL\r\npoc> ")
    let block = try #require(vt.commands.summaries.first)
    try #require(vt.toggleCommandFold(block.id))

    // A primary-screen application can write into the previous block and
    // return the cursor to its original position in the same feed.
    vt.feed("\u{1b}[2;1H\u{1b}[2KREPLACEMENT\u{1b}[5;1H")
    #expect(vt.commandFoldStates[block.id] == nil)
    #expect(vt.frame().grid.contains { $0.map(\.text).joined() == "REPLACEMENT" })
    #expect(!vt.toggleCommandFold(block.id))
}

@MainActor @Test func rewrittenCursorDoesNotBreakLocatingTheCommandHeader() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("older output\r\npoc> ")
    vt.acceptedCommandInput(Data("start\r".utf8))
    vt.feed("\u{1b}[1;1H")
    let block = try #require(vt.commands.summaries.first)
    #expect(vt.locateCommandBlock(block.id))
}

@MainActor @Test func staleBlockCannotFoldAfterItsLiveRowsWereRewritten() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("first\r".utf8))
    vt.feed("first\r\nOLD-BODY\r\nOLD-TAIL\r\npoc> ")
    let block = try #require(vt.commands.summaries.first)
    vt.feed("\u{1b}[2;1H\u{1b}[2KREPLACEMENT\u{1b}[5;1H")
    #expect(!vt.toggleCommandFold(block.id))
    #expect(vt.commandFoldStates[block.id] == nil)
    #expect(vt.frame().grid.contains { $0.map(\.text).joined() == "REPLACEMENT" })
}

@MainActor @Test func mouseReportingDoesNotTargetTheLiveScreenFromFoldedHistory() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("one\r".utf8))
    vt.feed("one\r\nHIDDEN\r\npoc> ")
    let first = try #require(vt.commands.summaries.first)
    vt.acceptedCommandInput(Data("two\r".utf8))
    vt.feed("two\r\n" + String(repeating: "MORE\r\n", count: 15) + "poc> ")
    try #require(vt.toggleCommandFold(first.id))
    try #require(vt.locateCommandBlock(first.id))
    vt.feed("\u{1b}[?1000h")
    #expect(vt.mouseTracking)
    #expect(!vt.forwardsMouse)
    #expect(vt.frame().grid.first?.map(\.text).joined() == "poc> one")
    vt.scroll(lines: 50)
    #expect(vt.forwardsMouse)
    vt.feed("\u{1b}[?1000l")
    #expect(vt.commandFoldStates[first.id] == .folded(hiddenRows: 1))
}

@MainActor @Test func alternateScreenResizePreservesFoldOfUnchangedPrimaryOutput() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("first\r".utf8))
    vt.feed("first\r\nBODY-A\r\nBODY-B\r\npoc> ")
    let block = try #require(vt.commands.summaries.first)
    try #require(vt.toggleCommandFold(block.id))
    vt.feed("\u{1b}[?1049h\u{1b}[HAPPLICATION")
    vt.resize(cols: 35, rows: 8, cellWidth: 8, cellHeight: 18)
    vt.feed("\u{1b}[?1049l")
    #expect(vt.commandFoldStates[block.id] == .folded(hiddenRows: 2))
    #expect(vt.toggleCommandFold(block.id))
    #expect(vt.frame().grid.contains { $0.map(\.text).joined() == "BODY-A" })
}

@MainActor @Test func resizingWrappedCommandOutputKeepsTheEndOfTheBlock() throws {
    let vt = GhosttyTerminalModel(cols: 63, rows: 27, trackCommands: true)
    let line = String(repeating: "abcdefghij", count: 8)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("show\r".utf8))
    vt.feed("show\r\n\(line)\r\npoc> ")
    let id = try #require(vt.commands.summaries.first?.id)
    let expected = "poc> show\n" + line
    #expect(vt.commandBlockText(id) == expected)
    vt.resize(cols: 53, rows: 23, cellWidth: 19, cellHeight: 42)
    vt.feed(String(repeating: "scrollback\r\n", count: 40))
    #expect(vt.commandBlockText(id) == expected)
    vt.resize(cols: 63, rows: 27, cellWidth: 16, cellHeight: 36)
    #expect(vt.commandBlockText(id) == expected)
}
