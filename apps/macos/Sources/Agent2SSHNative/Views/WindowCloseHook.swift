import AppKit
import SwiftUI

@MainActor
enum TerminalClosePrompt {
    static func confirm(_ sessions: [TerminalSession], quitting: Bool, closeLabel: String? = nil) -> Bool {
        guard let first = sessions.first else { return true }
        let alert = NSAlert()
        alert.messageText = sessions.count == 1
            ? L("结束「\(first.title)」的终端会话？")
            : L("结束 \(sessions.count) 个终端会话？")
        let sample = sessions.prefix(4).map(\.title).joined(separator: L("、"))
        alert.informativeText = sessions.count == 1
            ? L("\(first.address)\n正在运行的命令可能中断。")
            : L("\(sample)\(sessions.count > 4 ? L(" 等") : "")\n这些终端中运行的命令可能中断。")
        let transfers = sessions.filter { $0.files.transferring }.count
        if transfers > 0 {
            alert.informativeText += L("\n关闭会停止仍在进行的 \(transfers) 个文件传输。已完成的文件会保留。")
        }
        let cancel = alert.addButton(withTitle: L("取消"))
        cancel.keyEquivalent = "\r"
        let close = alert.addButton(withTitle: closeLabel ?? (quitting ? L("关闭并退出") : L("关闭窗口")))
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
            if let event = NSApp.currentEvent, event.type == .keyDown,
               event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
               event.charactersIgnoringModifiers == "w", workspace.tabs.displayed,
               let active = workspace.terminal {
                workspace.requestClosePane(active)
                return false
            }
            guard TerminalClosePrompt.confirm(workspace.tabs.live, quitting: false),
                  original?.windowShouldClose?(window) ?? true else { return false }
            workspace.tabs.endAll()
            return true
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

extension Workspace {
    func requestClosePane(_ session: TerminalSession) {
        guard let tab = tabs.containing(session) else { return }
        if tab.sessions.count == 1 {
            requestCloseTab(tab)
            return
        }
        if session.isClosed || TerminalClosePrompt.confirm([session], quitting: false, closeLabel: L("关闭分屏")) {
            removeTerminal(session)
        }
        terminal?.focus()
    }

    func requestCloseTab(_ tab: TerminalTab) {
        let live = tab.sessions.filter { !$0.isClosed }
        if TerminalClosePrompt.confirm(live, quitting: false, closeLabel: L("关闭标签页")) {
            removeTab(tab)
        }
        terminal?.focus()
    }
}
