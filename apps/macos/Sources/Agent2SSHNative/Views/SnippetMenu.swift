import SwiftUI

/// The terminal toolbar's snippet menu: pick a snippet and it is inserted into
/// the active pane, unsubmitted.
///
/// A multi-line snippet asks first. Its stored text carries line breaks, and a
/// shell treats each one as a submit — so what is about to be sent is shown in
/// full, with the line breaks made visible, before anything reaches the PTY.
struct SnippetMenu: View {
    let workspace: Workspace
    let pageDisplayed: Bool
    @State private var confirming: Snippet?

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
                Text("本地服务未提供片段存储")
            } else if store.snippets.isEmpty {
                Text(store.loaded ? "还没有命令片段" : "正在读取片段…")
                Divider()
                Button("管理片段…") { openSettings() }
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
                Button("管理片段…") { openSettings() }
            }
        } label: {
            Image(systemName: "text.append")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(helpText)
        .accessibilityLabel("插入命令片段")
        .accessibilityIdentifier("terminal-snippets")
        // The daemon is the source of truth and another client (the CLI, a sync
        // import, a second window) can change it at any time, so the list is
        // re-read when the toolbar appears rather than only once at bind time.
        .task(id: workspace.available) {
            if store.supported { store.reload() }
        }
        .confirmationDialog("插入多行片段「\(confirming?.name ?? "")」？",
                            isPresented: Binding(get: { confirming != nil },
                                                 set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { snippet in
            Button("插入") {
                let pending = snippet
                confirming = nil
                workspace.insertSnippet(pending, pageDisplayed: pageDisplayed)
            }
            Button("取消", role: .cancel) { confirming = nil }
        } message: { snippet in
            // Show every line, with the breaks made visible, so "how many
            // commands is this" is answerable before the text is sent.
            Text("这个片段包含换行。插入后每一行都会留在远端输入行，由你自己按回车执行：\n\n\(snippet.command)")
        }
    }

    private var helpText: String {
        if let rejection { return rejection.message }
        return "把片段插入当前终端（不回车执行）"
    }

    private func insert(_ snippet: Snippet) {
        guard let insertion = SnippetInsertion.prepare(snippet.command) else {
            workspace.noteAction("片段「\(snippet.name)」没有可插入的内容。")
            return
        }
        if insertion.needsPreview {
            confirming = snippet
        } else {
            workspace.insertSnippet(snippet, pageDisplayed: pageDisplayed)
        }
    }

    private func openSettings() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
}
