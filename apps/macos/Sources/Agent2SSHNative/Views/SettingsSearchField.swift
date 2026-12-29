import AppKit
import SwiftUI

enum SettingsSearchKey: Equatable {
    case focus, move(Int), open, escape

    static func action(keyCode: UInt16, characters: String?, modifiers: NSEvent.ModifierFlags,
                       ownsFocus: Bool, otherEditor: Bool, blocker: ModuleNavigationBlocker?) -> Self? {
        guard blocker == nil else { return nil }
        let modifiers = modifiers.intersection(NativeKeyboardInput.editingModifiers)
        if modifiers == .command, characters?.lowercased() == "f" {
            return otherEditor ? nil : .focus
        }
        guard ownsFocus, modifiers.isEmpty else { return nil }
        switch keyCode {
        case 126: return .move(-1)
        case 125: return .move(1)
        case 36, 76: return .open
        case 53: return .escape
        default: return nil
        }
    }
}

@MainActor
final class SettingsSearchFocus {
    weak var field: SettingsSearchTextField?

    func leave(restore: Bool = false) {
        field?.leave(restore: restore)
    }
}

struct SettingsSearchField: NSViewRepresentable {
    let label: String
    let query: String
    let focus: SettingsSearchFocus
    let updateQuery: (String) -> Void
    let onKey: (SettingsSearchKey) -> Void

    func makeNSView(context: Context) -> SettingsSearchTextField {
        let field = SettingsSearchTextField(frame: .zero)
        field.isBordered = false
        field.drawsBackground = false
        field.isEditable = true
        field.isSelectable = true
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.setAccessibilityIdentifier("settings-search")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = field
        focus.field = field
        return field
    }

    func updateNSView(_ field: SettingsSearchTextField, context: Context) {
        field.placeholderString = label
        field.setAccessibilityLabel(label)
        field.updateQuery = updateQuery
        field.onKey = onKey
        field.setQuery(query)
    }
}

final class SettingsSearchTextField: NSTextField, NSTextFieldDelegate {
    var updateQuery: ((String) -> Void)?
    var onKey: ((SettingsSearchKey) -> Void)?
    private var keyMonitor: Any?
    private var previousFocus: CommandPaletteFocusReturn?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let editor = currentEditor(), !NativeKeyboardInput.hasMarkedText(editor) else { return }
        updateQuery?(editor.string)
    }

    func setQuery(_ query: String) {
        let editor = currentEditor()
        guard !NativeKeyboardInput.hasMarkedText(editor), (editor?.string ?? stringValue) != query else { return }
        stringValue = query
        if let editor = currentEditor(), editor.string != query { editor.string = query }
    }

    func leave(restore: Bool) {
        defer { previousFocus = nil }
        guard let window, owns(window.firstResponder) else { return }
        if restore, previousFocus?.restore() == true { return }
        window.makeFirstResponder(nil)
    }

    private func owns(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        return responder === self || responder === currentEditor()
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, window.isKeyWindow, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
        let responder = window.firstResponder
        let ownsFocus = owns(responder)
        // An editor can supply its own Find even without AppKit's find bar.
        let otherEditor = !ownsFocus && (responder is NSTextInputClient || responder is NSTextField)
        guard let action = SettingsSearchKey.action(
            keyCode: event.keyCode, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags,
            ownsFocus: ownsFocus, otherEditor: otherEditor,
            blocker: ModuleNavigationInput.blocker(destination: window)
        ) else { return false }
        if action == .focus {
            if !ownsFocus {
                let previous = CommandPaletteFocusReturn(window: window)
                guard window.makeFirstResponder(self) else { return false }
                previousFocus = previous
            }
        } else if !event.isARepeat || action != .open && action != .escape {
            onKey?(action)
        }
        return true
    }
}
