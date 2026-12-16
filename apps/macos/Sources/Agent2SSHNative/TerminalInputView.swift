import AppKit
import SwiftTerm

final class TerminalInputView: TerminalView {
    private var activatedSource: NSTextInputSourceIdentifier?

    override var hasFocus: Bool {
        didSet {
            if hasFocus { refreshInputContext() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        let center = NotificationCenter.default
        let sourceChanged = NSTextInputContext.keyboardSelectionDidChangeNotification
        let windowBecameKey = NSWindow.didBecomeKeyNotification
        center.removeObserver(self, name: sourceChanged, object: nil)
        center.removeObserver(self, name: windowBecameKey, object: nil)
        activatedSource = nil

        guard let window else { return }
        center.addObserver(self, selector: #selector(inputContextDidChange(_:)), name: sourceChanged, object: nil)
        center.addObserver(self, selector: #selector(inputContextDidChange(_:)), name: windowBecameKey, object: window)
        refreshInputContext()
    }

    @objc private func inputContextDidChange(_ notification: Notification) {
        refreshInputContext()
    }

    private func refreshInputContext() {
        // AppKit can report the newly selected source while the terminal context
        // still inserts raw keys. Re-activate it after AppKit finishes updating
        // focus or the keyboard source, before the next composition starts.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window,
                  window.isKeyWindow, window.firstResponder === self,
                  let context = self.inputContext, !self.hasMarkedText(),
                  let source = context.selectedKeyboardInputSource,
                  source != self.activatedSource else { return }

            self.activatedSource = source
            context.deactivate()
            context.activate()
        }
    }
}
