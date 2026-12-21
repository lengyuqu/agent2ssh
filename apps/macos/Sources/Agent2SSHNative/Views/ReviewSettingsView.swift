import SwiftUI

/// Settings → 审阅: the second entry for the agent approval posture.
///
/// It shows exactly the same state as the approval sidebar, because both read and
/// write `workspace.approvalMode`. Neither owns a copy: the sidebar is a compact
/// control, this is the place with room to explain what each mode actually does.
struct ReviewSettingsView: View {
    let workspace: Workspace
    @State private var modeConfirmation = ApprovalModeConfirmationModel()

    private var state: ApprovalModeState { workspace.approvalMode }

    var body: some View {
        Form {
            Section {
                if !workspace.available {
                    Label(L("daemon 未连接，审批模式状态可能已过期。"), systemImage: "bolt.horizontal.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("review-mode-offline")
                }
                HStack(spacing: 8) {
                    Image(systemName: state.mode?.symbol ?? "questionmark.circle")
                        .foregroundStyle(state.showsFullWarning ? .orange : .secondary)
                    Text(state.displayTitle).font(.headline)
                        .accessibilityIdentifier("review-mode-current")
                    Spacer()
                    if state.writing {
                        ProgressView().controlSize(.small)
                        Text(L("正在切换到\(workspace.approvalModeTarget?.title ?? "")…"))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button {
                            Task { await workspace.refreshApprovalMode() }
                        } label: {
                            Label(L("刷新"), systemImage: "arrow.clockwise").font(.caption)
                        }
                        .accessibilityIdentifier("review-mode-refresh")
                    }
                }
                if state.showsFullWarning {
                    // The standing warning, in the place with room to be explicit.
                    Label {
                        Text(L("当前为「完全放行审批」：审批卡片会被跳过。已阻止的规则、执行门禁、执行限额与审计记录仍然生效。"))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.shield.fill")
                    }
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("review-mode-warning")
                }
                if let unknown = state.unknownMode {
                    Text(L("daemon 报告了一个本客户端不认识的模式「\(unknown)」。不会自动改写它；如需切换请选择下面的模式。"))
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review-mode-unknown")
                }
                if state.uncertain {
                    Label(L("上一次切换的结果未确认，状态以刷新后的读数为准。没有自动重发。"),
                          systemImage: "questionmark.diamond")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review-mode-uncertain")
                }
                if let error = state.error {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review-mode-error")
                }
                if let notice = modeConfirmation.notice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("review-mode-plan-expired")
                }
            } header: {
                Text(L("Agent 审批模式"))
            } footer: {
                Text(L("这是 agent 请求（daemon、MCP、CLI）的审批姿态，与执行门禁、单条审批决定、force 参数和终端里手敲的命令都不是同一件事。切换模式不会替你处理已经存在的待审批请求。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section(L("模式")) {
                ForEach(ApprovalMode.allCases) { candidate in
                    row(candidate)
                }
            }
        }
        .formStyle(.grouped)
        .padding(4)
        .onAppear {
            // A read on appear keeps this tab honest when it is opened long after
            // the sidebar last refreshed.
            Task { await workspace.refreshApprovalMode() }
        }
        .onChange(of: workspace.instanceToken) { _, _ in
            modeConfirmation.instanceDidChange()
            Task { await workspace.refreshApprovalMode() }
        }
        .confirmationDialog(L("切换到「完全放行审批」？"),
                            isPresented: Binding(get: { modeConfirmation.pending != nil },
                                                 set: { if !$0 { modeConfirmation.cancel() } }),
                            presenting: modeConfirmation.pending) { plan in
            Button(L("切换到完全放行"), role: .destructive) {
                let frozen = modeConfirmation.consume() ?? plan
                Task { @MainActor in
                    let outcome = await workspace.confirmApprovalMode(frozen)
                    modeConfirmation.report(outcome)
                }
            }
            .accessibilityIdentifier("review-mode-confirm-full")
            Button(L("取消"), role: .cancel) { modeConfirmation.cancel() }
                .accessibilityIdentifier("review-mode-cancel-full")
        } message: { _ in
            Text(L("之后的命令请求将不再弹出审批卡片。\n\n仍然生效：已阻止的命令规则、执行门禁暂停、执行限额、审计记录。\n\n切换不会替你处理已经存在的 \(workspace.approvals.count) 条待审批请求。"))
        }
    }

    private func row(_ candidate: ApprovalMode) -> some View {
        let isCurrent = state.mode == candidate
        return HStack(alignment: .top, spacing: 8) {
            Button {
                select(candidate)
            } label: {
                Image(systemName: isCurrent ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(state.writing || isCurrent || !workspace.available || !state.isKnown)
            .accessibilityLabel(L("选择\(candidate.title)"))
            .accessibilityIdentifier("review-mode-select-\(candidate.rawValue)")
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.title).font(.callout.weight(isCurrent ? .semibold : .regular))
                Text(candidate.detail)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    private func select(_ target: ApprovalMode) {
        let current = state.mode ?? .ask
        if current.requiresConfirmation(to: target) {
            guard let plan = workspace.makeApprovalModePlan(for: target) else { return }
            modeConfirmation.present(plan)
        } else {
            modeConfirmation.clearNotice()
            Task { await workspace.setApprovalMode(target) }
        }
    }
}
