import AppKit
import SwiftUI

/// The panel belongs to a single pane. It overlays the terminal so that
/// opening a search or expanding output does not reflow the remote PTY.
struct TerminalCommandPanel: View {
    let session: TerminalSession
    let workspace: Workspace
    let mode: TerminalCommandPanelMode
    let panelID: UUID
    @State private var query = ""
    @State private var matches: Set<UUID> = []
    @State private var selectedHistory: UUID?
    @State private var expanded: UUID?
    @State private var output: String?
    @State private var previewTruncated = false
    @State private var notice: String?
    @State private var copying = false

    private var isCurrentPanel: Bool {
        workspace.terminal === session && workspace.tabs.displayed &&
            session.commandPanelID == panelID && session.commandPanel == mode
    }

    private var history: [TerminalHistoryEntry] {
        session.commandHistory.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }
    }

    private var blocks: [TerminalCommandBlockInfo] {
        session.commandBlocks.reversed().filter { query.isEmpty || matches.contains($0.id)
            || $0.command?.localizedCaseInsensitiveContains(query) == true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(mode == .history ? L("搜索命令历史") : L("命令块")).font(.headline)
                Spacer()
                Text(session.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Button(L("关闭"), systemImage: "xmark.circle.fill") { dismiss() }
                    .buttonStyle(.plain).labelStyle(.iconOnly).help(L("关闭"))
                    .accessibilityIdentifier("close-command-panel")
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TerminalCommandSearchField(
                    text: $query,
                    placeholder: mode == .history ? L("搜索命令") : L("搜索命令或输出"),
                    focusOnMount: session.selectedCommandBlock == nil,
                    canFocus: { isCurrentPanel },
                    submit: {
                        guard mode == .history,
                              let selected = history.first(where: { $0.id == selectedHistory }) ?? history.first
                        else { return }
                        insert(selected)
                    },
                    move: { offset in
                        guard mode == .history, !history.isEmpty else { return false }
                        let current = history.firstIndex(where: { $0.id == selectedHistory }) ?? 0
                        let next = min(history.count - 1, max(0, current + offset))
                        selectedHistory = history[next].id
                        return true
                    },
                    dismiss: dismiss)
                    .frame(height: 23)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle") }
                        .buttonStyle(.plain).help(L("清空搜索"))
                }
            }
            if mode == .history {
                Text(session.commandInputReady
                     ? L("当前会话的历史 · 选择后插入输入行，按回车执行")
                     : L("当前会话的历史 · 等待 Shell 提示符后可插入"))
                    .font(.caption).foregroundStyle(.secondary)
                historyList
            } else {
                blockList
            }
            if let notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("terminal-command-notice")
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .onAppear {
            if let id = session.selectedCommandBlock { inspect(id) }
            else { selectedHistory = history.first?.id }
        }
        .onChange(of: session.selectedCommandBlock) { _, id in
            if let id { inspect(id) }
        }
        .onChange(of: session.commandBlocks) { _, _ in
            if let expanded { load(expanded) }
        }
        .onChange(of: query) { _, _ in
            matches = []
            selectedHistory = history.first?.id
        }
        .task(id: SearchRequest(query: query, blocks: session.commandBlocks)) {
            guard mode == .blocks, !query.isEmpty else { return }
            let term = query
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            var found: Set<UUID> = []
            for (index, block) in session.commandBlocks.reversed().enumerated() {
                if Task.isCancelled { return }
                if session.view.terminal.commandBlockText(block.id, limit: ClipboardCopyCenter.maxUTF8Bytes)?
                    .localizedCaseInsensitiveContains(term) == true { found.insert(block.id) }
                if index % 10 == 9 { await Task.yield() }
            }
            guard !Task.isCancelled, term == query else { return }
            matches = found

            // Block metadata does not change for each PTY message. While a
            // command is running, refresh only that block's output match at
            // a modest cadence so streaming output becomes searchable.
            while let active = session.commandBlocks.last, active.endedAt == nil {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, term == query, isCurrentPanel else { return }
                if session.view.terminal.commandBlockText(active.id, limit: ClipboardCopyCenter.maxUTF8Bytes)?
                    .localizedCaseInsensitiveContains(term) == true {
                    found.insert(active.id)
                } else { found.remove(active.id) }
                if matches != found { matches = found }
            }
        }
        .task(id: expanded) {
            guard let id = expanded else { return }
            while session.commandBlocks.contains(where: { $0.id == id && $0.endedAt == nil }) {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, expanded == id, isCurrentPanel else { return }
                load(id)
            }
        }
        .onExitCommand { dismiss() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(mode == .history ? "terminal-history-panel" : "terminal-blocks-panel")
    }

    private struct SearchRequest: Equatable {
        let query: String
        let blocks: [TerminalCommandBlockInfo]
    }

    private var historyList: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if history.isEmpty { emptyText }
                    ForEach(history) { entry in
                        Button { insert(entry) } label: {
                            HStack(alignment: .firstTextBaseline) {
                                Text(entry.text).font(.system(.body, design: .monospaced))
                                    .lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
                                Text(entry.submittedAt, style: .time).font(.caption2).foregroundStyle(.secondary)
                                Image(systemName: "arrow.turn.down.left").font(.caption)
                            }
                            .padding(6)
                            .background(selectedHistory == entry.id ? Color.accentColor.opacity(0.16) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!session.commandInputReady)
                        .help(L("插入（不执行）"))
                        .accessibilityIdentifier("terminal-history-entry")
                        .id(entry.id)
                        Divider()
                    }
                }
            }
            .onChange(of: selectedHistory) { _, id in
                if let id { reader.scrollTo(id, anchor: .center) }
            }
        }
        .frame(minHeight: 52, maxHeight: .infinity)
    }

    private var blockList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 7) {
                if blocks.isEmpty { emptyText }
                ForEach(blocks) { block in
                    VStack(alignment: .leading, spacing: 6) {
                        Button {
                            if expanded == block.id {
                                expanded = nil
                                session.view.highlightCommandBlock(nil)
                            } else { inspect(block.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 7) {
                                Image(systemName: expanded == block.id ? "chevron.down" : "chevron.right")
                                    .font(.caption2).padding(.top, 4)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(block.command ?? L("命令文本不可用"))
                                        .font(.system(.body, design: .monospaced))
                                        .lineLimit(3)
                                    HStack(spacing: 6) {
                                        Text(block.origin == .shell ? L("Shell 标记") : L("提示符推断"))
                                        Text(block.state.title)
                                        if let code = block.exitCode {
                                            Text(L("退出码 \(code)"))
                                                .foregroundStyle(code == 0 ? Color.green : Color.orange)
                                        }
                                        Spacer()
                                        Text(block.startedAt, style: .time)
                                    }
                                    .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("terminal-command-block")
                        if expanded == block.id {
                            HStack(spacing: 10) {
                                if let fold = session.commandFolds[block.id] {
                                    Button(fold == .expanded ? L("折叠终端输出") : L("展开终端输出"),
                                           systemImage: fold == .expanded ? "chevron.up" : "chevron.down") {
                                        session.view.toggleCommandFold(block.id)
                                    }
                                    .labelStyle(.iconOnly)
                                    .help(fold == .expanded ? L("折叠终端输出") : L("展开终端输出"))
                                    .accessibilityIdentifier("terminal-command-fold")
                                }
                                Button(L("定位"), systemImage: "arrow.up.left") { locate(block.id) }
                                Button(L("复制命令块"), systemImage: "doc.on.doc") { copy(block.id, image: false) }
                                Button(L("复制为图片"), systemImage: "photo") { copy(block.id, image: true) }
                                Button(L("刷新"), systemImage: "arrow.clockwise") { load(block.id) }
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(copying)
                            ScrollView([.horizontal, .vertical]) {
                                Text(output ?? L("命令块内容已超出滚屏范围或复制上限。"))
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(7)
                                    .accessibilityIdentifier("terminal-command-output")
                            }
                            .frame(maxHeight: 162)
                            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                            if previewTruncated {
                                Text(L("输出预览已截断，可复制完整命令块。"))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(7)
                    .background(expanded == block.id ? Color.accentColor.opacity(0.09) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    Divider()
                }
            }
        }
        .frame(minHeight: 52, maxHeight: .infinity)
    }

    private var emptyText: some View {
        Text(query.isEmpty ? L("当前会话尚无命令记录") : L("没有匹配的命令"))
            .font(.caption).foregroundStyle(.secondary).padding(8)
    }

    private func dismiss() {
        guard isCurrentPanel else { return }
        session.focus()
        session.dismissCommandPanel()
    }

    private func inspect(_ id: UUID) {
        expanded = id
        load(id)
        locate(id)
    }

    private func load(_ id: UUID) {
        guard let text = session.view.terminal.commandBlockText(id, limit: ClipboardCopyCenter.maxUTF8Bytes) else {
            if output != nil { output = nil }
            previewTruncated = false
            return
        }
        let truncated = text.utf8.count > 128 * 1024
        let next = truncated ? String(decoding: text.utf8.prefix(128 * 1024), as: UTF8.self) : text
        if output != next { output = next }
        if previewTruncated != truncated { previewTruncated = truncated }
    }

    private func locate(_ id: UUID) {
        if !session.view.locateCommandBlock(id) { notice = L("命令块内容已超出滚屏范围或复制上限。") }
        else { notice = nil }
    }

    private func copy(_ id: UUID, image: Bool) {
        copying = true
        Task {
            defer { copying = false }
            guard isCurrentPanel else { return }
            switch await session.view.copyCommandBlock(id, image: image) {
            case .copied: notice = image ? L("已复制脱敏命令块图片") : L("已复制脱敏命令块")
            case .failed(let error): notice = error
            case .superseded: break
            }
        }
    }

    private func insert(_ entry: TerminalHistoryEntry) {
        guard isCurrentPanel, session.commandInputReady else { return }
        // The selected row is the explicit insertion action. The existing
        // Ghostty paste path refuses multiline input without bracketed paste.
        Task { @MainActor in
            await Task.yield()
            guard isCurrentPanel else { return }
            guard session.commandInputReady else {
                notice = L("等待 Shell 提示符后可插入历史命令。")
                return
            }
            session.focus()
            guard isCurrentPanel else { return }
            let result = session.insertHistory(entry, pageDisplayed: workspace.tabs.displayed)
            if result.isSuccess {
                session.dismissCommandPanel()
                workspace.noteAction(result.message)
            } else {
                notice = result.message
            }
        }
    }
}


/// AppKit owns the terminal's first responder. Give the search field the
/// same native focus path so Ctrl-R opens a real editable field immediately,
/// including when the SwiftUI overlay is hosted above an NSView.
private struct TerminalCommandSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusOnMount: Bool
    let canFocus: () -> Bool
    let submit: () -> Void
    let move: (Int) -> Bool
    let dismiss: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SearchTextField {
        let field = SearchTextField()
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = placeholder
        field.stringValue = text
        field.delegate = context.coordinator
        field.focusOnMount = focusOnMount
        field.canFocus = canFocus
        field.setAccessibilityLabel(placeholder)
        field.setAccessibilityIdentifier("terminal-command-search")
        return field
    }

    func updateNSView(_ field: SearchTextField, context: Context) {
        context.coordinator.parent = self
        field.canFocus = canFocus
        if field.stringValue != text { field.stringValue = text }
    }

    final class SearchTextField: NSTextField {
        var focusOnMount = false
        var canFocus: () -> Bool = { false }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusOnMount, window != nil else { return }
            focusOnMount = false
            DispatchQueue.main.async { [weak self] in
                guard let self, canFocus() else { return }
                window?.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TerminalCommandSearchField
        init(_ parent: TerminalCommandSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Leave marked-text editing to the field's input method.
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): parent.submit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.dismiss(); return true
            case #selector(NSResponder.moveUp(_:)): return parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): return parent.move(1)
            default: return false
            }
        }
    }
}
