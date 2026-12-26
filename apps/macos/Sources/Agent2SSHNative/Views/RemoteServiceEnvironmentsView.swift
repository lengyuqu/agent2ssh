import SwiftUI

struct RemoteServiceEnvironmentsView: View {
    let workspace: Workspace
    @State private var editorTarget: RemoteServiceManagementTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(L("管理自定义环境…"), systemImage: "slider.horizontal.3") {
                editorTarget = workspace.remoteServiceManagementTarget
            }
            .accessibilityIdentifier("remote-service-environments-open")
            .disabled(workspace.remoteServiceManagementTarget == nil)
            Text(L("环境定义位于所选服务的 environments.toml。"))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .sheet(isPresented: Binding(get: { editorTarget != nil }, set: { if !$0 { editorTarget = nil } })) {
            if let editorTarget { RemoteServiceEnvironmentEditor(workspace: workspace, target: editorTarget) }
        }
    }
}

private struct RemoteServiceEnvironmentEditor: View {
    struct Variable: Identifiable {
        let id = UUID()
        var name: String
        var value = ""
        var retain: Bool
        let existing: Bool
    }

    struct Draft {
        let original: RemoteServiceEnvironmentSnapshot.Row?
        var id: String
        var description: String
        var base: String
        var distro: String
        var cwd: String
        var retainPrelude: Bool
        var prelude = ""
        var variables: [Variable]

        init(_ row: RemoteServiceEnvironmentSnapshot.Row? = nil) {
            original = row
            id = row?.id ?? ""
            description = row?.description ?? ""
            base = row?.base ?? ""
            distro = row?.distro ?? ""
            cwd = row?.cwd ?? ""
            retainPrelude = row?.hasPrelude == true
            variables = row?.envNames.map { Variable(name: $0, retain: true, existing: true) } ?? []
        }

        func save(revision: String) throws -> RemoteServiceEnvironmentEdit {
            var seen = Set<String>()
            var replacements: [String: String] = [:]
            var retained: [String] = []
            for variable in variables {
                guard let name = cleaned(variable.name) else { throw LocalEnvironmentEditorError.unnamedVariable }
                guard seen.insert(name).inserted else { throw LocalEnvironmentEditorError.duplicateVariable(name) }
                if variable.retain { retained.append(name) }
                else { replacements[name] = variable.value }
            }
            let definition = LocalEnvironmentDefinition(id: cleaned(id) ?? "", description: cleaned(description),
                base: cleaned(base), distro: cleaned(distro), cwd: cleaned(cwd),
                prelude: retainPrelude ? nil : cleaned(prelude), env: replacements)
            let request = LocalEnvironmentEditorRequest(action: .save, expectedRevision: revision,
                                                        originalId: original?.id, definition: definition)
            return RemoteServiceEnvironmentEdit(request: request, retainEnv: retained, retainPrelude: retainPrelude)
        }

        private func cleaned(_ text: String) -> String? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
    }

    struct Plan: Identifiable {
        let id = UUID()
        let edit: RemoteServiceEnvironmentEdit
        var name: String { edit.request.id ?? edit.request.definition?.id ?? "" }
        var deleting: Bool { edit.request.action == .delete }
    }

    let workspace: Workspace
    let target: RemoteServiceManagementTarget
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: RemoteServiceEnvironmentSnapshot?
    @State private var draft = Draft()
    @State private var editing = false
    @State private var busy = false
    @State private var invalidated = false
    @State private var message: String?
    @State private var plan: Plan?

    private var current: Bool { workspace.remoteServiceManagementTarget == target }
    private var canEdit: Bool { target.trusted && current && !busy && !invalidated }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("自定义执行环境 · \(target.service)")).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(L("刷新"), systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .disabled(busy || !current)
                    .accessibilityIdentifier("remote-service-environments-refresh")
            }
            if !target.trusted {
                Text(L("在服务设备上编辑，或使用 HTTPS 或回环连接。"))
                    .foregroundStyle(.secondary)
            }
            if let message {
                Text(message).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("remote-service-environments-status")
            }
            if snapshot?.diagnostic != nil {
                Text(L("服务无法加载环境文件。请在服务设备上检查配置。"))
                    .foregroundStyle(.orange)
            }
            Divider()
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading) {
                    Button(L("新增"), systemImage: "plus") { draft = Draft(); editing = true }
                        .disabled(!canEdit || snapshot == nil)
                        .accessibilityIdentifier("remote-service-environments-new")
                    List(snapshot?.definitions ?? []) { row in
                        Button(row.id) { draft = Draft(row); editing = true }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("remote-service-environments-row-\(row.id)")
                    }
                }
                .frame(width: 155)
                .disabled(busy)
                Divider()
                if editing { form } else {
                    ContentUnavailableView(L("选择或新增环境"), systemImage: "terminal")
                }
            }
            Divider()
            HStack {
                if let original = draft.original, editing, let snapshot {
                    Button(L("删除…"), role: .destructive) {
                        let edit = RemoteServiceEnvironmentEdit(request: .init(action: .delete,
                            expectedRevision: snapshot.revision, id: original.id))
                        Task { await preview(edit) }
                    }
                    .disabled(!canEdit)
                    .accessibilityIdentifier("remote-service-environments-delete")
                }
                Spacer()
                Button(L("关闭")) { dismiss() }.disabled(busy)
                if editing {
                    Button(L("预览保存…")) { prepare() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canEdit || draft.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("remote-service-environments-preview")
                }
            }
        }
        .padding(16).frame(width: 720, height: 545)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-service-environments-editor")
        .interactiveDismissDisabled(busy)
        .task { await refresh() }
        .sheet(item: $plan) { review in
            VStack(alignment: .leading, spacing: 12) {
                Text(review.deleting ? L("删除服务环境？") : L("保存服务环境？")).font(.headline)
                LabeledContent(L("服务"), value: target.service)
                LabeledContent(L("环境"), value: review.name)
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { plan = nil }
                    Button(L("确认"), role: review.deleting ? .destructive : nil) {
                        plan = nil
                        Task { await apply(review.edit) }
                    }
                    .disabled(!canEdit)
                    .accessibilityIdentifier("remote-service-environments-confirm")
                }
            }
            .padding(16).frame(width: 390)
        }
    }

    private var form: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("环境 ID"), text: $draft.id)
                    .accessibilityIdentifier("remote-service-environments-id")
                TextField(L("描述"), text: $draft.description)
                TextField(L("基础 Shell"), text: $draft.base, prompt: Text("default"))
                TextField(L("WSL 发行版"), text: $draft.distro)
                TextField(L("工作目录"), text: $draft.cwd)
                if draft.original?.hasPrelude == true {
                    Toggle(L("保留现有启动命令"), isOn: $draft.retainPrelude)
                }
                if !draft.retainPrelude { SecureField(L("启动命令"), text: $draft.prelude) }
                Divider()
                Text(L("环境变量")).font(.subheadline.bold())
                ForEach($draft.variables) { $variable in
                    HStack {
                        TextField(L("变量名"), text: $variable.name).disabled(variable.existing)
                        if variable.existing { Toggle(L("保留值"), isOn: $variable.retain) }
                        if !variable.retain { SecureField(L("值"), text: $variable.value) }
                        Button(L("移除"), systemImage: "minus.circle") {
                            let id = variable.id
                            draft.variables.removeAll { $0.id == id }
                        }.labelStyle(.iconOnly)
                    }
                }
                Button(L("添加变量"), systemImage: "plus") {
                    draft.variables.append(Variable(name: "", retain: false, existing: false))
                }
            }
            .padding(.vertical, 2)
        }
        .disabled(!canEdit)
    }

    private func prepare() {
        guard let snapshot else { return }
        do {
            let edit = try draft.save(revision: snapshot.revision)
            Task { await preview(edit) }
        } catch { message = error.localizedDescription }
    }

    private func refresh() async {
        await perform {
            let fresh = try await workspace.remoteEnvironmentSnapshot(target)
            adopt(fresh, select: draft.original?.id)
        }
    }

    private func preview(_ edit: RemoteServiceEnvironmentEdit) async {
        await perform {
            _ = try await workspace.remoteEnvironmentEdit(edit, preview: true, target: target)
            plan = Plan(edit: edit)
        }
    }

    private func apply(_ edit: RemoteServiceEnvironmentEdit) async {
        await perform {
            let fresh = try await workspace.remoteEnvironmentEdit(edit, preview: false, target: target)
            adopt(fresh, select: edit.request.definition?.id)
            message = L("服务环境已更新。")
        }
    }

    private func adopt(_ fresh: RemoteServiceEnvironmentSnapshot, select id: String?) {
        snapshot = fresh
        let row = fresh.definitions.first { $0.id == id }
        draft = Draft(row)
        editing = row != nil
        invalidated = false
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard current, !busy else { return }
        busy = true
        message = nil
        defer { busy = false }
        do { try await operation() }
        catch {
            let daemonError = error as? DaemonError
            invalidated = invalidated || daemonError?.status == 409 || daemonError?.kind == .resultUnknown
            message = error.localizedDescription
        }
    }
}
