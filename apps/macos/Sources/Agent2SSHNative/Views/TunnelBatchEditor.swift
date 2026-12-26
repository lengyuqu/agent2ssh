import SwiftUI

struct TunnelBatchEditor: View {
    let workspace: Workspace
    @Bindable var model: TunnelBatch
    let finish: () -> Void
    let startNew: () -> Void

    private var store: TunnelStore { workspace.tunnels }
    private var hosts: Set<String> { Set(workspace.hosts.map(\.name)) }
    private var listeningPorts: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: store.tunnels.compactMap { tunnel in
            tunnel.listeningPort.map { (tunnel.id, $0) }
        })
    }
    private var routeIsCurrent: Bool {
        workspace.available && workspace.hostRevision == model.revision
            && workspace.remoteServiceName == model.service && hosts.contains(model.host)
            && model.plan.allSatisfy { $0.via.map(hosts.contains) ?? true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("批量创建隧道")).font(.headline)
            if let service = model.service {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
            }
            if model.stage == .editing {
                Picker(L("主机"), selection: Binding(get: { model.host }, set: model.chooseHost)) {
                    ForEach(workspace.hosts) { Text($0.name).tag($0.name) }
                }
                .accessibilityIdentifier("tunnel-batch-host")
            } else {
                Text(L("主机：\(model.host)")).font(.subheadline)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if model.stage == .editing { draftRows }
                    else { readback }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(2)
            }
            .frame(minHeight: 175, idealHeight: 330, maxHeight: 430)

            if let error = model.error {
                Text(error).foregroundStyle(.orange).accessibilityIdentifier("tunnel-batch-error")
            } else if !routeIsCurrent && model.stage != .finished {
                Text(L("服务或主机已变化。请重新打开批量编辑器。"))
                    .foregroundStyle(.orange).accessibilityIdentifier("tunnel-batch-error")
            }

            buttons
        }
        .padding(18)
        .frame(width: 600)
        .interactiveDismissDisabled(model.running)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tunnel-batch-editor")
    }

    private var draftRows: some View {
        ForEach($model.drafts) { $draft in
            let index = model.drafts.firstIndex(where: { $0.id == draft.id }) ?? 0
            let prefix = "tunnel-batch-row-\(index)"
            GroupBox {
                HStack {
                    Picker(L("方向"), selection: $draft.direction) {
                        ForEach(ForwardRule.Direction.allCases, id: \.self) { item in
                            Text(L("\(item.title)（\(item.flag)）")).tag(item)
                        }
                    }
                    .accessibilityIdentifier("\(prefix)-direction")
                    Spacer()
                    Button(L("移除规则"), systemImage: "minus.circle") { model.drafts.removeAll { $0.id == draft.id } }
                        .labelStyle(.iconOnly)
                        .disabled(model.drafts.count == 1)
                        .accessibilityIdentifier("\(prefix)-remove")
                }
                HStack {
                    TextField(L("绑定端口"), text: $draft.bindPort, prompt: Text(L("0 = 自动分配")))
                        .frame(width: 150)
                        .accessibilityIdentifier("\(prefix)-bind-port")
                    TextField(L("目标"), text: $draft.targetHost)
                        .accessibilityIdentifier("\(prefix)-target-host")
                    TextField(L("端口"), text: $draft.targetPort)
                        .frame(width: 95)
                        .accessibilityIdentifier("\(prefix)-target-port")
                }
                .textFieldStyle(.roundedBorder)
                Picker(L("跳板"), selection: $draft.via) {
                    Text(L("使用主机设置")).tag("")
                    ForEach(workspace.hosts.filter { $0.name != model.host }) { Text($0.name).tag($0.name) }
                }
                .accessibilityIdentifier("\(prefix)-via")
                if let issue = validation(draft) {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("\(prefix)-validation")
                }
            } label: {
                Text(L("规则 \(index + 1)"))
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(prefix)
        }
    }

    private var readback: some View {
        ForEach(Array(model.drafts.enumerated()), id: \.element.id) { index, draft in
            VStack(alignment: .leading, spacing: 4) {
                Text(L("规则 \(index + 1)")).font(.subheadline.weight(.medium))
                Text(model.plan.first { $0.id == draft.id }?.summary ?? summary(of: draft))
                    .font(.system(.callout, design: .monospaced))
                if let result = model.results[draft.id] {
                    receipt(result)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("tunnel-batch-row-\(index)-result")
                } else if model.plan.contains(where: { $0.id == draft.id }) {
                    Text(L("等待发送")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tunnel-batch-row-\(index)")
        }
    }

    @ViewBuilder private func receipt(_ result: TunnelBatch.Result) -> some View {
        switch result {
        case .creating:
            Text(L("正在创建")).foregroundStyle(.secondary)
        case .created(let rule):
            Label(L("已创建"), systemImage: "checkmark.circle").foregroundStyle(.green)
            if let tunnel = store.tunnels.first(where: { $0.id == rule.id }) {
                Text(tunnel.bindingSummary).font(.caption)
            }
            Text(rule.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
        case .unknown(let reason, let matches):
            Label(L("结果待确认。请在隧道列表中核对。"), systemImage: "questionmark.circle").foregroundStyle(.orange)
            Text(reason).font(.caption)
            ForEach(matches, id: \.self) { id in
                Text(L("可能匹配的规则：\(id.uuidString)")).font(.caption.monospaced()).textSelection(.enabled)
            }
        case .unsent:
            Text(L("未发送")).foregroundStyle(.secondary)
        }
    }

    private var buttons: some View {
        HStack {
            if model.running, workspace.remoteServiceName == model.service, model.service != nil {
                RemoteApprovalLink(workspace: workspace)
            }
            if model.stage == .editing {
                Button(L("添加规则"), systemImage: "plus") {
                    model.drafts.append(TunnelEditorDraft(host: model.host))
                }
                .accessibilityIdentifier("tunnel-batch-add-row")
            }
            Spacer()
            switch model.stage {
            case .editing:
                Button(L("取消"), role: .cancel, action: finish)
                    .accessibilityIdentifier("tunnel-batch-cancel")
                Button(L("预览规则")) {
                    model.review(hosts: hosts, existing: store.rules, listeningPorts: listeningPorts)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!routeIsCurrent || model.drafts.isEmpty || model.drafts.contains { validation($0) != nil })
                .accessibilityIdentifier("tunnel-batch-preview")
            case .reviewing:
                Button(L("返回"), role: .cancel) { model.back() }
                    .accessibilityIdentifier("tunnel-batch-cancel")
                Button(L("确认创建 \(model.plan.count) 条规则")) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!routeIsCurrent)
                    .accessibilityIdentifier("tunnel-batch-confirm")
            case .running:
                ProgressView().controlSize(.small)
                Button(model.cancelRequested ? L("正在等待当前规则") : L("停止发送剩余规则")) { model.cancel() }
                    .disabled(model.cancelRequested)
                    .accessibilityIdentifier("tunnel-batch-cancel")
            case .finished:
                Button(L("新建一批"), action: startNew)
                    .disabled(!workspace.available || workspace.hosts.isEmpty)
                    .accessibilityIdentifier("tunnel-batch-new")
                if model.retryable {
                    Button(L("重试明确失败的规则")) { model.reviewRetry() }
                        .disabled(!routeIsCurrent)
                        .accessibilityIdentifier("tunnel-batch-retry")
                }
                Button(L("完成"), action: finish)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("tunnel-batch-done")
            }
        }
    }

    private func validation(_ draft: TunnelEditorDraft) -> String? {
        model.validation(of: draft, hosts: hosts, existing: store.rules, listeningPorts: listeningPorts)
    }

    private func summary(of draft: TunnelEditorDraft) -> String {
        var draft = draft
        draft.host = model.host
        guard let request = draft.request else { return "" }
        return TunnelBatch.Rule(id: draft.id, request: request, via: draft.via.isEmpty ? nil : draft.via).summary
    }

    private func submit() {
        Task {
            await model.submit(isCurrent: { routeIsCurrent },
                existing: { try await store.rulesForBatch(revision: model.revision) },
                create: { try await store.createForBatch($0.request, via: $0.via, revision: model.revision) })
            if routeIsCurrent { store.reload() }
        }
    }
}
