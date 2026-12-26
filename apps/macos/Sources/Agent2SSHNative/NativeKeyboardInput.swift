import AppKit

@MainActor
enum NativeKeyboardInput {
    nonisolated static let editingModifiers: NSEvent.ModifierFlags = [.shift, .control, .option, .command]

    static func hasMarkedText(_ responder: NSResponder?) -> Bool {
        (responder as? NSTextInputClient)?.hasMarkedText() == true
    }
}

/// AppKit shares a field editor among controls in a window. The old control is
/// the focus destination, even if the editor now belongs to the palette field.
@MainActor
final class CommandPaletteFocusReturn {
    private(set) weak var window: NSWindow?
    private weak var target: NSView?

    init(window: NSWindow) {
        self.window = window
        let responder = window.firstResponder
        if let editor = responder as? NSTextView, editor.isFieldEditor {
            target = editor.delegate as? NSView
        } else {
            target = responder as? NSView
        }
    }

    func restore() -> Bool {
        guard let window, let target, target.window === window, target.acceptsFirstResponder,
              !target.isHiddenOrHasHiddenAncestor else { return false }
        return window.makeFirstResponder(target)
    }
}
