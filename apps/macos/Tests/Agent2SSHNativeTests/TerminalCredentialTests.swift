import AppKit
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite(.serialized)
struct TerminalCredentialTests {
    private final class FixtureWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    private func binding(window: UUID = UUID(), pane: UUID = UUID(), revision: String = "rev-a") -> TerminalCredentialBinding {
        TerminalCredentialBinding(nativeSession: UUID(), daemonInstance: UUID(), window: window,
                                  pane: pane, terminal: UUID(), connectionGeneration: 37,
                                  presentationGeneration: 1, host: "fixture-lab", login: "fixture-ops",
                                  route: "fixture-route", credentialRevision: revision)
    }

    private func drain(_ isDone: () -> Bool) async {
        for _ in 0..<100 {
            if isDone() { break }
            await Task.yield()
        }
    }

    @Test
    func intentSnapshotsRejectStaleExpiredAndDuplicateActions() async throws {
        var time: UInt64 = 42_000
        let actions = TerminalCredentialActions(now: { time })
        let original = binding()
        var state = TerminalCredentialAvailability.ready(original)
        var sends = [TerminalCredentialIntent]()
        var feedback = [String]()
        actions.current = { state }
        actions.allowsGesture = { true }
        actions.send = { sends.append($0); return .unknown }
        actions.show = { feedback.append($0) }

        let stale = try #require(actions.prepare())
        state = .ready(binding(window: original.window, pane: original.pane, revision: "rev-b"))
        actions.submit(stale, kind: .loginPassword)
        #expect(feedback == [TerminalCredentialReceipt.stale.message])
        #expect(sends.isEmpty)

        let expired = try #require(actions.prepare())
        time += 20_000
        actions.submit(expired, kind: .suPassword)
        #expect(feedback.last == TerminalCredentialReceipt.expired.message)
        #expect(sends.isEmpty)

        let selected = try #require(actions.prepare())
        let selectedOpened = time
        time += 5_000
        actions.submit(selected, kind: .suPassword)
        actions.submit(selected, kind: .suPassword)
        #expect(actions.prepare() == nil)
        await drain { feedback.last == TerminalCredentialReceipt.unknown.message }
        #expect(sends.count == 1)
        #expect(sends.first?.kind == .suPassword)
        #expect(sends.first?.openedBootMillis == selectedOpened)
        #expect(sends.first?.expiresBootMillis == selectedOpened + 20_000)
        #expect(feedback.last == TerminalCredentialReceipt.unknown.message)
    }

    @Test
    func missingEnablesOnlyTheOriginalOneTimeEntryCancelOrEditor() async throws {
        let actions = TerminalCredentialActions()
        let original = binding()
        var state = TerminalCredentialAvailability.ready(original)
        var entered = 0
        var cancelled = 0
        var offers = false
        var notices = [String]()
        actions.current = { state }
        actions.allowsGesture = { true }
        actions.send = { _ in .missing }
        actions.sendManual = { request, value in
            #expect(request.binding == original)
            #expect(request.kind == .suPassword)
            #expect(value == "fixture-entry")
            entered += 1
            return .sent
        }
        actions.cancelManual = { request in
            #expect(request.binding == original)
            cancelled += 1
        }
        actions.showMissing = { offers = $0 }
        actions.show = { notices.append($0) }

        actions.submitMissing("fixture-entry")
        #expect(entered == 0)
        actions.submit(try #require(actions.prepare()), kind: .suPassword)
        await drain { offers }
        #expect(offers)
        actions.submitMissing("fixture-entry")
        actions.submitMissing("fixture-entry")
        await drain { notices.last == TerminalCredentialReceipt.sent.message }
        #expect(entered == 1)

        actions.submit(try #require(actions.prepare()), kind: .suPassword)
        await drain { offers }
        actions.cancelMissing()
        actions.submitMissing("fixture-entry")
        #expect(entered == 1)
        #expect(cancelled == 1)

        actions.submit(try #require(actions.prepare()), kind: .suPassword)
        await drain { offers }
        var edited: TerminalCredentialBinding?
        actions.editMissing { edited = $0; return true }
        #expect(edited == original)
        #expect(entered == 1)
        #expect(cancelled == 2)

        actions.submit(try #require(actions.prepare()), kind: .suPassword)
        await drain { offers }
        state = .ready(binding())
        actions.submitMissing("fixture-entry")
        #expect(notices.last == TerminalCredentialReceipt.stale.message)
        #expect(entered == 1)
        #expect(cancelled == 3)
    }

    @Test
    func offscreenAppKitContextMenuTargetsClickedPaneAndKeyTargetsFocus() async throws {
        _ = NSApplication.shared
        let window = FixtureWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 200),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let left = TerminalInputView(frame: CGRect(x: 0, y: 0, width: 260, height: 200))
        let right = TerminalInputView(frame: CGRect(x: 260, y: 0, width: 260, height: 200))
        window.contentView?.addSubview(left)
        window.contentView?.addSubview(right)
        defer { window.contentView = nil }
        #expect(window.makeFirstResponder(left))

        let windowID = UUID()
        let leftBinding = binding(window: windowID)
        let rightBinding = binding(window: windowID)
        var sends = [TerminalCredentialIntent]()
        for (view, live) in [(left, leftBinding), (right, rightBinding)] {
            view.credentialActions.current = { .ready(live) }
            view.credentialActions.allowsGesture = { true }
            view.credentialActions.send = { sends.append($0); return .sent }
        }

        let submenu = try #require(right.credentialMenu().submenu)
        #expect(submenu.items.count == 4)
        #expect(submenu.items[0].title == "fixture-lab · fixture-ops")
        let selected = submenu.items[2]
        #expect(selected.isEnabled)
        let action = try #require(selected.action)
        #expect(NSApp.sendAction(action, to: right, from: selected))
        #expect(NSApp.sendAction(action, to: right, from: selected))
        await drain { sends.count == 1 }
        #expect(sends.map(\.binding.pane) == [rightBinding.pane])
        #expect(sends.map(\.kind) == [.loginPassword])

        let shortcuts: NSEvent.ModifierFlags = [.control, .option, .command]
        let event = try #require(key(window, "u", modifiers: shortcuts))
        #expect(left.performKeyEquivalent(with: event))
        let repeatKey = try #require(key(window, "u", modifiers: shortcuts, repeatKey: true))
        #expect(left.performKeyEquivalent(with: repeatKey))
        await drain { sends.count == 2 }
        #expect(sends.map(\.binding.pane) == [rightBinding.pane, leftBinding.pane])
        #expect(sends.map(\.kind) == [.loginPassword, .suPassword])

        let stale = try #require(right.credentialMenu().submenu?.items.last)
        #expect(window.makeFirstResponder(right))
        #expect(NSApp.sendAction(try #require(stale.action), to: right, from: stale))
        #expect(sends.count == 2)

        right.credentialActions.current = { .unsupportedService }
        let disabled = try #require(right.credentialMenu().submenu)
        #expect(disabled.items.allSatisfy { !$0.isEnabled })
        #expect(!right.performKeyEquivalent(with: event))
        #expect(TerminalCredentialKind.shortcut(try #require(key(window, "p", modifiers: [.command, .shift]))) == nil)
        #expect(TerminalCredentialKind.shortcut(try #require(key(window, "p", modifiers: [.command, .option]))) == nil)

        // Text-only evidence records the native controls without activating a window.
        if let output = ProcessInfo.processInfo.environment["AGENT2SSH_AUTH12C_EVIDENCE"] {
            let evidence = "AppKit offscreen\nclicked-pane=1\nkeyboard-focused-pane=1\nrepeat-extra=0\nstale-extra=0\nlegacy-entries-enabled=0\n"
            try evidence.write(toFile: output, atomically: true, encoding: .utf8)
        }
    }

    private func key(_ window: NSWindow, _ key: String, modifiers: NSEvent.ModifierFlags, repeatKey: Bool = false) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: key,
                         charactersIgnoringModifiers: key, isARepeat: repeatKey, keyCode: 32)
    }
}
