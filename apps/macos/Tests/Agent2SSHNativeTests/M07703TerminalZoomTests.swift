import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07703TerminalZoomTests {
    @Test func keyboardZoomChangesOnlyTheFontSizeAndResizesWithoutSendingInput() throws {
        let fixture = try Fixture()
        let terminal = fixture.terminal
        defer { fixture.window.close() }

        fixture.preferences.setTerminalPalette(.light)
        fixture.preferences.setTerminalFontID("Menlo-Regular")
        let originalColumns = terminal.terminalDimensions.cols
        var resizedColumns: [Int] = []
        terminal.resizePTY = { columns, _ in resizedColumns.append(columns) }
        terminal.feed(Data("zoom fixture".utf8))

        #expect(try terminal.performKeyEquivalent(with: fixture.key("=", code: 24)))
        #expect(fixture.preferences.terminalFontSize == AppearanceLimits.defaultFontSize + 1)
        #expect(try terminal.performKeyEquivalent(with: fixture.key("+", code: 24, flags: [.command, .shift])))
        #expect(fixture.preferences.terminalFontSize == AppearanceLimits.defaultFontSize + 2)
        #expect(terminal.terminalDimensions.cols < originalColumns)
        #expect(resizedColumns.last == terminal.terminalDimensions.cols)

        terminal.keyDown(with: try fixture.key("-", code: 27))
        #expect(fixture.preferences.terminalFontSize == AppearanceLimits.defaultFontSize + 1)
        #expect(try terminal.performKeyEquivalent(with: fixture.key("0", code: 29)))
        #expect(fixture.preferences.terminalFontSize == AppearanceLimits.defaultFontSize)
        #expect(terminal.terminalDimensions.cols == originalColumns)
        #expect(terminal.visibleText().contains("zoom fixture"))

        let reloaded = AppearancePreferences(storage: fixture.storage)
        #expect(reloaded.terminalFontSize == AppearanceLimits.defaultFontSize)
        #expect(reloaded.terminalPalette == .light)
        #expect(reloaded.terminalFontID == "Menlo-Regular")
        #expect(fixture.window.firstResponder === terminal)
        #expect(fixture.input.isEmpty)
        #expect(fixture.replies.isEmpty)
    }

    @Test func pinchAccumulatesAndReversesWithoutCarryingOvershootOrCancelledMovement() throws {
        let fixture = try Fixture()
        let terminal = fixture.terminal
        defer { fixture.window.close() }
        #expect(terminal.gestureRecognizers.contains { $0 is NSMagnificationGestureRecognizer })
        let start = AppearanceLimits.defaultFontSize

        terminal.applyTerminalMagnification(0.04, state: .began)
        #expect(fixture.preferences.terminalFontSize == start)
        terminal.applyTerminalMagnification(0.11, state: .changed)
        #expect(fixture.preferences.terminalFontSize == start + 1)
        terminal.applyTerminalMagnification(-0.02, state: .changed)
        #expect(fixture.preferences.terminalFontSize == start)
        terminal.applyTerminalMagnification(0.07, state: .changed)
        terminal.applyTerminalMagnification(0.5, state: .cancelled)
        terminal.applyTerminalMagnification(0.5, state: .changed)
        terminal.applyTerminalMagnification(0.03, state: .began)
        terminal.applyTerminalMagnification(0.03, state: .ended)
        #expect(fixture.preferences.terminalFontSize == start)

        let limit = AppearanceLimits.fontSizes.upperBound
        fixture.preferences.setTerminalFontSize(limit - 1)
        terminal.applyTerminalMagnification(0.4, state: .began)
        #expect(fixture.preferences.terminalFontSize == limit)
        terminal.applyTerminalMagnification(0.8, state: .changed)
        #expect(fixture.preferences.terminalFontSize == limit)
        terminal.applyTerminalMagnification(0.7, state: .ended)
        #expect(fixture.preferences.terminalFontSize == limit - 1)

        let lowerLimit = AppearanceLimits.fontSizes.lowerBound
        fixture.preferences.setTerminalFontSize(lowerLimit)
        let writes = fixture.storage.writes
        #expect(try terminal.performKeyEquivalent(with: fixture.key("−", code: 27)))
        #expect(fixture.preferences.terminalFontSize == lowerLimit)
        #expect(fixture.storage.writes == writes)
        #expect(fixture.input.isEmpty)
        #expect(fixture.replies.isEmpty)
    }

    @Test func zoomRequiresTheVisibleTerminalResponderAndLeavesCompositionAndOrdinaryKeysAlone() throws {
        let fixture = try Fixture()
        let terminal = fixture.terminal
        defer { fixture.window.close() }
        let plus = try fixture.key("=", code: 24)
        let start = AppearanceLimits.defaultFontSize
        let field = NSTextView(frame: NSRect(x: 10, y: 10, width: 100, height: 30))
        terminal.addSubview(field)
        try #require(fixture.window.makeFirstResponder(field))
        #expect(!terminal.performKeyEquivalent(with: plus))
        terminal.applyTerminalMagnification(0.5, state: .began)
        #expect(fixture.window.firstResponder === field)
        #expect(fixture.preferences.terminalFontSize == start)

        try #require(fixture.window.makeFirstResponder(terminal))
        terminal.applyTerminalMagnification(0.7, state: .changed)
        fixture.window.simulatesKeyWindow = false
        #expect(!terminal.performKeyEquivalent(with: plus))
        fixture.window.simulatesKeyWindow = true
        terminal.isHidden = true
        #expect(!terminal.performKeyEquivalent(with: plus))
        terminal.isHidden = false
        try #require(fixture.window.makeFirstResponder(terminal))

        let noReplacement = NSRange(location: NSNotFound, length: 0)
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: noReplacement)
        #expect(!terminal.performKeyEquivalent(with: plus))
        terminal.applyTerminalMagnification(0.5, state: .began)
        #expect(terminal.hasMarkedText())
        #expect(fixture.input.isEmpty)
        terminal.insertText("你", replacementRange: noReplacement)
        #expect(try !terminal.performKeyEquivalent(with: fixture.key("=", code: 24, flags: [])))
        terminal.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(fixture.input == [Data("你".utf8), Data([0x0D])])
        #expect(fixture.preferences.terminalFontSize == start)
        #expect(fixture.window.firstResponder === terminal)
    }

    @Test func wheelScrollsTheTerminalWithoutZooming() throws {
        let fixture = try Fixture()
        let terminal = fixture.terminal
        defer { fixture.window.close() }
        let lines = (1...100).map { "line-\($0)" }.joined(separator: "\r\n")
        terminal.feed(Data(lines.utf8))
        let before = terminal.visibleText()
        #expect(before.contains("line-100"))

        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                        wheel1: 6, wheel2: 0, wheel3: 0))
        terminal.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
        #expect(terminal.visibleText() != before)
        #expect(fixture.preferences.terminalFontSize == AppearanceLimits.defaultFontSize)
        #expect(fixture.input.isEmpty)
    }

    @MainActor
    private final class Fixture {
        let window: TestWindow
        let storage: Storage
        let preferences: AppearancePreferences
        let terminal: TerminalInputView
        var input: [Data] = []
        var replies: [Data] = []

        init() throws {
            _ = NSApplication.shared
            let frame = NSRect(x: 0, y: 0, width: 640, height: 360)
            window = TestWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            storage = Storage()
            preferences = AppearancePreferences(storage: storage)
            terminal = TerminalInputView(frame: frame, appearancePreferences: preferences)
            window.contentView = terminal
            try #require(window.makeFirstResponder(terminal))
            terminal.layoutSubtreeIfNeeded()
            terminal.sendUserInput = { [weak self] in self?.input.append($0) }
            terminal.sendUserControl = { [weak self] in self?.input.append($0) }
            terminal.sendTerminalReply = { [weak self] in self?.replies.append($0) }
        }

        func key(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        characters: text, charactersIgnoringModifiers: text,
                                        isARepeat: false, keyCode: code))
        }
    }

    private final class TestWindow: NSWindow {
        var simulatesKeyWindow = true
        override var isKeyWindow: Bool { simulatesKeyWindow }
    }

    private final class Storage: AppearanceStorage {
        private var data: Data?
        private(set) var writes = 0
        func read() -> Data? { data }
        func write(_ data: Data) {
            self.data = data
            writes += 1
        }
    }
}
