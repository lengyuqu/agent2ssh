import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07506EditorNavigationTests {
    @Test func multibyteCaretAndLineJumpsUseTheirOwnCoordinates() {
        let text = "甲👩‍💻e\u{301}\r\n乙\n" as NSString
        var index = RemoteEditorLineIndex(text)
        let afterEmoji = ("甲👩‍💻" as NSString).length
        let afterAccent = ("甲👩‍💻e\u{301}" as NSString).length
        #expect(index.position(in: text, at: afterEmoji) == .init(line: 1, column: 3))
        #expect(index.position(in: text, at: afterAccent) == .init(line: 1, column: 4))
        #expect(index.position(in: text, at: afterAccent + 1) == .init(line: 1, column: 4))
        #expect(index.location(ofLine: 2) == afterAccent + 2)
        #expect(index.position(in: text, at: text.length) == .init(line: 3, column: 1))
        #expect(index.location(ofLine: 0) == nil)
        #expect(index.location(ofLine: 4) == nil)
    }

    @Test func incrementalLineIndexRepairsCRLFAtAnEditEdge() {
        for original in ["", "甲\r\n乙", "\r\r\n\n甲", "甲\u{2028}乙\u{2029}"] {
            let old = original as NSString
            for first in 0...old.length {
                for end in first...old.length {
                    for insertion in ["", "字", "\r", "\n", "x\r\n"] {
                        let edited = NSMutableString(string: original)
                        var incremental = RemoteEditorLineIndex(old)
                        let insertedLength = (insertion as NSString).length
                        edited.replaceCharacters(in: NSRange(location: first, length: end - first), with: insertion)
                        incremental.applyEdit(in: edited, range: NSRange(location: first, length: insertedLength),
                                              changeInLength: insertedLength - (end - first))
                        let rebuilt = RemoteEditorLineIndex(edited)
                        #expect(incremental.lineCount == rebuilt.lineCount)
                        for line in 1...rebuilt.lineCount {
                            #expect(incremental.location(ofLine: line) == rebuilt.location(ofLine: line))
                        }
                    }
                }
            }
        }
    }

    @Test func largeDocumentRetainsTailOffsetsAfterSmallEdits() {
        let size = RemoteEditorLimits.maxBytes
        let initial = String(repeating: "a", count: size - 4) + "\r\nz\n"
        let text = NSMutableString(string: initial)
        var index = RemoteEditorLineIndex(text)
        #expect(index.location(ofLine: 2) == size - 2)
        #expect(index.position(in: text, at: size - 8) == .init(line: 1, column: size - 7))
        text.insert("甲", at: size - 8)
        index.applyEdit(in: text, range: NSRange(location: size - 8, length: 1), changeInLength: 1)
        #expect(index.position(in: text, at: size - 7) == .init(line: 1, column: size - 6))
        #expect(index.location(ofLine: 2) == size - 1)
        #expect(index.location(ofLine: 3) == size + 1)
    }

    @Test func findKeysWrapAndEscClosesOnlyTheFocusedFindBar() async throws {
        let original = "甲👩‍💻a\r\n甲A\r\n"
        let (window, document) = fixture(original)
        defer { document.dismantle(); window.close() }
        let unrelatedField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        unrelatedField.isEditable = true
        window.contentView?.addSubview(unrelatedField)
        var closeCount = 0
        document.textView.onEscape = { closeCount += 1 }
        let find = try event("f", code: 3, modifiers: .command, window: window)
        let next = try event("g", code: 5, modifiers: .command, window: window)
        let previous = try event("G", code: 5, modifiers: [.command, .shift], window: window)
        let escape = try event("\u{1B}", code: 53, window: window)
        let repeatEscape = try event("\u{1B}", code: 53, window: window, repeating: true)

        try #require(window.makeFirstResponder(unrelatedField))
        #expect(!document.handleKey(find))
        #expect(!document.findIsOpen)
        try #require(window.makeFirstResponder(document.textView))
        let originalCaret = NSRange(location: 1, length: 0)
        document.textView.setSelectedRange(originalCaret)
        #expect(document.handleKey(find))
        #expect(document.findIsOpen)
        #expect(window.firstResponder === document.searchField.currentEditor())
        setQuery("a", in: document)
        await document.waitForSearchForTest()
        #expect(document.matches.selected == NSRange(location: 6, length: 1))
        #expect(document.handleKey(next))
        #expect(document.matches.current == 1)
        #expect(document.handleKey(next))
        #expect(document.matches.current == 0)
        #expect(document.handleKey(previous))
        #expect(document.matches.current == 1)
        #expect(document.textView.string.utf8.elementsEqual(original.utf8))
        #expect(document.textView.selectedRange() == originalCaret)

        setQuery("missing", in: document)
        await document.waitForSearchForTest()
        #expect(document.matches.ranges.isEmpty)
        #expect(document.matches.current == nil)
        #expect(document.handleKey(escape))
        #expect(closeCount == 0)
        #expect(!document.findIsOpen)
        #expect(window.firstResponder === document.textView)
        #expect(document.handleKey(repeatEscape))
        #expect(closeCount == 0)
        #expect(document.handleKey(escape))
        #expect(closeCount == 1)
    }

    @Test func reloadAndDraftSwitchKeepFindWithinTheCurrentText() async throws {
        let (window, document) = fixture("旧页\r\n这里有甲\r\n")
        defer { document.dismantle(); window.close() }
        document.openFind()
        setQuery("甲", in: document)
        await document.waitForSearchForTest()
        #expect(document.matches.ranges.count == 1)

        let storage = try #require(document.textView.textStorage)
        let replacement = "新页\r\n👩‍💻乙"
        let oldLength = storage.length
        storage.replaceCharacters(in: NSRange(location: 0, length: oldLength), with: replacement)
        document.charactersDidChange(in: storage, range: NSRange(location: 0, length: storage.length),
                                     changeInLength: storage.length - oldLength)
        #expect(document.matches.ranges.isEmpty)
        await document.waitForSearchForTest()
        #expect(document.matches.ranges.isEmpty)
        document.lineField.stringValue = "2"
        document.goToLine()
        #expect(document.textView.selectedRange() == NSRange(location: 4, length: 0))
        #expect(document.cursorPosition() == .init(line: 2, column: 1))
        document.lineField.stringValue = "3"
        document.goToLine()
        #expect(document.cursorPosition() == .init(line: 2, column: 1))

        setQuery("乙", in: document)
        document.dismantle()
        document.removeFromSuperview()
        let second = makeDocument("另一份只读草稿，乙", editable: false)
        defer { second.dismantle() }
        window.contentView?.addSubview(second)
        try #require(window.makeFirstResponder(second.textView))
        let find = try event("f", code: 3, modifiers: .command, window: window)
        #expect(!document.handleKey(find))
        #expect(second.handleKey(find))
        #expect(second.searchField.stringValue.isEmpty)
        setQuery("乙", in: second)
        await second.waitForSearchForTest()
        #expect(second.matches.ranges.count == 1)
        #expect(document.matches.ranges.isEmpty)
        #expect(second.textView.string == "另一份只读草稿，乙")
    }

    @Test func searchingLeavesLocalDraftBytesUndoAndCloseProtectionIntact() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("a2s-editor-find-\(UUID()).txt")
        let original = Data("原文\r\n".utf8)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let target = LocalEditorTarget(paneID: UUID(), originTitle: "Test pane", url: url)
        let model = RemoteDraftModel(localTarget: target, originAlive: { true }, onClose: { _ in }, onLocalSave: { _ in })
        model.startLoad()
        await model.waitForLoadForTest()
        try #require(model.isTextEditable)

        let (window, document) = fixture(model.text)
        let coordinator = RemoteEditorTextPane.Coordinator(model: model)
        coordinator.attach(document: document)
        defer { coordinator.dismantle(); window.close() }
        document.textView.allowsUndo = true
        try #require(window.makeFirstResponder(document.textView))
        let undo = try #require(document.textView.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        document.textView.insertText("草稿\r\n", replacementRange: document.textView.selectedRange())
        undo.endUndoGrouping()
        try #require(model.isDirty)
        #expect(document.cursorPosition() == .init(line: 2, column: 1))

        document.openFind()
        setQuery("草稿", in: document)
        await document.waitForSearchForTest()
        #expect(document.matches.ranges == [NSRange(location: 0, length: 2)])
        #expect(undo.canUndo)
        let escape = try event("\u{1B}", code: 53, window: window)
        #expect(document.handleKey(escape))
        #expect(!model.closeConfirmationPending)
        #expect(document.handleKey(escape))
        #expect(model.closeConfirmationPending)
        model.cancelClose()
        model.undo()
        #expect(!model.isDirty)
        #expect(document.textView.string == "原文\r\n")
        model.redo()
        #expect(model.text == "草稿\r\n原文\r\n")
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func escapeDuringCompositionDoesNotDismissFindOrTheDraft() throws {
        let (window, document) = fixture("留存草稿")
        defer { document.dismantle(); window.close() }
        var closeCount = 0
        document.textView.onEscape = { closeCount += 1 }
        document.openFind()
        let fieldEditor = try #require(document.searchField.currentEditor() as? NSTextView)
        fieldEditor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                                  replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(fieldEditor.hasMarkedText())
        let escape = try event("\u{1B}", code: 53, window: window)
        #expect(document.handleKey(escape))
        #expect(document.findIsOpen)
        #expect(closeCount == 0)
        #expect(document.textView.string == "留存草稿")
    }

    private func fixture(_ text: String) -> (NSWindow, RemoteEditorDocumentView) {
        let frame = NSRect(x: 0, y: 0, width: 660, height: 400)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let document = makeDocument(text)
        window.contentView?.addSubview(document)
        return (window, document)
    }

    private func makeDocument(_ text: String, editable: Bool = true) -> RemoteEditorDocumentView {
        let frame = NSRect(x: 0, y: 0, width: 660, height: 400)
        let textView = RemoteEditorTextView(frame: frame)
        textView.isEditable = editable
        textView.isRichText = false
        textView.string = text
        let scroll = NSScrollView(frame: frame)
        scroll.documentView = textView
        let document = RemoteEditorDocumentView(scroll: scroll, textView: textView)
        document.frame = frame
        document.layoutSubtreeIfNeeded()
        return document
    }

    private func setQuery(_ query: String, in document: RemoteEditorDocumentView) {
        document.searchField.stringValue = query
        document.searchField.currentEditor()?.string = query
        document.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: document.searchField))
    }

    private func event(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
                       window: NSWindow, repeating: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                    characters: characters, charactersIgnoringModifiers: characters,
                                    isARepeat: repeating, keyCode: code))
    }
}
