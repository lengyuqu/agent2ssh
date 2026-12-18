import SwiftUI

/// Settings → 命令片段. The single place snippets are created, edited, searched
/// and deleted; the terminal's own menu only inserts them.
struct SnippetsSettingsView: View {
    let workspace: Workspace
    @State private var draft: SnippetDraft?
    @State private var deletion: Snippet?
    @State private var message: String?

    private var store: SnippetStore { workspace.snippets }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let message { Text(message).font(.callout).accessibilityIdentifier("snippet-message") }
            if store.uncertain { uncertainBanner }
            if !store.supported {
                Text("本地服务未提供片段存储，请先更新 daemon。")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("snippet-unsupported")
            } else if store.loading && !store.loaded {
                ProgressView().controlSize(.small)
            } else if store.loaded && store.snippets.isEmpty {
                emptyState
            } else if store.loaded && store.matches.isEmpty {
                Text("没有匹配「\(store.query)」的片段。").foregroundStyle(.secondary)
                    .accessibilityIdentifier("snippet-no-match")
            } else {
                list
            }
        }
        .padding(18)
        .frame(minWidth: 520, minHeight: 380)
        // Always re-read on appearance: the file is shared, so a snippet created
        // by the CLI or another window must not need a manual refresh.
        .task { if store.supported { store.reload() } }
        .sheet(item: $draft) { item in
            SnippetEditor(store: store, draft: item) { saved in
                draft = nil
                message = saved
            }
        }
        .confirmationDialog("删除片段「\(deletion?.name ?? "")」？",
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            presenting: deletion) { snippet in
            Button("删除", role: .destructive) { delete(snippet) }
            Button("取消", role: .cancel) { deletion = nil }
        } message: { snippet in
            Text("此操作只删除本机 daemon 中的片段，不影响任何终端。\n\(SnippetInsertion.summary(snippet.command, limit: 90))")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("命令片段").font(.headline)
            Text(store.snippets.count.formatted()).font(.caption).foregroundStyle(.secondary)
            Spacer()
            TextField("搜索名称、命令或说明", text: Binding(get: { store.query },
                                                    set: { store.query = $0 }))
                .textFieldStyle(.roundedBorder)
                .font(.callout)
                .frame(width: 190)
                .accessibilityIdentifier("snippet-search")
            Button("刷新", systemImage: "arrow.clockwise") { store.reload() }
                .disabled(!store.supported || store.loading)
                .accessibilityIdentifier("snippet-refresh")
            Button("新增片段…") {
                message = nil
                draft = SnippetDraft()
            }
            .disabled(!store.supported)
            .accessibilityIdentifier("snippet-new")
        }
    }

    private var uncertainBanner: some View {
        HStack(spacing: 8) {
            Label("写入结果待确认，已重新读取列表核对。", systemImage: "questionmark.circle")
                .font(.callout).foregroundStyle(.orange)
            Spacer()
            Button("刷新") { store.reload() }
                .accessibilityIdentifier("snippet-recheck")
        }
        .accessibilityIdentifier("snippet-uncertain")
    }

    private var emptyState: some View {
        ContentUnavailableView("还没有命令片段", systemImage: "text.badge.plus",
                               description: Text("片段是可复用的命令文本；插入时只写入当前终端，不会自动回车执行。"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("snippet-empty")
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(store.matches) { snippet in
                    row(snippet)
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("snippet-list")
    }

    private func row(_ snippet: Snippet) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(snippet.name).fontWeight(.medium)
                    if let insertion = SnippetInsertion.prepare(snippet.command), insertion.needsPreview {
                        Label("多行 · \(insertion.lineBreaks) 处换行", systemImage: "text.alignleft")
                            .font(.caption2).foregroundStyle(.orange)
                            .accessibilityIdentifier("snippet-multiline-\(snippet.name)")
                    }
                }
                Text(SnippetInsertion.summary(snippet.command, limit: 120))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                if let description = snippet.description {
                    Text(description).font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button("编辑") { message = nil; draft = SnippetDraft(snippet: snippet) }
                .accessibilityIdentifier("snippet-edit-\(snippet.name)")
            Button("删除", role: .destructive) { deletion = snippet }
                .accessibilityIdentifier("snippet-delete-\(snippet.name)")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .accessibilityIdentifier("snippet-row-\(snippet.name)")
    }

    private func delete(_ snippet: Snippet) {
        deletion = nil
        store.delete(snippet.name) { result in
            switch result {
            case .success(let removed):
                message = removed ? "已删除片段「\(snippet.name)」。" : "该片段已不在列表中，请刷新核对。"
            case .failure(let error):
                message = "删除未完成：\(error.localizedDescription)"
            }
        }
    }
}

/// The editor's working copy. `isNew` decides the title and whether a name
/// collision needs confirming; the stored snippet is never mutated in place.
struct SnippetDraft: Identifiable {
    let id = UUID()
    var originalName: String?
    var name: String
    var command: String
    var description: String

    var isNew: Bool { originalName == nil }

    init() {
        originalName = nil
        name = ""
        command = ""
        description = ""
    }

    init(snippet: Snippet) {
        originalName = snippet.name
        name = snippet.name
        command = snippet.command
        description = snippet.description ?? ""
    }

    var request: SnippetRequest {
        SnippetRequest(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       command: command,
                       description: description.isEmpty ? nil : description)
    }
}

/// The snippet editor. A name that already exists replaces that entry — the
/// daemon keys on the name — so the collision is confirmed explicitly instead
/// of silently overwriting someone's command.
struct SnippetEditor: View {
    let store: SnippetStore
    let draft: SnippetDraft
    let done: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var command: String
    @State private var description: String
    @State private var confirmingReplace = false
    @State private var error: String?

    init(store: SnippetStore, draft: SnippetDraft, done: @escaping (String) -> Void) {
        self.store = store
        self.draft = draft
        self.done = done
        _name = State(initialValue: draft.name)
        _command = State(initialValue: draft.command)
        _description = State(initialValue: draft.description)
    }

    private var request: SnippetRequest {
        SnippetRequest(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       command: command,
                       description: description.isEmpty ? nil : description)
    }

    private var collision: Snippet? {
        guard let existing = store.existing(named: name) else { return nil }
        // Editing a snippet without renaming it is not a collision.
        return existing.name == draft.originalName ? nil : existing
    }

    private var insertion: SnippetInsertion? { SnippetInsertion.prepare(command) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? "新增片段" : "编辑片段").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text("名称").font(.caption.weight(.medium))
                TextField("例如：查看服务日志", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("snippet-name")
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("命令").font(.caption.weight(.medium))
                    Spacer()
                    if let insertion {
                        Text(insertion.needsPreview
                             ? "多行 · 插入后需自行确认，不会自动执行"
                             : "单行 · 插入后停在提示符")
                            .font(.caption2)
                            .foregroundStyle(insertion.needsPreview ? .orange : .secondary)
                    }
                }
                TextEditor(text: $command)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 110)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                    .accessibilityIdentifier("snippet-command")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("说明（可选）").font(.caption.weight(.medium))
                TextField("这个片段做什么", text: $description)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("snippet-description")
            }
            if let collision {
                Label("已存在同名片段，保存会整条替换它的命令与说明。",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("snippet-collision")
                Text(SnippetInsertion.summary(collision.command, limit: 90))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .accessibilityIdentifier("snippet-error")
            }
            Text("片段只保存文本。插入时写入当前终端的光标位置，不按回车，也不会发往其它窗格。")
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .accessibilityIdentifier("snippet-cancel")
                Button(collision == nil ? "保存" : "替换") { attemptSave() }
                    .buttonStyle(.borderedProminent)
                    .disabled(request.validate() != nil)
                    .accessibilityIdentifier(collision == nil ? "snippet-save" : "snippet-replace")
            }
        }
        .padding(18)
        .frame(width: 480)
        .confirmationDialog("替换同名片段「\(name)」？",
                            isPresented: $confirmingReplace) {
            Button("替换", role: .destructive) { save() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("原有命令与说明会被这次的内容整条替换。")
        }
    }

    private func attemptSave() {
        guard let invalid = request.validate() else {
            if collision != nil { confirmingReplace = true } else { save() }
            return
        }
        error = invalid
    }

    private func save() {
        error = nil
        store.save(request) { result in
            switch result {
            case .success:
                dismiss()
                done("已保存片段「\(request.name)」。")
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}
