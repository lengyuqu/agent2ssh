import AppKit
import GhosttyVt
import Testing
@testable import Agent2SSHNative

@MainActor @Test func ghosttyKeepsSplitUTF8GridAndScreenState() {
    let vt = GhosttyTerminalModel(cols: 24, rows: 4)
    let primary = "\u{1b}[38;2;191;80;65m\u{1b}[1m中文e\u{301}\u{1b}[0m"
    for byte in primary.utf8 {
        vt.feed(Data([byte]))
    }
    let initial = vt.frame()
    #expect(initial.grid[0][0].text == "中")
    #expect(initial.grid[0][1].width == GHOSTTY_CELL_WIDE_SPACER_TAIL)
    #expect(initial.grid[0][2].text == "文")
    #expect(initial.grid[0][4].text == "é")
    #expect(initial.grid[0][0].foreground?.r == 191)
    #expect(initial.grid[0][0].style & 1 != 0)
    vt.feed("\u{1b}[?1049h\u{1b}[HALT")
    #expect(vt.frame().grid[0][0].text == "A")
    vt.feed("\u{1b}[?1049l")
    #expect(vt.frame().grid[0][0].text == "中")
    vt.selectAll()
    #expect(vt.copySelection()?.trimmingCharacters(in: .whitespacesAndNewlines) == "中文é")
    for number in 1...10 {
        vt.feed("\r\nline \(number)")
    }
    vt.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP)
    #expect(vt.frame().grid[0][0].text == "中")
    vt.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM)
    #expect(vt.frame().grid.last?.map(\.text).joined() == "line 10")
}

@MainActor @Test func ghosttyReturnsQueriesAndEncodesApplicationModes() {
    let vt = GhosttyTerminalModel(cols: 24, rows: 4)
    #expect(vt.key(GHOSTTY_KEY_ARROW_LEFT) == Data("\u{1b}[D".utf8))
    #expect(vt.key(GHOSTTY_KEY_C, unshifted: "c", mods: 2) == Data([3]))
    vt.feed("\u{1b}[?1;1004;2004h\u{1b}[3;5H\u{1b}[6n\u{1b}[18t")
    #expect(vt.takeWrites() == ["\u{1b}[3;5R", "\u{1b}[8;4;24t"].map { Data($0.utf8) })
    #expect(vt.key(GHOSTTY_KEY_ARROW_LEFT) == Data("\u{1b}OD".utf8))
    #expect(vt.focusReport(focused: true) == Data("\u{1b}[I".utf8))
    #expect(vt.paste(Data("中文".utf8)).1)
    #expect(vt.takeWrites() == [Data("\u{1b}[200~中文\u{1b}[201~".utf8)])
    vt.feed("\u{1b}[?2004l")
    #expect(!vt.paste(Data("a\nb".utf8)).1)
    #expect(vt.takeWrites().isEmpty)
}
