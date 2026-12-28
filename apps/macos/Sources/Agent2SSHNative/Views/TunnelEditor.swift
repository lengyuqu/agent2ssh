import SwiftUI

struct TunnelPortFields {
    let binding: PortFieldValue
    let target: PortFieldValue

    init(bind: String, target: String) {
        binding = PortFieldValue(bind.trimmingCharacters(in: .whitespaces),
                                 range: TunnelDraft.automaticPort...TunnelDraft.portRange.upperBound)
        self.target = PortFieldValue(target.trimmingCharacters(in: .whitespaces), range: TunnelDraft.portRange)
    }

    var bindingPort: Int? { binding == .empty ? TunnelDraft.automaticPort : binding.number }
}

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
    private var ports: TunnelPortFields { TunnelPortFields(bind: bindPort, target: targetPort) }

    private var bindingPortError: String? {
        switch ports.binding {
        case .empty, .valid: nil
        case .invalidCharacters: L("绑定端口只能包含数字（0–9）。请输入 0–65535。")
        case .outOfRange: L("绑定端口需在 0–65535 之间。0 表示自动分配。")
        }
    }

    private var targetPortError: String? {
        switch ports.target {
        case .empty: L("请输入目标端口（1–65535）。")
        case .invalidCharacters: L("目标端口只能包含数字（0–9）。请输入 1–65535。")
        case .outOfRange: L("目标端口需在 1–65535 之间。")
        case .valid: nil
        }
    }

    private var request: ForwardAddRequest? {
        let ports = ports
        guard let port = ports.bindingPort, let target = ports.target.number else { return nil }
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
                    .disabled(validationError != nil || store.creating || store.editing)
                    .help(validationError ?? "")
                    .accessibilityHint(validationError ?? "")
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
                    .help(bindingPortError ?? L("绑定端口可留空或填 0，由服务自动分配。"))
                    .accessibilityHint(bindingPortError ?? L("绑定端口可留空或填 0，由服务自动分配。"))
                    .accessibilityIdentifier("tunnel-bind-port")
                if ports.binding == .empty {
                    Text(L("留空时自动分配端口")).font(.caption2).foregroundStyle(.secondary)
                } else if ports.binding.number == TunnelDraft.automaticPort {
                    Text(L("自动分配")).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let bindingPortError {
                Text(bindingPortError).font(.caption).foregroundStyle(.red)
                    .padding(.leading, 76)
                    .accessibilityIdentifier("tunnel-bind-port-error")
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
                TextField(L("目标端口"), text: $targetPort, prompt: Text(L("端口")))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 78)
                    .help(targetPortError ?? L("目标端口需在 1–65535 之间。"))
                    .accessibilityHint(targetPortError ?? L("目标端口需在 1–65535 之间。"))
                    .accessibilityIdentifier("tunnel-target-port")
            }
            if let targetPortError {
                Text(targetPortError).font(.caption).foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.leading, 76)
                    .accessibilityIdentifier("tunnel-target-port-error")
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

    private var validationError: String? {
        if let portError = bindingPortError ?? targetPortError { return portError }
        return request.flatMap(TunnelDraft.validate)
    }

    private func attemptSave() {
        guard let invalid = validationError else {
            if draft.isEditing { confirmingEdit = true } else { save() }
            return
        }
        error = invalid
    }

    private func save() {
        guard let request, validationError == nil else {
            error = validationError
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
