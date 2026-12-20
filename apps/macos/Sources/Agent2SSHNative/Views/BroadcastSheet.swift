import SwiftUI

/// The one broadcast sheet, opened from the terminal toolbar's "…" menu and from
/// the system menu. Modal by design: this is a multi-target, irreversible action.
///
/// It deliberately does **not** replace the current input target, does not send
/// anything to the local terminal, and does not block the approval sidebar —
/// while a run waits for an approver, the sheet stays open but the main window's
/// approval controls remain usable, because the sheet is not application-modal.
struct BroadcastSheet: View {
    let workspace: Workspace
    @Bindable var model: BroadcastModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false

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
        .onDisappear { model.reset() }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("广播到已连接终端").font(.title3.bold())
                Text("向选中的终端各发送一条命令。本地服务会在末尾追加一次回车，命令可能立即执行。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Text("已选 \(model.selected.count) / \(model.candidates.count)")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("broadcast-count")
        }
    }

    @ViewBuilder private var targetsSection: some View {
        if model.candidates.isEmpty {
            Text("当前没有已连接的终端。先打开至少两个终端再广播。")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("broadcast-no-targets")
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("目标").font(.caption.weight(.semibold))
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
                    Button("全选") { model.selected = model.liveIDs }
                        .buttonStyle(.link).font(.caption)
                    Button("全不选") { model.selected = [] }
                        .buttonStyle(.link).font(.caption)
                    if model.selected.count < 2 {
                        Text("至少需要 2 个终端").font(.caption2).foregroundStyle(.orange)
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
        .accessibilityIdentifier("broadcast-target-\(candidate.terminalId)")
    }

    private var commandSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("命令（单行）").font(.caption.weight(.semibold))
            TextField("例如 uptime", text: $model.command)
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .onChange(of: model.command) { _, _ in
                    // Editing invalidates the preview: the run would otherwise
                    // send a command the user never previewed.
                    model.invalidatePreview()
                }
                .accessibilityIdentifier("broadcast-command")
            Text("不接受换行、制表符和控制字符；不会自动修剪命令。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var previewSection: some View {
        if model.phase == .previewing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("正在预览…").font(.caption).foregroundStyle(.secondary)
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
                    Text("预览").font(.caption.weight(.semibold))
                    if !model.previewIsCurrent {
                        Text("已过期").font(.caption2).foregroundStyle(.orange)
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
                Text("预览只说明「目前还没有拒绝」，不代表一定成功；限流等拒绝只会在正式提交时出现。")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("broadcast-preview")
        }
        if let result = model.result {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.summary).font(.caption.weight(.semibold))
                    .accessibilityIdentifier("broadcast-summary")
                ForEach(result.targets) { verdict in
                    verdictRow(verdict, ran: true)
                }
                Text("「已入队」只代表本地服务已把命令写入该终端队列，不代表远端命令已经执行成功。")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("broadcast-caveat")
            }
            .accessibilityIdentifier("broadcast-result")
        }
        if let error = model.submitError {
            Label(error, systemImage: model.replyLost ? "questionmark.circle" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .textSelection(.enabled)
                .accessibilityIdentifier("broadcast-submit-error")
        }
    }

    private func verdictRow(_ verdict: BroadcastVerdict, ran: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ran
                  ? (verdict.sent == true ? "checkmark.circle" : "xmark.circle")
                  : (verdict.authorized == true ? "checkmark.circle" : "exclamationmark.circle"))
                .font(.caption2)
                .foregroundStyle(ran && verdict.sent == true ? Color.green : Color.secondary)
            Text(verdict.host).font(.caption)
            if let risk = verdict.riskLevel {
                Text(risk).font(.caption2).foregroundStyle(.secondary)
            }
            if verdict.requiresApproval == true {
                Text("需审批").font(.caption2).foregroundStyle(.orange)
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
            Button("关闭") { dismiss() }
                .accessibilityIdentifier("broadcast-close")
            Spacer()
            Button("预览") {
                Task { await model.previewNow() }
            }
            .disabled(model.phase == .previewing || model.currentValidation() != nil)
            .accessibilityIdentifier("broadcast-preview-button")
            Button("广播…") { confirming = true }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canSubmit)
                .accessibilityIdentifier("broadcast-submit")
        }
        .confirmationDialog("确认向 \(model.selected.count) 个终端广播？",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("发送到 \(model.selected.count) 个终端", role: .destructive) {
                Task { await model.submit() }
            }
            .accessibilityIdentifier("broadcast-confirm")
            Button("取消", role: .cancel) {}
                .accessibilityIdentifier("broadcast-cancel")
        } message: {
            Text("命令：\(model.command)\n\n目标：\n"
                 + model.chosen.map { "· \($0.label)（\($0.host)）" }.joined(separator: "\n")
                 + "\n\n本地服务会在每个终端末尾追加一次回车，命令可能立即执行。"
                 + "\n远端可能已有未提交的半行或正在运行的程序。")
        }
    }
}
