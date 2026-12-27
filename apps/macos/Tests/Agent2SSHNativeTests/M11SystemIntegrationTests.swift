import AppKit
import Testing
import UserNotifications
@testable import Agent2SSHNative

@Suite @MainActor
struct M11SystemIntegrationTests {
    private let noReplacement = NSRange(location: NSNotFound, length: 0)

    @Test func terminalEditingShortcutsLeaveCompositionToAppKit() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 400, height: 240)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let terminal = TerminalInputView(frame: frame)
        window.contentView = terminal
        defer { window.close() }
        try #require(window.makeFirstResponder(terminal))
        terminal.feed(Data("fixture".utf8))

        let select = try #require(commandKey("a", code: 0, window: window))
        let copy = try #require(commandKey("c", code: 8, window: window))
        var copyReports = 0
        terminal.copyReport = { _, _ in copyReports += 1 }
        var writes = [Data]()
        terminal.sendUserInput = { writes.append($0) }

        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: noReplacement)
        #expect(terminal.performKeyEquivalent(with: select))
        #expect(terminal.terminal.copySelection() == nil)

        terminal.selectAll(nil)
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: noReplacement)
        #expect(terminal.performKeyEquivalent(with: copy))
        #expect(copyReports == 0)
        #expect(writes.isEmpty)

        terminal.unmarkText()
        #expect(terminal.performKeyEquivalent(with: select))
        #expect(terminal.terminal.copySelection()?.contains("fixture") == true)
        #expect(terminal.performKeyEquivalent(with: copy))
        #expect(copyReports == 1)
    }

    @Test func candidateAnchorTracksTerminalCursorAndReturnWaitsForTheCommit() {
        _ = NSApplication.shared
        let frame = NSRect(x: 90, y: 180, width: 400, height: 240)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let terminal = TerminalInputView(frame: frame)
        window.contentView = terminal
        defer { window.close() }
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: noReplacement)
        var actualRange = noReplacement
        let start = terminal.firstRect(forCharacterRange: terminal.markedRange(), actualRange: &actualRange)
        #expect(actualRange == NSRange(location: 0, length: 2))
        #expect(start.height > 0)
        terminal.feed(Data("abc\r\n".utf8))
        let nextLine = terminal.firstRect(forCharacterRange: terminal.markedRange(), actualRange: nil)
        #expect(nextLine.minY < start.minY)

        var writes = [Data]()
        terminal.sendUserInput = { writes.append($0) }
        terminal.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(writes.isEmpty)
        terminal.insertText("你", replacementRange: noReplacement)
        terminal.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(writes == [Data("你".utf8), Data([0x0D])])
    }

    @Test func notificationDeliveryPreservesTheDesktopFieldEditorAndOnlyAnAuthenticatedActionCanRequestReview() async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 300, height: 180)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField(string: "")
        window.contentView?.addSubview(field)
        field.selectText(nil)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: noReplacement)

        let notifier = SystemNotifier()
        var posted: UNNotificationRequest?
        notifier.attachForTest { posted = $0 }
        notifier.applyAuthorizationForTest(granted: true)
        let event = try Daemon.decode(DaemonEvent.self, from: Data("""
            {"id":"frame","event_type":"approval_requested","data":{"id":"m11-fixture","host":"synthetic"}}
            """.utf8))
        let revision = UUID()
        await notifier.notifyActivity(event, revision: revision)
        let notification = try #require(posted)
        #expect(window.firstResponder === editor)
        #expect(NativeKeyboardInput.hasMarkedText(editor))
        #expect(notifier.takeRoute() == nil)
        let actions = SystemNotifier.approvalNotificationCategory().actions
        #expect(actions.count == 2)
        #expect(actions.allSatisfy { $0.options.contains([.foreground, .authenticationRequired]) })

        notifier.route(tapped: notification.identifier, action: UNNotificationDismissActionIdentifier,
                       deliveryRevision: revision, category: notification.content.categoryIdentifier)
        #expect(notifier.takeRoute() == nil)
        notifier.route(tapped: notification.identifier, action: SystemNotifier.rejectAction,
                       deliveryRevision: revision, category: "")
        #expect(notifier.takeRoute() == nil)
        notifier.route(tapped: notification.identifier, action: SystemNotifier.rejectAction,
                       category: notification.content.categoryIdentifier)
        #expect(notifier.takeRoute() == nil)

        notifier.route(tapped: notification.identifier, deliveryRevision: revision,
                       category: notification.content.categoryIdentifier)
        let navigation = try #require(notifier.takeRoute())
        #expect(navigation.id == "m11-fixture")
        #expect(navigation.decision == nil)
        notifier.route(tapped: notification.identifier, action: SystemNotifier.rejectAction,
                       deliveryRevision: revision, category: notification.content.categoryIdentifier)
        #expect(notifier.takeRoute()?.decision == .reject)
    }

    private func commandKey(_ letter: String, code: UInt16, window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                         timestamp: 0, windowNumber: window.windowNumber, context: nil,
                         characters: letter, charactersIgnoringModifiers: letter,
                         isARepeat: false, keyCode: code)
    }
}
