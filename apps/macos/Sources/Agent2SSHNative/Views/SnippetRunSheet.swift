import SwiftUI

struct SnippetRunSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: SnippetRunModel
    @State private var confirmation: SnippetRunPlan?

    init(workspace: Workspace, snippet: Snippet) {
        _model = State(initialValue: SnippetRunModel(workspace: workspace, snippet: snippet))
    }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            Text(model.snippet.name).font(.title2.bold())
            if let service = model.service {
                Text(L("远程服务 · \(service)")).font(.caption).foregroundStyle(.secondary)
            }
            if !model.isCurrentService {
                Text(L("片段预览已失效，请重新核对目标、服务和参数。")).foregroundStyle(.orange)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.attempted.isEmpty {
                        targetSelection
                        if model.service == nil {
                            Toggle(L("强制（force）"), isOn: $model.force)
                                .help(L("默认关闭。不要用它绕过应有人工审批的策略；开启后仍受服务端校验与审计约束。"))
                                .disabled(!model.canEdit)
                        }
                        parameters.disabled(!model.canEdit)
                    }
                    if let plan = model.currentPlan { preview(plan) }
                    results
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = model.error { Text(error).font(.caption).foregroundStyle(.orange) }
            footer
        }
        .padding(20)
        .frame(width: 620, height: 570)
        .interactiveDismissDisabled(model.busy)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("snippet-run-sheet")
        .confirmationDialog(L("执行此片段？"), isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { plan in
            Button(L("确认执行")) {
                confirmation = nil
                Task { await model.submit(plan) }
            }
            .accessibilityIdentifier("snippet-run-confirm")
            Button(L("取消"), role: .cancel) { confirmation = nil }
        } message: { plan in
            Text(plan.routes.map { "\($0.host.name) · \($0.host.address)" }.joined(separator: "\n")
                 + "\n\n" + plan.command)
        }
    }

    private var targetSelection: some View {
        @Bindable var model = model
        return GroupBox(L("目标主机")) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("搜索主机"), text: $model.query)
                    .accessibilityIdentifier("snippet-run-search")
                HStack {
                    Picker(L("分组"), selection: $model.group) {
                        Text(L("全部")).tag(String?.none)
                        ForEach(model.groups, id: \.self) { group in
                            Text(model.groupName(group)).tag(Optional(group))
                        }
                    }
                    .accessibilityIdentifier("snippet-run-group")
                    Picker(L("标签"), selection: $model.tag) {
                        Text(L("全部")).tag(String?.none)
                        ForEach(model.tags, id: \.self) { tag in Text(tag).tag(Optional(tag)) }
                    }
                    .accessibilityIdentifier("snippet-run-tag")
                }
                HStack {
                    Text(L("已选 \(model.selected.count) 台主机")).font(.caption)
                    Spacer()
                    if model.canSelectMultiple {
                        Button(L("选择筛选结果")) { model.selectVisible() }
                            .accessibilityIdentifier("snippet-run-select-visible")
                        Button(L("清除选择")) { model.selected.removeAll() }
                            .accessibilityIdentifier("snippet-run-clear-selection")
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(model.visibleHosts) { host in
                            Toggle(isOn: Binding(get: { model.isSelected(host.name) },
                                                 set: { model.setSelected($0, alias: host.name) })) {
                                HStack {
                                    Text(host.name)
                                    Text(host.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            .disabled(model.workspace.sharedHostRoute(host.name) == nil)
                            .accessibilityIdentifier("snippet-run-host-\(host.name)")
                        }
                    }
                    .padding(4)
                }
                .frame(height: 112)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("snippet-run-host")
                if !model.canSelectMultiple {
                    Text(L("当前服务支持单主机执行。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
        .disabled(!model.canEdit)
    }

    private var parameters: some View {
        ForEach(Array((model.snippet.params ?? []).enumerated()), id: \.offset) { _, param in
            TextField(param.name + (param.required ? " *" : ""), text: Binding(
                get: { model.params[param.name] ?? "" }, set: { model.params[param.name] = $0 }))
                .help(param.description ?? "")
                .accessibilityIdentifier("snippet-run-param-\(param.name)")
        }
    }

    private func preview(_ plan: SnippetRunPlan) -> some View {
        GroupBox(L("逐主机预览")) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(plan.routes, id: \.host.name) { route in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(route.host.name) · \(route.host.address)").fontWeight(.medium)
                        if route.profiles.count > 1 {
                            Text(route.profiles.dropFirst().map(\.name).joined(separator: " → "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(plan.command).font(.caption.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("snippet-run-command-\(route.host.name)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("snippet-run-resolved-command")
    }

    private var results: some View {
        ForEach(model.attempted, id: \.host.name) { route in
            if let outcome = model.outcomes[route.host.name] {
                GroupBox("\(route.host.name) · \(route.host.address)") {
                    VStack(alignment: .leading, spacing: 4) {
                        switch outcome {
                        case .received(let row):
                            if let result = row.result {
                                Text(L("退出码 \(result.exitCode.map(String.init) ?? "?")"))
                                if !result.stdout.isEmpty {
                                    Text(result.stdout).font(.caption.monospaced()).textSelection(.enabled)
                                }
                                if !result.stderr.isEmpty {
                                    Text(result.stderr).font(.caption.monospaced()).textSelection(.enabled)
                                        .foregroundStyle(.orange)
                                }
                                if result.isTruncated { Text(L("输出已截断")).font(.caption).foregroundStyle(.orange) }
                            }
                            if let error = row.error { Text(error).foregroundStyle(.orange) }
                            if let evidence = row.errorDetails {
                                ExecutionFailureEvidenceView(evidence: evidence)
                            }
                            if outcome.retryable {
                                Toggle(L("选择重试"), isOn: Binding(
                                    get: { model.retrySelection.contains(route.host.name) },
                                    set: { selected in
                                        if selected { model.retrySelection.insert(route.host.name) }
                                        else { model.retrySelection.remove(route.host.name) }
                                    }
                                ))
                                .disabled(model.busy)
                                .accessibilityIdentifier("snippet-run-retry-\(route.host.name)")
                            }
                            if row.isFailure && !outcome.retryable {
                                Text(L("执行状态待确认，请先核对目标主机。")).foregroundStyle(.orange)
                            }
                        case .unconfirmed(let detail):
                            Text(L("执行状态待确认，请先核对目标主机。")).foregroundStyle(.orange)
                            Text(detail).font(.caption)
                        case .refused(let detail):
                            Text(detail).foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("snippet-run-result-\(route.host.name)")
            }
        }
    }

    private var footer: some View {
        HStack {
            if model.busy {
                ProgressView().controlSize(.small)
                Text(L("等待服务确认…")).font(.caption).foregroundStyle(.secondary)
            }
            RemoteApprovalLink(workspace: model.workspace)
            Spacer()
            Button(L("关闭")) { dismiss() }.disabled(model.busy)
            if model.attempted.isEmpty {
                Button(L("预览")) { Task { await model.preview() } }
                    .disabled(!model.canPreview)
                    .accessibilityIdentifier("snippet-run-preview")
            } else if !model.retryable.isEmpty {
                Button(L("预览重试失败项")) { Task { await model.preview() } }
                    .disabled(!model.canPreview)
                    .accessibilityIdentifier("snippet-run-retry")
            }
            Button(model.attempted.isEmpty ? L("执行") : L("确认重试…")) { confirmation = model.currentPlan }
                .accessibilityIdentifier("snippet-run-submit")
                .buttonStyle(.borderedProminent)
                .disabled(model.busy || model.currentPlan == nil)
        }
    }
}
