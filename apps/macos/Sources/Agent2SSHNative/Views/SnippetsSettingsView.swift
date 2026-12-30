import SwiftUI

/// Settings → 命令片段. The single place snippets are created, edited, searched
/// and deleted; the terminal's own menu only inserts them.
struct SnippetsSettingsView: View {
    let workspace: Workspace
    @Environment(\.settingsToolbarSection) private var toolbarSection
    var paletteAction: RemotePaletteRequest.SnippetAction?
    var paletteSnippet: Snippet?
    @State private var draft: SnippetDraft?
    @State private var deletion: Snippet?
    @State private var deletionRevision: UUID?
    @State private var running: Snippet?
    @State private var message: String?

    private var store: SnippetStore { workspace.snippets }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let message { Text(message).font(.callout).accessibilityIdentifier("snippet-message") }
            if store.uncertain { uncertainBanner }
            if !store.supported {
                Text(L("本地服务未提供片段存储，请先更新 daemon。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("snippet-unsupported")
            } else if let paletteAction {
                paletteContent(paletteAction)
            } else if store.loading && !store.loaded {
                ProgressView().controlSize(.small)
            } else if store.loaded && store.snippets.isEmpty {
                emptyState
            } else if store.loaded && store.matches.isEmpty {
                Text(L("没有匹配「\(store.query)」的片段。")).foregroundStyle(.secondary)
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
            SnippetEditor(store: store, draft: item, supportsParameters: workspace.supportsShared("snippets.params"),
                          recovery: workspace.workRecovery) { saved in
                draft = nil
                message = saved
            }
        }
        .onChange(of: workspace.hostRevision) { _, _ in
            deletion = nil
            deletionRevision = nil
            workspace.workRecovery.park(.snippet)
            draft = nil
        }
        .sheet(item: $running) { snippet in
            SnippetRunSheet(workspace: workspace, snippet: snippet)
        }
        .confirmationDialog(L("删除片段「\(deletion?.name ?? "")」？"),
                            isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                            presenting: deletion) { snippet in
            Button(L("删除"), role: .destructive) { delete(snippet) }
            Button(L("取消"), role: .cancel) { deletion = nil }
        } message: { snippet in
            if let service = workspace.remoteServiceName {
                Text(L("从远程服务「\(service)」删除片段。") + "\n" +
                     SnippetInsertion.summary(snippet.command, limit: 90))
            } else {
                Text(L("此操作只删除本机 daemon 中的片段，不影响任何终端。\n\(SnippetInsertion.summary(snippet.command, limit: 90))"))
            }
        }
    }

    @ViewBuilder private func paletteContent(_ action: RemotePaletteRequest.SnippetAction) -> some View {
        if store.loading {
            ProgressView().controlSize(.small)
        } else if let snippet = paletteSnippet {
            if store.snippets.filter({ $0.name == snippet.name }) == [snippet] {
                Text(snippet.name).font(.headline)
                    .accessibilityIdentifier("remote-mcp-snippet-target")
                Text(SnippetInsertion.summary(snippet.command, limit: 120)).textSelection(.enabled)
                if action == .delete {
                    Button(L("删除…"), role: .destructive) {
                        deletionRevision = store.bindingRevision
                        deletion = snippet
                    }
                    .disabled(store.mutating || store.uncertain)
                    .accessibilityIdentifier("remote-mcp-snippet-delete")
                } else {
                    Button(L("编辑")) { draft = SnippetDraft(snippet: snippet) }
                        .disabled(workspace.recoveredSnippet != nil || store.mutating || store.uncertain)
                        .accessibilityIdentifier("remote-mcp-snippet-edit")
                }
            } else {
                Text(L("该命令片段已不存在。")).foregroundStyle(.orange)
            }
        } else if action == .save {
            Button(L("新增片段…")) { draft = SnippetDraft() }
                .disabled(workspace.recoveredSnippet != nil || store.mutating || store.uncertain)
                .accessibilityIdentifier("remote-mcp-snippet-new")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if toolbarSection != .snippets {
                Text(L("命令片段")).font(.headline)
                Text(store.snippets.count.formatted()).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if paletteAction == nil {
            TextField(L("搜索名称、命令或说明"), text: Binding(get: { store.query },
                                                    set: { store.query = $0 }))
                .textFieldStyle(.roundedBorder)
                .font(.callout)
                .frame(width: 190)
                .accessibilityIdentifier("snippet-search")
            Button(L("刷新"), systemImage: "arrow.clockwise") { store.reload() }
                .disabled(!store.supported || store.loading)
                .accessibilityIdentifier("snippet-refresh")
            Button(L("新增片段…")) {
                message = nil
                draft = SnippetDraft()
            }
            .disabled(!store.supported || workspace.recoveredSnippet != nil)
            .accessibilityIdentifier("snippet-new")
            }
        }
    }

    private var uncertainBanner: some View {
        HStack(spacing: 8) {
            Label(L("写入结果待确认，已重新读取列表核对。"), systemImage: "questionmark.circle")
                .font(.callout).foregroundStyle(.orange)
            Spacer()
            Button(L("刷新")) { store.reload() }
                .accessibilityIdentifier("snippet-recheck")
        }
        .accessibilityIdentifier("snippet-uncertain")
    }

    private var emptyState: some View {
        ContentUnavailableView(L("还没有命令片段"), systemImage: "text.badge.plus",
                               description: Text(L("片段是可复用的命令文本；插入时只写入当前终端，不会自动回车执行。")))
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
                    if snippet.favorite == true { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                    Text(snippet.name).fontWeight(.medium)
                    if let insertion = SnippetInsertion.prepare(snippet.command), insertion.needsPreview {
                        Label(L("多行 · \(insertion.lineBreaks) 处换行"), systemImage: "text.alignleft")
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
            if workspace.supportsShared("snippets.params") {
                Button(L("参数执行…")) { running = snippet }
                    .accessibilityIdentifier("snippet-run-\(snippet.name)")
            }
            Button(L("编辑")) { message = nil; draft = SnippetDraft(snippet: snippet) }
                .disabled(workspace.recoveredSnippet != nil)
                .accessibilityIdentifier("snippet-edit-\(snippet.name)")
            Button(L("删除"), role: .destructive) {
                deletionRevision = store.bindingRevision
                deletion = snippet
            }
            .disabled(store.mutating)
                .accessibilityIdentifier("snippet-delete-\(snippet.name)")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .accessibilityIdentifier("snippet-row-\(snippet.name)")
    }

    private func delete(_ snippet: Snippet) {
        let revision = deletionRevision
        deletion = nil
        deletionRevision = nil
        guard let revision, revision == workspace.hostRevision,
              paletteAction == nil || (workspace.isPresentedService && !store.uncertain
                  && store.snippets.filter({ $0.name == snippet.name }) == [snippet]) else { return }
        store.delete(snippet.name, expectedRevision: revision) { result in
            switch result {
            case .success(let removed):
                message = removed ? L("已删除片段「\(snippet.name)」。") : L("该片段已不在列表中，请刷新核对。")
            case .failure(let error):
                message = L("删除未完成：\(error.localizedDescription)")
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
    var favorite: Bool? = nil
    var params: [SnippetParameter]? = nil

    var isNew: Bool { originalName == nil }

    init(restored: SnippetWorkDraft) {
        // Re-evaluate same-name collisions using the current service's inventory.
        originalName = nil
        name = restored.name
        command = restored.command
        description = restored.detail
        favorite = restored.favorite
        params = restored.parameters
    }

    var workDraft: SnippetWorkDraft {
        .init(name: name, command: command, detail: description, favorite: favorite, parameters: params)
    }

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
        favorite = snippet.favorite
        params = snippet.params
    }

    var request: SnippetRequest {
        SnippetRequest(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       command: command,
                       description: description.isEmpty ? nil : description, favorite: favorite, params: params)
    }
}

/// The snippet editor. A name that already exists replaces that entry — the
/// daemon keys on the name — so the collision is confirmed explicitly instead
/// of silently overwriting someone's command.
struct SnippetEditor: View {
    let store: SnippetStore
    let draft: SnippetDraft
    let done: (String) -> Void
    let supportsParameters: Bool
    let expectedRevision: UUID?
    var recovery: WorkRecovery?
    let restoring: Bool

    private var workDraft: SnippetWorkDraft {
        .init(name: name, command: command, detail: description, favorite: favorite, parameters: params?.map(\.value))
    }

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var command: String
    @State private var description: String
    @State private var favorite: Bool?
    private struct EditableParameter: Identifiable {
        let id = UUID()
        var value: SnippetParameter
    }
    @State private var params: [EditableParameter]?
    @State private var confirmingReplace = false
    @State private var saving = false
    @State private var error: String?

    init(store: SnippetStore, draft: SnippetDraft, supportsParameters: Bool = false,
         recovery: WorkRecovery? = nil, restoring: Bool = false, done: @escaping (String) -> Void) {
        self.store = store
        self.draft = draft
        self.done = done
        self.supportsParameters = supportsParameters
        self.recovery = recovery
        self.restoring = restoring
        self.expectedRevision = store.bindingRevision
        _name = State(initialValue: draft.name)
        _command = State(initialValue: draft.command)
        _description = State(initialValue: draft.description)
        _favorite = State(initialValue: draft.favorite)
        _params = State(initialValue: draft.params?.map { EditableParameter(value: $0) })
    }

    private var request: SnippetRequest {
        SnippetRequest(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       command: command,
                       description: description.isEmpty ? nil : description, favorite: favorite, params: params?.map(\.value))
    }

    private func parameterRow(_ parameter: EditableParameter) -> some View {
        let id = parameter.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField(L("名称"), text: parameterBinding(id, \.name, fallback: ""))
                TextField(L("说明"), text: Binding(get: { parameterValue(id)?.description ?? "" }, set: { value in
                    updateParameter(id) { $0.description = value.isEmpty ? nil : value }
                }))
                Toggle(L("必填"), isOn: parameterBinding(id, \.required, fallback: false))
                Button { params?.removeAll { $0.id == id } } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.plain)
            }
            HStack {
                Toggle(L("有默认值"), isOn: Binding(get: { parameterValue(id)?.default != nil }, set: { value in
                    updateParameter(id) { $0.default = value ? ($0.default ?? "") : nil }
                }))
                TextField(L("默认值"), text: Binding(get: { parameterValue(id)?.default ?? "" }, set: { value in
                    updateParameter(id) { $0.default = value }
                })).disabled(parameterValue(id)?.default == nil)
            }
        }
        .font(.caption)
    }

    private func parameterValue(_ id: UUID) -> SnippetParameter? {
        params?.first(where: { $0.id == id })?.value
    }

    private func updateParameter(_ id: UUID, _ update: (inout SnippetParameter) -> Void) {
        guard let index = params?.firstIndex(where: { $0.id == id }) else { return }
        var values = params ?? []
        update(&values[index].value)
        params = values
    }

    private func parameterBinding<Value>(_ id: UUID, _ key: WritableKeyPath<SnippetParameter, Value>,
                                         fallback: Value) -> Binding<Value> {
        Binding(get: { parameterValue(id)?[keyPath: key] ?? fallback }, set: { value in
            updateParameter(id) { $0[keyPath: key] = value }
        })
    }

    private var collision: Snippet? {
        guard let existing = store.existing(named: name) else { return nil }
        // Editing a snippet without renaming it is not a collision.
        return existing.name == draft.originalName ? nil : existing
    }

    private var insertion: SnippetInsertion? { SnippetInsertion.prepare(command) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.isNew ? L("新增片段") : L("编辑片段")).font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("名称")).font(.caption.weight(.medium))
                TextField(L("例如：查看服务日志"), text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("snippet-name")
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(L("命令")).font(.caption.weight(.medium))
                    Spacer()
                    if let insertion {
                        Text(insertion.needsPreview
                             ? L("多行 · 插入后需自行确认，不会自动执行")
                             : L("单行 · 插入后停在提示符"))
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
                Text(L("说明（可选）")).font(.caption.weight(.medium))
                TextField(L("这个片段做什么"), text: $description)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("snippet-description")
            }
            if supportsParameters {
                Toggle(L("收藏"), isOn: Binding(get: { favorite == true }, set: { favorite = $0 }))
                HStack {
                    Text(L("参数")).font(.caption.weight(.medium))
                    Spacer()
                    Button(L("添加参数")) {
                        params = (params ?? []) + [EditableParameter(value: SnippetParameter(name: "", description: nil, default: nil, required: false))]
                    }
                }
                if let params, !params.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(params) { parameter in
                                parameterRow(parameter)
                            }
                        }
                    }.frame(maxHeight: 140)
                }
            }
            if let collision {
                Label(L("已存在同名片段，保存会整条替换它的命令、说明及参数。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("snippet-collision")
                Text(SnippetInsertion.summary(collision.command, limit: 90))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if let error = error ?? (restoring ? store.error : nil) {
                Text(error).font(.callout).foregroundStyle(.red)
                    .accessibilityIdentifier("snippet-error")
                if restoring && !store.loaded {
                    Button(L("刷新")) { store.reload() }
                }
            }
            Text(L("片段只保存文本。插入时写入当前终端的光标位置，不按回车，也不会发往其它窗格。"))
                .font(.caption2).foregroundStyle(.secondary)
            HStack {
                Spacer()
                if recovery?.activeKinds.contains(.snippet) == true {
                    Button(L("保留草稿并关闭")) {
                        recovery?.park(.snippet)
                        dismiss()
                    }
                }
                Button(recovery?.activeKinds.contains(.snippet) == true ? L("放弃并关闭") : L("取消"), role: .cancel) {
                    recovery?.clear(.snippet)
                    dismiss()
                }
                    .accessibilityIdentifier("snippet-cancel")
                Button(collision == nil ? L("保存") : L("替换")) { attemptSave() }
                    .buttonStyle(.borderedProminent)
                    .disabled(request.validate() != nil || saving || store.mutating ||
                        (restoring && (!store.loaded || store.loading || store.uncertain)) ||
                        expectedRevision != store.bindingRevision)
                    .accessibilityIdentifier(collision == nil ? "snippet-save" : "snippet-replace")
            }
        }
        .padding(18)
        .frame(width: 480)
        .task { if restoring { store.reload() } }
        .onChange(of: workDraft, initial: true) { _, snapshot in
            guard expectedRevision == store.bindingRevision else { return }
            if restoring || snapshot != draft.workDraft {
                recovery?.checkpoint(.snippet(snapshot), kind: .snippet)
            } else {
                recovery?.clear(.snippet)
            }
        }
        .disabled(saving)
        .interactiveDismissDisabled(saving || recovery?.activeKinds.contains(.snippet) == true)
        .confirmationDialog(L("替换同名片段「\(name)」？"),
                            isPresented: $confirmingReplace) {
            Button(L("替换"), role: .destructive) { save() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("原有命令、说明及参数会被这次的内容整条替换。"))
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
        guard !saving, expectedRevision == store.bindingRevision else { return }
        let frozen = request
        error = nil
        saving = true
        store.save(frozen, expectedRevision: expectedRevision) { result in
            saving = false
            switch result {
            case .success:
                recovery?.clear(.snippet)
                dismiss()
                done(L("已保存片段「\(frozen.name)」。"))
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}
