import SwiftUI

/// The tunnel form. One sheet for create, edit and copy, because the fields and
/// the checks are identical; only the title and the destructive warning differ.
struct TunnelEditor: View {
    let workspace: Workspace
    let draft: TunnelEditorDraft
    let done: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var host: String
    @State private var direction: ForwardRule.Direction
    @State private var bindPort: String
    @State private var targetHost: String
    @State private var targetPort: String
    @State private var via: String
    @State private var error: String?
    @State private var confirmingEdit = false

    init(workspace: Workspace, draft: TunnelEditorDraft, done: @escaping () -> Void) {
        self.workspace = workspace
        self.draft = draft
        self.done = done
        _host = State(initialValue: draft.host)
        _direction = State(initialValue: draft.direction)
        _bindPort = State(initialValue: draft.bindPort)
        _targetHost = State(initialValue: draft.targetHost)
        _targetPort = State(initialValue: draft.targetPort)
        _via = State(initialValue: draft.via)
    }

    private var store: TunnelStore { workspace.tunnels }
    private var request: ForwardAddRequest? {
        let binding = bindPort.trimmingCharacters(in: .whitespaces)
        guard let target = Int(targetPort.trimmingCharacters(in: .whitespaces)) else { return nil }
        let port = binding.isEmpty ? 0 : Int(binding)
        guard let port else { return nil }
        return ForwardAddRequest(host: host, direction: direction, bindPort: port,
                                 targetHost: targetHost.trimmingCharacters(in: .whitespaces),
                                 targetPort: target)
    }

    private var conflict: ForwardRule? {
        guard let request else { return nil }
        return TunnelDraft.portConflict(request, against: store.rules, ignoring: draft.replacing)
    }

    /// What the edit will do to the live tunnel, in the terms the sequence
    /// actually uses. A same-port edit still interrupts connections — the
    /// listener has to be released — but the rule itself is kept, so a failure
    /// leaves something to go back to.
    private var editWarning: String? {
        guard draft.isEditing, let request, let old = store.rules.first(where: { $0.id == draft.replacing })
        else { return nil }
        if old.bindPort == request.bindPort, old.direction == request.direction {
            return L("新规则需要原规则正在使用的端口，因此会先停止旧规则再创建。现有连接会中断；新规则建立失败时会重新启动旧规则。")
        }
        return L("新规则会先建立并确认在监听，然后才移除旧规则。旧规则监听的端口随后释放。")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
            }
            fields
            if let conflict {
                Label(L("\(conflict.host) 已有一条\(conflict.direction.short)规则占用端口 \(conflict.bindPort)。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("tunnel-conflict")
            }
            if let editWarning {
                Label(editWarning, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("tunnel-edit-warning")
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("tunnel-error")
            }
            Text(L("绑定端口填 0 表示由服务分配，实际端口显示在隧道列表里。跳板只对这条隧道生效。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if workspace.remoteServiceName != nil { RemoteApprovalLink(workspace: workspace) }
                Spacer()
                Button(L("取消"), role: .cancel) { dismiss() }
                    .accessibilityIdentifier("tunnel-cancel")
                Button(draft.isEditing ? L("替换") : L("创建")) { attemptSave() }
                    .buttonStyle(.borderedProminent)
                    // The condition reads the fields directly rather than
                    // through a helper: a helper called from `disabled` is not
                    // re-evaluated when `@State` changes on every macOS version.
                    // `store.editing` is what stops a second click from starting
                    // a second sequence.
                    .disabled(!isReady || store.creating || store.editing)
                    .accessibilityIdentifier(draft.isEditing ? "tunnel-save-edit" : "tunnel-create")
            }
        }
        .padding(18)
        .frame(width: 460)
        .confirmationDialog(L("替换这条隧道？"), isPresented: $confirmingEdit) {
            Button(L("替换"), role: .destructive) { save() }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("会先建立并确认新规则，再移除旧规则。若新规则需要旧规则正在使用的端口，旧规则会先停止；新规则失败时旧规则会被重新启动。"))
        }
    }

    private var title: String {
        if draft.isEditing { return L("编辑隧道") }
        return L("新建隧道")
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(L("主机")).font(.caption.weight(.medium)).frame(width: 66, alignment: .leading)
                Picker("", selection: $host) {
                    if host.isEmpty { Text(L("请选择主机")).tag("") }
                    ForEach(workspace.hosts) { item in
                        Text(item.name).tag(item.name)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("tunnel-host")
            }
            HStack(spacing: 10) {
                Text(L("方向")).font(.caption.weight(.medium)).frame(width: 66, alignment: .leading)
                Picker("", selection: $direction) {
                    ForEach(ForwardRule.Direction.allCases, id: \.self) { item in
                        Text(L("\(item.title)（\(item.flag)）")).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("tunnel-direction")
            }
            Text(direction.summary)
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.leading, 76)
            HStack(spacing: 10) {
                Text(L("绑定端口")).font(.caption.weight(.medium)).frame(width: 66, alignment: .leading)
                TextField(L("0 = 自动分配"), text: $bindPort)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 130)
                    .accessibilityIdentifier("tunnel-bind-port")
                if bindPort.trimmingCharacters(in: .whitespaces) == "0" || bindPort.isEmpty {
                    Text(L("自动分配")).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Text(L("目标")).font(.caption.weight(.medium)).frame(width: 66, alignment: .leading)
                TextField(direction == .local ? L("远端目标主机") :
                          workspace.remoteServiceName == nil ? L("本机目标主机") : L("服务侧目标主机"),
                          text: $targetHost)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .accessibilityIdentifier("tunnel-target-host")
                Text(":").foregroundStyle(.secondary)
                TextField(L("端口"), text: $targetPort)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 78)
                    .accessibilityIdentifier("tunnel-target-port")
            }
            HStack(spacing: 10) {
                Text(L("跳板")).font(.caption.weight(.medium)).frame(width: 66, alignment: .leading)
                Picker("", selection: $via) {
                    Text(L("不使用")).tag("")
                    ForEach(workspace.hosts.filter { $0.name != host }) { item in
                        Text(item.name).tag(item.name)
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("tunnel-via")
            }
        }
    }

    /// Client-side checks that mirror the daemon's, so the form can disable the
    /// button and name the field instead of round-tripping a 400.
    /// Whether the form can be submitted, derived from the bound fields so the
    /// button tracks every keystroke.
    private var isReady: Bool {
        guard let request else { return false }
        return TunnelDraft.validate(request) == nil
    }

    private func validate() -> String? {
        guard let request else { return L("请填写有效的目标端口。") }
        return TunnelDraft.validate(request)
    }

    private func attemptSave() {
        guard let invalid = validate() else {
            if draft.isEditing { confirmingEdit = true } else { save() }
            return
        }
        error = invalid
    }

    private func save() {
        guard let request else {
            error = L("请填写有效的目标端口。")
            return
        }
        error = nil
        let chosenVia = via.isEmpty ? nil : via
        if let replacing = draft.replacing {
            store.replace(replacing, with: request, via: chosenVia) { result in
                switch result {
                case let .success(report):
                    // The report is the outcome, not the call: a failed edit
                    // still has a real state to show, so the sheet only closes
                    // when the replacement is confirmed. Otherwise the user is
                    // left looking at what actually happened and what to do.
                    if report.succeeded {
                        dismiss()
                        done()
                    } else {
                        error = report.detail
                    }
                case let .failure(failure):
                    // Nothing was sent: no daemon, bad input, an edit already
                    // running. The form stays open with the fields intact.
                    error = failure.localizedDescription
                }
            }
            return
        }
        let finish: @MainActor (Result<ForwardRule, any Error>) -> Void = { result in
            switch result {
            case .success:
                dismiss()
                done()
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
        store.create(request, via: chosenVia, completion: finish)
    }
}
