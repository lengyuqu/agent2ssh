import AppKit
import SwiftUI

@MainActor
enum TerminalClosePrompt {
    static func confirm(_ terminal: TerminalSession, quitting: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "结束 \(terminal.host) 的终端会话？"
        alert.informativeText = "继续会关闭当前 SSH 终端。"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\r"
        let close = alert.addButton(withTitle: quitting ? "关闭并退出" : "关闭窗口")
        close.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }
}

struct WindowCloseHook: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> CloseView { CloseView(workspace: workspace) }
    func updateNSView(_ nsView: CloseView, context: Context) {}

    @MainActor
    final class CloseView: NSView {
        private let hook: CloseDelegate
        private weak var attachedWindow: NSWindow?

        init(workspace: Workspace) {
            hook = CloseDelegate(workspace: workspace)
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let old = attachedWindow, old.delegate === hook { old.delegate = hook.original }
            attachedWindow = window
            hook.original = window?.delegate
            window?.delegate = hook
        }
    }

    @MainActor
    private final class CloseDelegate: NSObject, NSWindowDelegate {
        // AppKit sets this delegate and forwards its optional methods on the main thread.
        nonisolated(unsafe) weak var original: (any NSWindowDelegate)?
        private let workspace: Workspace

        init(workspace: Workspace) { self.workspace = workspace }

        func windowShouldClose(_ window: NSWindow) -> Bool {
            if let terminal = workspace.terminal, !terminal.isClosed {
                guard TerminalClosePrompt.confirm(terminal, quitting: false) else { return false }
                guard original?.windowShouldClose?(window) ?? true else { return false }
                terminal.close()
                return true
            }
            return original?.windowShouldClose?(window) ?? true
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if original?.responds(to: selector) == true { return original }
            return super.forwardingTarget(for: selector)
        }
    }
}
