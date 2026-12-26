import SwiftUI

/// The terminal toolbar's snippet menu: pick a snippet and it is inserted into
/// the active pane, unsubmitted.
///
/// This menu makes no decisions of its own. It hands the snippet to
/// `Workspace.insertSnippet` with its entry point, and the workspace decides
/// whether a preview is needed, re-checks the target and reports what the
/// terminal actually did. The confirmation dialog lives in `MainWindow`, so
/// this menu and the macOS menu bar produce the same one.
struct SnippetMenu: View {
    let workspace: Workspace
    let pageDisplayed: Bool

    private var store: SnippetStore { workspace.snippets }
    private var target: TerminalSession? { workspace.tabs.current }

    private var rejection: SnippetTarget.Rejection? {
        SnippetTarget.checkDelivery(
            hasTerminal: target != nil,
            displayed: pageDisplayed,
            connected: target.map { !$0.isClosed && !$0.isOpening } ?? false,
            holdsFirstResponder: target?.view.holdsFirstResponder == true,
            appActive: NSApp.isActive)
    }

    var body: some View {
        Menu {
            if !store.supported {
                Text(L("本地服务未提供片段存储"))
            } else if store.snippets.isEmpty {
                Text(store.loaded ? L("还没有命令片段") : L("正在读取片段…"))
                Divider()
                Button(L("管理片段…")) { openSettings() }
            } else {
                ForEach(store.matches.prefix(20)) { snippet in
                    Button {
                        insert(snippet)
                    } label: {
                        // The summary keeps a multi-line command readable in a
                        // menu row instead of collapsing it into its first line.
                        Text("\(snippet.name) — \(SnippetInsertion.summary(snippet.command, limit: 48))")
                    }
                    .disabled(rejection != nil)
                }
                Divider()
                Button(L("管理片段…")) { openSettings() }
            }
        } label: {
            Image(systemName: "text.append")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(helpText)
        .accessibilityLabel(L("插入命令片段"))
        .accessibilityIdentifier("terminal-snippets")
        // The daemon is the source of truth and another client (the CLI, a sync
        // import, a second window) can change it at any time, so the list is
        // re-read when the toolbar appears rather than only once at bind time.
        .task(id: workspace.available) {
            if store.supported { store.reload() }
        }
    }

    private var helpText: String {
        if let rejection { return rejection.message }
        return L("把片段插入当前终端（不回车执行）")
    }

    private func insert(_ snippet: Snippet) {
        workspace.insertSnippet(snippet, from: .toolbar, pageDisplayed: pageDisplayed)
    }

    private func openSettings() {
        if workspace.remoteServiceName != nil {
            workspace.remoteSnippetsPresented = true
            return
        }
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
}
