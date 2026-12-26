import AppKit
import Testing
@testable import Agent2SSHNative

@MainActor
struct M8InteractionTests {
    @Test func paletteKeepsModifiedKeysInTheTextEditor() {
        let modifiedPresses: [NSEvent.ModifierFlags] = [.shift, .option, .control, .command,
                                                        [.command, .shift]]
        for flags in modifiedPresses {
            for key: UInt16 in [126, 125, 36, 76, 53] {
                #expect(PaletteEventRouter.paletteKey(forKeyCode: key, modifiers: flags) == nil)
            }
        }
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 76, modifiers: .numericPad) == .returnKey)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 125, modifiers: .function) == .down)
    }

    @Test func markedTextHasPriorityOverPaletteKeysAndTheirRepeats() {
        let fieldEditor = NSTextView()
        let terminal = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let notFound = NSRange(location: NSNotFound, length: 0)
        let selected = NSRange(location: 2, length: 0)
        fieldEditor.setMarkedText("ni", selectedRange: selected, replacementRange: notFound)
        terminal.setMarkedText("ni", selectedRange: selected, replacementRange: notFound)
        for responder in [fieldEditor as NSResponder, terminal] {
            let composing = NativeKeyboardInput.hasMarkedText(responder)
            #expect(composing)
            for key: PaletteKey in [.returnKey, .up, .down, .escape] {
                #expect(PaletteKeyPolicy.decide(key, isComposing: composing, query: "ni",
                                                hasSelection: true, resultCount: 2) == .handledByIME)
                #expect(PaletteKeyPolicy.decide(key, isComposing: composing, query: "ni",
                                                hasSelection: true, resultCount: 2,
                                                isRepeat: true) == .handledByIME)
            }
        }

        var sent = Data()
        terminal.sendUserInput = { sent.append($0) }
        terminal.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(sent.isEmpty)
        terminal.insertText("你", replacementRange: notFound)
        #expect(sent == Data("你".utf8))
        #expect(!NativeKeyboardInput.hasMarkedText(terminal))
        #expect(PaletteKeyPolicy.decide(.returnKey, isComposing: false, query: "你",
                                        hasSelection: true, resultCount: 2,
                                        isRepeat: true) == .suppressRepeat)
        #expect(PaletteKeyPolicy.decide(.escape, isComposing: false, query: "",
                                        hasSelection: true, resultCount: 2,
                                        isRepeat: true) == .suppressRepeat)
        #expect(PaletteKeyPolicy.decide(.down, isComposing: false, query: "你",
                                        hasSelection: true, resultCount: 2,
                                        isRepeat: true) == .move(1))
    }

    @Test func paletteRestoresTheOriginalControlInsteadOfTheSharedFieldEditor() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 300, height: 180)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let original = NSTextField(string: "original")
        let palette = NSTextField(string: "palette")
        let content = NSView(frame: frame)
        [original, palette].forEach { content.addSubview($0) }
        window.contentView = content

        original.selectText(nil)
        let fieldEditor = try #require(original.currentEditor())
        #expect(window.firstResponder === fieldEditor)
        let returnFocus = CommandPaletteFocusReturn(window: window)
        palette.selectText(nil)
        #expect(palette.currentEditor() === fieldEditor)
        #expect(returnFocus.restore())
        #expect(original.currentEditor() === fieldEditor)

        original.removeFromSuperview()
        #expect(!returnFocus.restore())
    }
}
