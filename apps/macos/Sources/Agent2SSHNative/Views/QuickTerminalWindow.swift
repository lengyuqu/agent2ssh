import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class QuickTerminalWindow: NSObject, NSWindowDelegate {
    private(set) var session: TerminalSession?
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private weak var ownerWindow: NSWindow?

    func open(_ session: TerminalSession, workspace: Workspace) {
        precondition(self.session == nil)
        ownerWindow = NSApp.keyWindow
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 710, height: 435),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = L("快捷终端") + " · " + session.title
        window.identifier = NSUserInterfaceItemIdentifier("quick-terminal-window")
        window.setAccessibilityIdentifier("quick-terminal-window")
        window.contentMinSize = NSSize(width: 525, height: 255)
        window.delegate = self
        window.contentView = NSHostingView(rootView:
            QuickTerminalContent(
                session: session, service: workspace.remoteServiceName ?? L("本地服务"),
                move: { [weak workspace] in workspace?.moveQuickTerminalToTabs() },
                close: { [weak window] in window?.performClose(nil) }
            ).nativeAppTheme())
        self.session = session
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    /// Clear the old AppKit parent before SwiftUI mounts the same view in a tab.
    /// No networking or TerminalSession teardown occurs during this handoff.
    func takeLiveSession() -> TerminalSession? {
        guard let session, session.isAttached, session.terminalId != nil else { return nil }
        releaseWindow()
        ownerWindow?.makeKeyAndOrderFront(nil)
        return session
    }

    func confirmClosing(closeLabel: String = L("结束快捷终端")) -> Bool {
        guard let session, !session.isClosed else { return true }
        let summary = CloseProtectionSummary(sessionTitles: [session.title], sessionAddress: session.address,
                                             activeTransfers: session.files.transferring ? 1 : 0,
                                             broadcastInFlight: false, executionInFlight: false,
                                             playbookDirty: false)
        let content = TerminalClosePrompt.message(for: summary, quitting: false)
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = content.detail
        alert.addButton(withTitle: L("取消")).keyEquivalent = "\r"
        alert.addButton(withTitle: closeLabel).keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmClosing() }

    func windowWillClose(_ notification: Notification) {
        guard let sender = notification.object as? NSWindow, sender === window else { return }
        session?.close()
        releaseWindow(closing: true)
    }

    func close() {
        session?.close()
        releaseWindow()
    }

    private func releaseWindow(closing: Bool = false) {
        window?.delegate = nil
        window?.contentView = nil
        session?.view.removeFromSuperview()
        if !closing { window?.close() }
        window = nil
        session = nil
    }
}

private struct QuickTerminalContent: View {
    let session: TerminalSession
    let service: String
    let move: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(service + " / " + session.host + " · " + session.address)
                        .font(.callout.weight(.medium)).textSelection(.enabled)
                        .accessibilityIdentifier("quick-terminal-target")
                    Text(session.error ?? session.status).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("quick-terminal-status")
                }
                Spacer(minLength: 6)
                Button(L("移入主终端"), action: move)
                    .disabled(!session.isAttached || session.terminalId == nil)
                    .accessibilityIdentifier("quick-terminal-move")
                Button(L("关闭"), action: close)
                    .accessibilityIdentifier("quick-terminal-close")
            }
            .padding(10)
            Divider()
            QuickTerminalPrefillView(session: session, pageDisplayed: true)
            TerminalPane(terminal: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .task {
                    await Task.yield()
                    if !Task.isCancelled { session.focus() }
                }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quick-terminal-content")
    }
}

struct QuickTerminalPrefillView: View {
    let session: TerminalSession
    let pageDisplayed: Bool

    var body: some View {
        if let prefill = session.quickPrefill {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("待插入的审计命令")).font(.caption.weight(.medium))
                ScrollView {
                    Text(prefill.text).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("quick-terminal-prefilled-command")
                }
                .frame(maxHeight: 72)
                HStack {
                    if let outcome = session.quickPrefillOutcome {
                        Text(outcome.message).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("丢弃预填")) { session.discardQuickPrefill() }
                        .accessibilityIdentifier("quick-terminal-discard-prefill")
                    Button(L("插入输入行")) { session.insertQuickPrefill(pageDisplayed: pageDisplayed) }
                        .disabled(!session.isAttached)
                        .accessibilityIdentifier("quick-terminal-insert-prefill")
                }
            }
            .padding(8)
            .background(NativeAppColors.chrome)
            Divider()
        }
    }
}
