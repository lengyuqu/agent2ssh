import SwiftUI

struct WorkRecoveryArea: View {
    @Environment(\.openSettings) private var openSettings
    let workspace: Workspace
    @State private var snippet: SnippetDraft?
    @State private var showApprovalDraft = false

    var body: some View {
        let recovery = workspace.workRecovery
        let hasLayout = recovery.records.contains { $0.payload.kind == .terminal }
        VStack {
            if !recovery.records.isEmpty || recovery.unreadable > 0 || recovery.issue != nil {
                HStack(spacing: 8) {
                    Label(recovery.issue ?? (hasLayout ? L("上次的终端布局可离线恢复") : L("有可复核的工作草稿")),
                          systemImage: "clock.arrow.circlepath")
                        .accessibilityIdentifier("work-recovery-banner-title")
                    Spacer()
                    Button(hasLayout ? L("恢复终端布局") : L("查看恢复项")) { recovery.presented = true }
                        .accessibilityIdentifier("work-recovery-open")
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(.quinary)
            }
        }
        .sheet(isPresented: Binding(get: { recovery.presented }, set: { recovery.presented = $0 }),
               onDismiss: presentRestoredWork) {
            WorkRecoveryReview(workspace: workspace) { kind in
                showApprovalDraft = kind == .approvalPolicy
            }
            .nativeAppTheme()
        }
        .sheet(item: $snippet) { draft in
            SnippetEditor(store: workspace.snippets, draft: draft,
                          supportsParameters: workspace.supportsShared("snippets.params"),
                          recovery: recovery, restoring: true) { _ in snippet = nil }
                .onDisappear { workspace.recoveredSnippet = nil }
        }
        .onChange(of: workspace.hostRevision) { _, _ in
            if snippet != nil {
                recovery.park(.snippet)
                snippet = nil
            }
        }
    }

    private func presentRestoredWork() {
        if showApprovalDraft {
            showApprovalDraft = false
            if workspace.remoteServiceName == nil { openSettings() }
        }
        guard let snapshot = workspace.recoveredSnippet else { return }
        snippet = SnippetDraft(restored: snapshot)
    }
}

private struct WorkRecoveryReview: View {
    let workspace: Workspace
    let restored: (WorkRecoveryRecord.Kind) -> Void
    @State private var selection: UUID?
    @State private var discarding: WorkRecoveryRecord?
    @State private var refusal: String?

    private var recovery: WorkRecovery { workspace.workRecovery }
    private var selected: WorkRecoveryRecord? { recovery.records.first { $0.id == selection } }
    private var restoringLayout: Bool { selected?.payload.kind == .terminal }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(restoringLayout ? L("恢复终端布局") : L("工作草稿恢复"))
                .font(.headline)
                .accessibilityIdentifier("work-recovery-title")
            if restoringLayout {
                Text(L("恢复只打开离线布局，不会自动连接、重放命令或恢复进程。点按「重新连接」可打开新会话。"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("work-recovery-offline-notice")
            } else {
                Text(L("复核草稿、上次的目标和终端布局。执行时请重新选择目标。"))
                    .foregroundStyle(.secondary)
            }
            if let issue = recovery.issue {
                Text(issue).foregroundStyle(.orange)
            }
            if recovery.unreadable > 0 {
                Text(L("有 \(recovery.unreadable) 份恢复副本无法读取。"))
                    .foregroundStyle(.orange)
            }
            HStack(alignment: .top, spacing: 14) {
                List(selection: $selection) {
                    ForEach(recovery.records) { record in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.payload.kind.title)
                            Text(record.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(record.id)
                        .accessibilityIdentifier("work-recovery-row-\(record.payload.kind.rawValue)")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("work-recovery-list")
                .frame(minWidth: 220, idealWidth: 230, maxWidth: 270)
                if let selected {
                    ScrollView {
                        Text(selected.payload.reviewText)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityIdentifier("work-recovery-preview")
                } else {
                    Text(recovery.records.isEmpty ? L("当前没有可恢复的工作草稿。") : L("选择一项来预览。"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 240)
            if let refusal { Text(refusal).foregroundStyle(.orange) }
            HStack {
                Button(L("稍后")) { recovery.presented = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("work-recovery-later")
                Spacer()
                Button(L("放弃"), role: .destructive) { discarding = selected }
                    .disabled(selected == nil)
                    .accessibilityIdentifier("work-recovery-discard")
                Button(restoringLayout ? L("恢复终端布局") : L("恢复")) {
                    guard let selected else { return }
                    if workspace.restoreWorkDraft(selected) {
                        restored(selected.payload.kind)
                        recovery.presented = false
                    } else {
                        refusal = L("此类型已有编辑内容、终端或未完成的操作，或当前服务不支持该编辑器。")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected == nil)
                .accessibilityIdentifier("work-recovery-restore")
            }
        }
        .padding(18)
        .frame(minWidth: 660, idealHeight: 405)
        .onAppear {
            selection = recovery.records.first { $0.payload.kind == .terminal }?.id ?? recovery.records.first?.id
        }
        .onChange(of: selection) { _, _ in refusal = nil }
        .alert(L("永久放弃这份工作草稿？"), isPresented: Binding(
            get: { discarding != nil }, set: { if !$0 { discarding = nil } }
        ), presenting: discarding) { record in
            Button(L("取消"), role: .cancel) {}
            Button(L("放弃"), role: .destructive) { recovery.discard(record) }
        }
    }
}

extension WorkRecoveryRecord.Payload {
    var reviewText: String {
        switch self {
        case .playbook(let draft):
            if draft.yamlMode { return draft.yamlText }
            return (try? PlaybookYAML.render(draft.draft.document)) ?? draft.yamlText
        case .snippet(let draft):
            return [draft.name, draft.detail, draft.command].filter { !$0.isEmpty }.joined(separator: "\n\n")
        case .single(let draft):
            return [draft.targetHint, draft.command].compactMap { $0 }.joined(separator: "\n\n")
        case .batch(let draft):
            return [draft.targetHints.joined(separator: ", "), draft.command].joined(separator: "\n\n")
        case .approvalPolicy(let draft):
            var lines = draft.rows.enumerated().map { index, row in
                "\(index + 1). \(row.rule.policy.name) · \(approvalPolicyConditions(row.rule.policy))"
            }
            if lines.isEmpty { lines.append(L("草稿中的策略列表为空。")) }
            if let editor = draft.editor {
                lines.append(L("未应用的表单编辑：\(editor.rule.policy.name)"))
            }
            return ([L("恢复后，核对原策略文件，再确认保存。")] + lines).joined(separator: "\n")
        case .terminal(let draft):
            return draft.tabs.map { tab in
                ([tab.nickname] + tab.panes.map(\.host)).filter { !$0.isEmpty }.joined(separator: " · ")
            }.joined(separator: "\n")
        }
    }
}
