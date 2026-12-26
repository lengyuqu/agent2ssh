import AppKit
import GhosttyVt
import Testing
@testable import Agent2SSHNative

@MainActor @Suite struct F24AppearanceTests {
    @Test func installedFacesUsePostScriptIDsAndMeasuredPixelGrids() throws {
        let fonts = TerminalFont.installed()
        let menlo = try #require(fonts.first { $0.id == "Menlo-Regular" })
        #expect(menlo.matches("menlo") && menlo.matches("Regular"))
        #expect(!menlo.matches("Helvetica"))
        #expect(Set(fonts.map(\.id)).count == fonts.count)
        for font in fonts {
            let face = try #require(TerminalFont.resolve(font.id, size: 13))
            #expect(face.isFixedPitch)
            #expect(!font.name.isEmpty)
        }
        #expect(TerminalFont.resolve("Helvetica", size: 13) == nil)
        for scale: CGFloat in [1, 2] {
            for size in AppearanceLimits.fontSizes {
                let grid = TerminalMetrics(size: size, fontID: menlo.id, scale: scale)
                let advance = ("M" as NSString).size(withAttributes: [.font: grid.regular]).width
                #expect(grid.cellWidth == (advance * scale).rounded() / scale)
                #expect(grid.cellHeight * scale == CGFloat(grid.pixelHeight))
                #expect(grid.baseline * scale == (grid.baseline * scale).rounded())
                #expect(grid.baseline >= grid.regular.ascender)
                #expect(grid.cellHeight - grid.baseline >= -grid.regular.descender)
                #expect(grid.bold.fontName == "Menlo-Bold")
                #expect(grid.italic.fontName == "Menlo-Italic")
                #expect(grid.boldItalic.fontName == "Menlo-BoldItalic")
            }
        }
        let custom = TerminalMetrics(size: 16, fontID: menlo.id, scale: 2)
        let system = TerminalMetrics(size: 16, scale: 2)
        #expect(custom.cellWidth != system.cellWidth || custom.cellHeight != system.cellHeight)
    }

    @Test func oldBadAndUnavailableFontsKeepOtherPreferences() throws {
        let suite = "f24-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for suffix in ["", #","terminalFontID":42"#, #","terminalFontID":"Helvetica""#,
                       #","terminalFontID":"Missing-Regular""#, #","terminalFontID":"""#] {
            let old = #"{"version":1,"language":"en","theme":"light","terminalPalette":"dark","terminalFontSize":15"#
            store.set(Data((old + suffix + "}").utf8), forKey: "appearance")
            let prefs = AppearancePreferences(defaults: store)
            #expect(prefs.language == .en && prefs.theme == .light && prefs.terminalPalette == .dark)
            #expect(prefs.terminalFontSize == 15)
            #expect(prefs.terminalMetrics().regular == TerminalMetrics(size: 15).regular)
            #expect(prefs.state == .saved)
        }
        let prefs = AppearancePreferences(defaults: store)
        prefs.setTerminalFontID("Menlo-Regular")
        prefs.setTerminalPalette(.amber)
        let next = AppearancePreferences(defaults: store)
        #expect(next.terminalFontID == "Menlo-Regular")
        #expect(next.terminalPalette == .amber)
        #expect(next.terminalMetrics().regular.fontName == "Menlo-Regular")
        next.restoreDefaults()
        #expect(next.terminalFontID == nil)
        #expect(next.terminalFontSize == 13 && next.terminalPalette == .system)
    }

    @Test func namedPalettesRecolorExistingANSIWithoutChangingExtendedColorsOrCopy() throws {
        let vt = GhosttyTerminalModel(cols: 32, rows: 4)
        let ansi = (0..<16).map { "\u{1b}[38;5;\($0)mX" }.joined()
        vt.feed(ansi + "\u{1b}[38;5;208mY\u{1b}[38;2;1;2;3mZ\u{1b}[0m")
        vt.selectAll()
        let original = vt.frame().grid[0]
        let copied = vt.copySelection()
        func hex(_ color: GhosttyColorRgb?) -> UInt32? {
            color.map { UInt32($0.r) << 16 | UInt32($0.g) << 8 | UInt32($0.b) }
        }
        let choices: [TerminalPaletteChoice] = [.githubDark, .tokyoNight, .dracula, .nord, .solarizedLight, .amber]
        for choice in choices {
            let palette = TerminalPalette.resolve(choice, systemIsDark: false)
            #expect(palette == TerminalPalette.resolve(choice, systemIsDark: true))
            #expect(palette.ansi.count == 16)
            vt.setPalette(palette)
            let frame = vt.frame()
            #expect(frame.grid[0].prefix(16).map { hex($0.foreground) } == palette.ansi.map(Optional.some))
            #expect(hex(frame.grid[0][16].foreground) == hex(original[16].foreground))
            #expect(hex(frame.grid[0][17].foreground) == 0x010203)
            #expect(frame.cursorColor?.r == palette.cursor.r)
            #expect(vt.copySelection() == copied)
        }
        vt.setPalette(.dark)
        #expect(vt.frame().grid[0].map { hex($0.foreground) } == original.map { hex($0.foreground) })
    }

    @Test func paletteDoesNotResizeAndGridChangePreservesFoldAndScrolledSelection() throws {
        let prefs = AppearancePreferences.shared
        let saved = (prefs.terminalFontID, prefs.terminalFontSize, prefs.terminalPalette)
        defer {
            prefs.setTerminalFontID(saved.0)
            prefs.setTerminalFontSize(saved.1)
            prefs.setTerminalPalette(saved.2)
        }
        prefs.setTerminalFontID(nil)
        prefs.setTerminalFontSize(13)
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 480, height: 210))
        view.layout()
        var changes: [(Int, Int)] = []
        view.resizePTY = { changes.append(($0, $1)) }
        view.feed(Data("poc> ".utf8))
        view.terminal.acceptedCommandInput(Data("alpha\r".utf8))
        view.feed(Data("alpha\r\nbody1\r\nbody2\r\npoc> ".utf8))
        let id = try #require(view.terminal.commands.summaries.first?.id)
        let original = try #require(view.terminal.commandBlockText(id))
        #expect(view.toggleCommandFold(id))
        view.feed(Data((1...40).map { "line \($0)\r\n" }.joined().utf8))
        view.terminal.scroll(GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP)
        view.selectAll(nil)
        let selected = try #require(view.terminal.copySelection())
        for choice in TerminalPaletteChoice.allCases { prefs.setTerminalPalette(choice) }
        #expect(changes.isEmpty)
        #expect(view.terminal.copySelection() == selected)
        prefs.setTerminalFontID("Menlo-Regular")
        prefs.setTerminalFontSize(16)
        #expect(changes.count == 1)
        #expect(view.terminal.commandBlockText(id) == original)
        #expect(view.terminal.commandFoldStates[id] == .folded(hiddenRows: 2))
        #expect(view.terminal.copySelection() == selected)
        #expect(view.visibleText().hasPrefix("poc> alpha"))
    }

    @Test func pixelHitTestingAndPreeditTrackTheSameGrid() throws {
        _ = NSApplication.shared
        let prefs = AppearancePreferences.shared
        let saved = prefs.terminalFontID
        let size = prefs.terminalFontSize
        defer { prefs.setTerminalFontID(saved); prefs.setTerminalFontSize(size) }
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        view.layoutSubtreeIfNeeded()
        view.feed(Data("中e\u{301}🙂\t\u{1b}]8;;https://example.invalid\u{7}link\u{1b}]8;;\u{7}".utf8))
        view.setMarkedText("中文", selectedRange: NSRange(location: 0, length: 2),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        for id in [nil, "Menlo-Regular"] {
            prefs.setTerminalFontID(id)
            prefs.setTerminalFontSize(id == nil ? 13 : 16)
            let grid = prefs.terminalMetrics(scale: window.backingScaleFactor)
            let row = view.terminal.frame().grid[0]
            #expect(row[0].width == GHOSTTY_CELL_WIDE_WIDE)
            #expect(row[2].text == "é")
            #expect(row[3].width == GHOSTTY_CELL_WIDE_WIDE)
            #expect(row[8].text == "l")
            let hit = try #require(view.screenPoint(at: NSPoint(x: 18 + 8.5 * grid.cellWidth, y: 9)))
            #expect(view.terminal.hyperlink(at: hit) == "https://example.invalid")
            #expect(view.screenPoint(at: NSPoint(x: 17, y: 9)) == nil)
            #expect(view.hasMarkedText())
            let rect = view.firstRect(forCharacterRange: view.markedRange(), actualRange: nil)
            let local = view.convert(window.convertFromScreen(rect), from: nil)
            #expect(local.minX == 18 + 12 * grid.cellWidth)
            #expect(local.height == grid.cellHeight)
        }
    }
}
