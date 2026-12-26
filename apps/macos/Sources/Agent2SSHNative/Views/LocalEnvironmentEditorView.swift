import SwiftUI

struct LocalEnvironmentEditorButton: View {
    let workspace: Workspace
    @State private var target: LocalEnvironmentEditorTarget?
    @State private var open = false

    var body: some View {
        Button(L("管理自定义环境…"), systemImage: "slider.horizontal.3") {
            if let current = workspace.localEnvironmentEditorTarget {
                target = current
                open = true
            }
        }
        .buttonStyle(.borderless)
        .font(.caption)
        .disabled(workspace.localEnvironmentEditorTarget == nil)
        .help(L("编辑当前本机配置目录中的 environments.toml。"))
        .accessibilityIdentifier("exec-environments-manage")
        .sheet(isPresented: $open) {
            if let target {
                LocalEnvironmentEditorView(workspace: workspace, target: target)
            }
        }
    }
}

private struct LocalEnvironmentVariable: Identifiable {
    let id = UUID()
    var name: String
    var value: String
}

private struct LocalEnvironmentDraft {
    var originalId: String?
    var id = ""
    var description = ""
    var base = "default"
    var distro = ""
    var cwd = ""
    var prelude = ""
    var variables: [LocalEnvironmentVariable] = []

    init(_ definition: LocalEnvironmentDefinition? = nil) {
        guard let definition else { return }
        originalId = definition.id
        id = definition.id
        description = definition.description ?? ""
        base = definition.base ?? "default"
        distro = definition.distro ?? ""
        cwd = definition.cwd ?? ""
        prelude = definition.prelude ?? ""
        variables = definition.env.keys.sorted().map {
            LocalEnvironmentVariable(name: $0, value: definition.env[$0] ?? "")
        }
    }

    func definition() throws -> LocalEnvironmentDefinition {
        var env: [String: String] = [:]
        for variable in variables {
            guard let name = optional(variable.name) else { throw LocalEnvironmentEditorError.unnamedVariable }
            guard env.updateValue(variable.value, forKey: name) == nil else {
                throw LocalEnvironmentEditorError.duplicateVariable(name)
            }
        }
        return LocalEnvironmentDefinition(id: id.trimmingCharacters(in: .whitespacesAndNewlines),
                                          description: optional(description),
                                          base: base == "default" ? nil : base,
                                          distro: base == "wsl" ? optional(distro) : nil,
                                          cwd: optional(cwd),
                                          prelude: prelude.isEmpty ? nil : prelude,
                                          env: env)
    }

    private func optional(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct LocalEnvironmentEditorView: View {
    let workspace: Workspace
    let target: LocalEnvironmentEditorTarget
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: LocalEnvironmentEditorSnapshot?
    @State private var draft = LocalEnvironmentDraft()
    @State private var editing = false
    @State private var busy = false
    @State private var message: String?
    @State private var confirmation: LocalEnvironmentEditorRequest?
    @State private var showConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("自定义执行环境")).font(.headline)
                    Text(target.path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L("刷新"), systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(busy)
                    .accessibilityIdentifier("local-environments-refresh")
            }
            if let message {
                Text(message)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("local-environments-error")
            }
            if snapshot?.diagnostic != nil {
                Text(L("daemon 无法加载当前文件。请在执行环境列表查看诊断。"))
                    .font(.caption).foregroundStyle(.orange)
            }
            Divider()
            HStack(alignment: .top, spacing: 12) {
                list
                    .frame(width: 160, alignment: .leading)
                Divider()
                if editing {
                    editor
                } else {
                    ContentUnavailableView(L("选择或新增环境"), systemImage: "terminal")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .disabled(busy)
            Divider()
            HStack {
                if editing, let id = draft.originalId, let snapshot {
                    Button(L("删除…"), role: .destructive) {
                        confirm(.init(action: .delete, expectedRevision: snapshot.revision, id: id))
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("local-environments-delete")
                }
                Spacer()
                Button(L("关闭")) { dismiss() }
                    .disabled(busy)
                    .accessibilityIdentifier("local-environments-close")
                if editing {
                    Button(L("保存…")) { prepareSave() }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || draft.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("local-environments-save")
                }
            }
        }
        .padding(16)
        .frame(width: 680, height: 510)
        .accessibilityIdentifier("local-environments-editor")
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .alert(confirmation?.action == .delete ? L("删除本机环境？") : L("保存本机环境？"),
               isPresented: $showConfirmation, presenting: confirmation) { request in
            Button(L("取消"), role: .cancel) { confirmation = nil }
            Button(L("确认"), role: request.action == .delete ? .destructive : nil) {
                confirmation = nil
                Task { await apply(request) }
            }
            .accessibilityIdentifier("local-environments-confirm")
        } message: { request in
            Text(L("环境「\(request.definition?.id ?? request.id ?? "")」\n\(target.path)"))
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(L("新增环境"), systemImage: "plus") {
                draft = LocalEnvironmentDraft()
                editing = true
                message = nil
            }
            .disabled(snapshot == nil)
            .accessibilityIdentifier("local-environments-add")
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    let definitions = snapshot?.definitions ?? []
                    ForEach(Array(definitions.enumerated()), id: \.offset) { _, definition in
                        Button {
                            draft = LocalEnvironmentDraft(definition)
                            editing = true
                            message = nil
                        } label: {
                            Text(definition.id)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(5)
                                .background(draft.originalId == definition.id
                                            ? Color.accentColor.opacity(0.15) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("local-environments-row-\(definition.id)")
                    }
                }
            }
        }
    }

    private var editor: some View {
        Form {
            TextField(L("环境 ID"), text: $draft.id)
                .accessibilityIdentifier("local-environments-id")
            TextField(L("描述"), text: $draft.description)
                .accessibilityIdentifier("local-environments-description")
            Picker(L("基底 Shell"), selection: $draft.base) {
                ForEach(bases, id: \.self) { base in
                    Text(base == "default" ? L("默认 Shell") : base).tag(base)
                }
            }
            .accessibilityIdentifier("local-environments-base")
            if draft.base == "wsl" {
                TextField(L("发行版"), text: $draft.distro)
                    .accessibilityIdentifier("local-environments-distro")
            }
            TextField(L("工作目录"), text: $draft.cwd, prompt: Text("/absolute/path"))
                .accessibilityIdentifier("local-environments-cwd")
            TextField(L("前置命令"), text: $draft.prelude)
                .accessibilityIdentifier("local-environments-prelude")
            Section(L("环境变量")) {
                ForEach($draft.variables) { $variable in
                    HStack {
                        TextField(L("名称"), text: $variable.name, prompt: Text("NAME"))
                            .accessibilityIdentifier("local-environments-variable-name")
                        SecureField(L("值"), text: $variable.value)
                            .accessibilityIdentifier("local-environments-variable-value")
                        Button(L("移除变量"), systemImage: "minus.circle") {
                            draft.variables.removeAll { $0.id == variable.id }
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("local-environments-variable-remove")
                    }
                }
                Button(L("添加环境变量"), systemImage: "plus") {
                    draft.variables.append(LocalEnvironmentVariable(name: "", value: ""))
                }
                .accessibilityIdentifier("local-environments-variable-add")
            }
        }
        .formStyle(.grouped)
    }

    private var bases: [String] {
        let inventory = workspace.localEnvironments.rows.filter(\.isBuiltin).map(\.base)
        return ["default"] + Set(inventory + [draft.base, "zsh", "bash", "sh", "pwsh"])
            .subtracting(["default", ""]).sorted()
    }

    private func confirm(_ request: LocalEnvironmentEditorRequest) {
        confirmation = request
        showConfirmation = true
    }

    private func prepareSave() {
        guard let snapshot else { return }
        do {
            let definition = try draft.definition()
            confirm(.init(action: .save, expectedRevision: snapshot.revision,
                          originalId: draft.originalId, definition: definition))
        } catch {
            message = error.localizedDescription
        }
    }

    private func refresh() async {
        await apply(.init(action: .snapshot))
    }

    private func apply(_ request: LocalEnvironmentEditorRequest) async {
        guard !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let result = try await workspace.editLocalEnvironment(request, target: target)
            snapshot = result
            let id = request.definition?.id ?? (request.action == .snapshot ? draft.originalId : nil)
            if let id, let definition = result.definitions.first(where: { $0.id == id }) {
                draft = LocalEnvironmentDraft(definition)
                editing = true
            } else {
                draft = LocalEnvironmentDraft()
                editing = false
            }
        } catch DaemonManagementIssue.unsupported {
            message = L("随包 CLI 不支持本机环境编辑。")
        } catch {
            message = error.localizedDescription
        }
    }
}
