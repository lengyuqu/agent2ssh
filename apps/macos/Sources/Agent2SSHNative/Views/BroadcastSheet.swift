import SwiftUI

/// The one broadcast sheet, opened from the terminal toolbar's "…" menu and from
/// the system menu. Modal by design: this is a multi-target, irreversible action.
///
/// It deliberately does **not** replace the current input target, does not send
/// anything to the local terminal, and does not stay in the way while a run
/// waits for approval. Confirming a preview freezes the command and target set,
/// hides the sheet, and hands the run to the model so the main window's
/// approval sidebar remains reachable; a compact status banner re-opens the
/// sheet to show progress and the per-target result. Closing the sheet never
/// cancels an in-flight run and never sends a second request.
struct BroadcastSheet: View {
    let workspace: Workspace
    @Bindable var model: BroadcastModel
    @State private var confirming = false
    @State private var confirmationSnapshot: BroadcastPreviewSnapshot?

    private var editable: Bool {
        model.phase == .selecting || model.phase == .previewed || model.phase == .previewing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            targetsSection
            Divider()
            commandSection
            if let validation = model.validation ?? model.currentValidation() {
                Label(validation.text, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("broadcast-validation")
            }
            Divider()
            previewSection
            footer
        }
        .padding(16)
        .frame(minWidth: 620, minHeight: 520)
        .onChange(of: workspace.broadcastCandidates(), initial: true) { _, live in
            // Closing a pane, a reconnect with a new terminal_id, a newly
            // opened pane or a daemon instance change reaches the model
            // immediately, not only after the next submit attempt.
            model.syncLive(candidates: live, revision: workspace.hostRevision)
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("广播到已连接终端")).font(.title3.bold())
                if let service = workspace.remoteServiceName {
                    Text(L("远程服务 · \(service)")).font(.caption.weight(.semibold))
                }
                Text(L("向选中的终端各发送一条命令。服务会在末尾追加一次回车，命令可能立即执行。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Text(L("已选 \(model.selected.count) / \(model.candidates.count)"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("broadcast-count")
        }
    }

    @ViewBuilder private var targetsSection: some View {
        if model.candidates.isEmpty {
            Text(L("当前没有已连接的终端。先打开至少两个终端再广播。"))
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("broadcast-no-targets")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("目标")).font(.caption.weight(.semibold))
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.candidates) { candidate in
                            candidateRow(candidate)
                        }
                    }
                }
                .frame(maxHeight: 150)
                .accessibilityIdentifier("broadcast-targets")
                HStack(spacing: 8) {
                    Button(L("全选")) { model.selected = model.liveIDs }
                        .buttonStyle(.link).font(.caption)
                        .disabled(!editable)
                    Button(L("全不选")) { model.selected = [] }
                        .buttonStyle(.link).font(.caption)
                        .disabled(!editable)
                    if model.selected.count < 2 {
                        Text(L("至少需要 2 个终端")).font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func candidateRow(_ candidate: BroadcastCandidate) -> some View {
        Toggle(isOn: Binding(
            get: { model.selected.contains(candidate.terminalId) },
            set: { on in
                if on { model.selected.insert(candidate.terminalId) }
                else { model.selected.remove(candidate.terminalId) }
            })) {
            HStack(spacing: 6) {
                Text(candidate.label).font(.callout)
                Text(candidate.host).font(.caption).foregroundStyle(.secondary)
                Text(candidate.address)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                Text(String(candidate.terminalId.prefix(8)))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!editable)
        .accessibilityIdentifier("broadcast-target-\(candidate.terminalId)")
    }

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("命令（单行）")).font(.caption.weight(.semibold))
            TextField(L("例如 uptime"), text: $model.command)
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .onChange(of: model.command) { _, _ in
                    // Editing also invalidates from the model's own didSet;
                    // this keeps the UI path explicit for the preview state.
                    model.invalidatePreview()
                }
                .disabled(!editable)
                .accessibilityIdentifier("broadcast-command")
            Text(L("不接受换行、制表符和控制字符；不会自动修剪命令。"))
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var previewSection: some View {
        if model.phase == .submitting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(L("正在提交广播…等待本地服务授权或审批。关闭本面板不会取消任务，可在主窗口审批侧栏处理审批请求。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("broadcast-submitting")
        } else if model.phase == .previewing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(L("正在预览…")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("broadcast-previewing")
        } else if let error = model.previewError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .textSelection(.enabled)
                .accessibilityIdentifier("broadcast-preview-error")
        } else if let preview = model.preview {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(L("预览")).font(.caption.weight(.semibold))
                    if !model.previewIsCurrent {
                        Text(L("已过期")).font(.caption2).foregroundStyle(.orange)
                            .accessibilityIdentifier("broadcast-preview-stale")
                    }
                    Spacer()
                    Text(String(preview.broadcastId.prefix(8)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                ForEach(preview.targets) { verdict in
                    verdictRow(verdict, ran: false)
                }
                if let status = model.previewStatusText {
                    Text(status)
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("broadcast-preview-status")
                }
                Text(L("预览只说明「目前还没有拒绝」，不代表一定成功；限流等拒绝只会在正式提交时出现。"))
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("broadcast-preview")
        }
        if let result = model.result {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.summary).font(.caption.weight(.semibold))
                    .accessibilityIdentifier("broadcast-summary")
                ForEach(result.targets) { verdict in
                    verdictRow(verdict, ran: true)
                }
                Text(L("「已入队」只代表本地服务已把命令写入该终端队列，不代表远端命令已经执行成功。"))
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("broadcast-caveat")
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("broadcast-result")
        }
        if model.phase == .finished && model.replyLost {
            Label(model.summary, systemImage: "questionmark.circle")
                .font(.caption).foregroundStyle(.orange)
                .accessibilityIdentifier("broadcast-unknown")
        }
        if let error = model.submitError {
            Label(error, systemImage: model.replyLost ? "questionmark.circle" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .textSelection(.enabled)
                .accessibilityIdentifier("broadcast-submit-error")
        }
    }

    private func targetLabel(host: String, id: String) -> String {
        guard host == "local" || host.hasPrefix("local:") else { return host }
        return model.candidates.first { $0.terminalId == id && $0.host == host }?.label ?? "\(host) · \(id.prefix(8))"
    }

    private func verdictRow(_ verdict: BroadcastVerdict, ran: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ran
                  ? (verdict.sent == true ? "checkmark.circle" : "xmark.circle")
                  : (verdict.authorized == true ? "checkmark.circle" : "exclamationmark.circle"))
                .font(.caption2)
                .foregroundStyle(ran && verdict.sent == true ? Color.green : Color.secondary)
            Text(targetLabel(host: verdict.host, id: verdict.terminalId)).font(.caption)
            if let risk = verdict.riskLevel {
                Text(risk).font(.caption2).foregroundStyle(.secondary)
            }
            if verdict.requiresApproval == true {
                Text(L("需审批")).font(.caption2).foregroundStyle(.orange)
            }
            if let policy = verdict.matchedPolicy {
                Text(policy).font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer()
            Text(BroadcastModel.outcomeText(verdict, ran: ran))
                .font(.caption2)
                .foregroundStyle(verdict.error == nil ? Color.secondary : Color.orange)
                .lineLimit(2)
        }
        .accessibilityIdentifier("broadcast-verdict-\(verdict.terminalId)")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(L("关闭")) { workspace.closeBroadcast() }
                .accessibilityIdentifier("broadcast-close")
            Spacer()
            Button(L("预览")) {
                Task { await model.previewNow() }
            }
            .disabled(model.phase == .previewing || model.phase == .submitting
                      || model.phase == .finished || model.currentValidation() != nil)
            .accessibilityIdentifier("broadcast-preview-button")
            Button(L("广播…")) {
                guard let snapshot = model.confirmableSnapshot, model.canSubmit else { return }
                confirmationSnapshot = snapshot
                confirming = true
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canSubmit)
            .accessibilityIdentifier("broadcast-submit")
        }
        .confirmationDialog(
            L("确认向 \(confirmationSnapshot?.targets.count ?? 0) 个终端广播？"),
            isPresented: $confirming,
            titleVisibility: .visible,
            presenting: confirmationSnapshot
        ) { snapshot in
            Button(L("发送到 \(snapshot.targets.count) 个终端"), role: .destructive) {
                let generation = snapshot.generation
                confirmationSnapshot = nil
                _ = workspace.confirmBroadcast(expectedGeneration: generation)
            }
            .accessibilityIdentifier("broadcast-confirm")
            Button(L("取消"), role: .cancel) { confirmationSnapshot = nil }
                .accessibilityIdentifier("broadcast-cancel")
        } message: { snapshot in
            Text(L("命令：\(snapshot.command)\n\n目标：\n")
                 + snapshot.targets.map { target in
                     L("· \(targetLabel(host: target.host, id: target.terminalId))（\(String(target.terminalId.prefix(8)))）")
                 }.joined(separator: "\n")
                 + L("\n\n本地服务会在每个终端末尾追加一次回车，命令可能立即执行。")
                 + L("\n远端可能已有未提交的半行或正在运行的程序。")
                 + L("\n\n确认绑定预览时的命令快照；若目标或服务实例已变化，将拒绝发送并要求重新预览。"))
        }
    }
}

/// Non-modal status for a broadcast whose sheet was closed to let the user
/// reach the approval sidebar. It never sends anything; it only re-opens the
/// sheet that shows the in-flight state or the per-target result.
struct BroadcastStatusBanner: View {
    let workspace: Workspace
    let model: BroadcastModel

    var body: some View {
        if model.hasRunState && !workspace.broadcastPresented {
            HStack(spacing: 8) {
                if model.phase == .submitting {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: model.replyLost || model.responseInvalid
                          ? "questionmark.circle" : "checkmark.circle")
                        .foregroundStyle(model.replyLost || model.responseInvalid
                                         ? Color.orange : Color.green)
                }
                Text(label)
                    .font(.caption)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button(L("查看")) { workspace.openBroadcast() }
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityIdentifier("broadcast-banner-open")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator))
            .shadow(radius: 6, y: 2)
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("broadcast-banner")
        }
    }

    private var label: String {
        if model.phase == .submitting {
            return L("广播进行中：正在等待本地服务授权或审批。关闭面板不会取消；请在审批侧栏处理请求。")
        }
        if model.replyLost || model.responseInvalid {
            return L("广播结果待确认：不会自动重发，请回查审计并核对各终端。")
        }
        return L("广播结果：\(model.summary)")
    }
}
