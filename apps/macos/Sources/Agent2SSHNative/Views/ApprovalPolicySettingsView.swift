import SwiftUI

struct ApprovalReviewSettingsView: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(ApprovalReviewTab.allCases, id: \.self) { tab in
                    Button(tab.title) { workspace.approvalPolicies.tab = tab }
                        .tint(workspace.approvalPolicies.tab == tab ? .accentColor : nil)
                        .accessibilityAddTraits(workspace.approvalPolicies.tab == tab ? .isSelected : [])
                        .accessibilityIdentifier("review-tab-\(tab.rawValue)")
                }
            }
            .padding(10)
            switch workspace.approvalPolicies.tab {
            case .mode:
                if workspace.supports(.approvalMode) || !workspace.available {
                    ReviewSettingsView(workspace: workspace)
                } else {
                    ContentUnavailableView(L("此版本不提供审批模式设置。"), systemImage: "checkmark.shield")
                }
            case .policies:
                ApprovalPolicyListView(workspace: workspace)
            case .preview:
                ApprovalPolicyPreviewView(workspace: workspace)
            }
        }
        .task(id: workspace.approvalPolicyTarget) {
            let store = workspace.approvalPolicies
            store.connectionChanged(workspace.approvalPolicyTarget)
            if store.tab != .mode, let client = workspace.approvalPolicyClient {
                await store.reload(client)
            }
        }
        .onChange(of: workspace.approvalPolicies.tab) { _, tab in
            if tab != .mode, workspace.approvalPolicies.snapshot == nil,
               let client = workspace.approvalPolicyClient {
                Task { await workspace.approvalPolicies.reload(client) }
            }
        }
    }
}

private struct ApprovalPolicyListView: View {
    let workspace: Workspace
    @State private var editor: ApprovalPolicyEditorDraft?
    @State private var discarding = false

    private var store: ApprovalPolicyStore { workspace.approvalPolicies }
    private var target: ApprovalPolicyTarget? { workspace.approvalPolicyTarget }
    private var canEdit: Bool { store.canEdit(target) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let snapshot = store.snapshot {
                HStack {
                    Text(snapshot.source ?? L("启用的策略")).font(.headline)
                    if store.dirty {
                        Text(L("有未保存的修改")).foregroundStyle(.orange).font(.caption)
                    }
                }
                if store.rows.isEmpty {
                    ContentUnavailableView(L("没有审批策略"), systemImage: "list.bullet.rectangle")
                        .frame(maxHeight: .infinity)
                } else {
                    ruleList
                }
                actions
            } else if store.busy {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(L("尚未读取审批策略"), systemImage: "list.bullet.rectangle")
                    .frame(maxHeight: .infinity)
            }
            if let external = store.external {
                DisclosureGroup(L("查看服务端策略")) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if let source = external.source { Text(source).font(.caption) }
                            if external.rules.isEmpty { Text(L("没有审批策略")) }
                            ForEach(Array(external.rules.enumerated()), id: \.offset) { _, rule in
                                Text(rule.policy.name).font(.headline)
                                Text(approvalPolicyConditions(rule.policy)).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 135)
                }
            }
        }
        .padding(16)
        .sheet(item: $editor) { draft in
            ApprovalPolicyRuleEditor(draft: draft, canApply: { canEdit && target == draft.target }) { rule in
                guard canEdit, target == draft.target else { return }
                store.update(rule, id: draft.rowID)
                editor = nil
            } cancel: {
                editor = nil
            }
            .interactiveDismissDisabled()
        }
        .sheet(isPresented: Binding(get: { store.pending != nil },
                                    set: { if !$0 { store.cancelPlan() } })) {
            if let plan = store.pending { saveReview(plan) }
        }
        .confirmationDialog(L("放弃审批策略草稿？"), isPresented: $discarding) {
            Button(L("放弃草稿"), role: .destructive) {
                if let client = workspace.approvalPolicyClient {
                    Task { await store.reload(client, discardingDraft: true) }
                } else {
                    store.discardInMemory()
                }
            }
            Button(L("取消"), role: .cancel) { discarding = false }
        } message: {
            Text(L("放弃未保存的修改，并在连接可用时重新读取服务端策略。"))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("审批策略")).font(.title3.weight(.semibold))
                    if let directory = target?.directory ?? store.boundTarget?.directory {
                        Text(directory).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Button {
                    guard let client = workspace.approvalPolicyClient else { return }
                    Task { await store.reload(client) }
                } label: {
                    Label(L("刷新"), systemImage: "arrow.clockwise")
                }
                .disabled(target == nil || store.busy)
                .accessibilityIdentifier("approval-policy-refresh")
            }
            if target == nil {
                Text(L("daemon 未连接，当前策略可能已过期。"))
                    .foregroundStyle(.orange)
            } else if target?.editorSupported == false {
                Text(L("此版本仅可查看审批策略。"))
                    .foregroundStyle(.secondary)
            } else {
                Text(L("按列表顺序采用第一条启用且匹配的策略。审批模式和命令风险也会影响是否需要审批。"))
                    .foregroundStyle(.secondary)
            }
            if let status = store.status {
                let verified = status == .saved || status == .currentMatches
                Label(status.message, systemImage: verified ? "checkmark.circle" : "info.circle")
                    .foregroundStyle(verified ? Color.secondary : Color.orange)
                    .accessibilityIdentifier("approval-policy-status")
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var ruleList: some View {
        List(selection: Binding(get: { store.selected }, set: { store.selected = $0 })) {
            ForEach(Array(store.rows.enumerated()), id: \.element.id) { index, row in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(index + 1). \(row.rule.policy.name)").fontWeight(.medium)
                        Spacer()
                        Text(row.rule.enabled ? L("已启用") : L("已停用"))
                            .foregroundStyle(.secondary)
                    }
                    Text(approvalPolicyConditions(row.rule.policy))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 3)
                .tag(row.id)
                .accessibilityIdentifier("approval-policy-row-\(index)")
            }
        }
        .accessibilityIdentifier("approval-policy-list")
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(L("新增")) {
                    guard let target else { return }
                    editor = ApprovalPolicyEditorDraft(rule: ApprovalPolicyRule(policy: ApprovalPolicy(name: "")),
                                                       rowID: nil, target: target)
                }
                .disabled(!canEdit)
                .accessibilityIdentifier("approval-policy-add")
                Button(L("编辑")) {
                    guard let target, let index = store.selectedIndex else { return }
                    let row = store.rows[index]
                    editor = ApprovalPolicyEditorDraft(rule: row.rule, rowID: row.id, target: target)
                }
                .disabled(!canEdit || store.selectedIndex == nil)
                .accessibilityIdentifier("approval-policy-edit")
                Button(L("删除")) { store.removeSelected() }
                    .disabled(!canEdit || store.selectedIndex == nil)
                    .accessibilityIdentifier("approval-policy-delete")
                Spacer()
                moveButton(-1, title: L("上移"), icon: "arrow.up", id: "approval-policy-up")
                moveButton(1, title: L("下移"), icon: "arrow.down", id: "approval-policy-down")
            }
            HStack {
                if store.dirty {
                    Text(L("关闭设置时草稿会保留，直到退出应用。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("放弃草稿")) { discarding = true }
                    .disabled(store.busy || !store.isDirtyOrWriting
                              || (target == nil && (store.external != nil || store.status == .unknown)))
                    .accessibilityIdentifier("approval-policy-discard")
                Button(L("保存策略…")) { store.makePlan(target) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canSave(target))
                    .accessibilityIdentifier("approval-policy-save")
            }
        }
    }

    private func moveButton(_ offset: Int, title: String, icon: String, id: String) -> some View {
        Button {
            store.moveSelected(offset)
        } label: {
            Label(title, systemImage: icon)
        }
        .disabled(!canEdit || !(store.selectedIndex.map { store.rows.indices.contains($0 + offset) } ?? false))
        .accessibilityIdentifier(id)
    }

    private func saveReview(_ plan: ApprovalPolicySavePlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("确认保存审批策略")).font(.title2)
            Text([plan.target.directory, plan.source].compactMap { $0 }.joined(separator: "/"))
                .font(.caption.monospaced()).foregroundStyle(.secondary)
                .textSelection(.enabled)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(plan.changes.enumerated()), id: \.offset) { _, change in
                        Text(change)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button(L("取消")) { store.cancelPlan() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval-policy-cancel")
                Button(L("确认保存")) {
                    guard let client = workspace.approvalPolicyClient else { return }
                    Task { await store.save(plan, using: client) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(target != plan.target || !store.canSave(target))
                .accessibilityIdentifier("approval-policy-confirm")
            }
        }
        .padding(20)
        .frame(width: 520, height: 320)
    }
}

struct ApprovalPolicyEditorDraft: Identifiable {
    let id = UUID()
    var rule: ApprovalPolicyRule
    let rowID: UUID?
    let target: ApprovalPolicyTarget

    var hostText: String
    var tagText: String
    var ttlText: String

    init(rule: ApprovalPolicyRule, rowID: UUID?, target: ApprovalPolicyTarget) {
        self.rule = rule
        self.rowID = rowID
        self.target = target
        hostText = rule.policy.hosts.joined(separator: "\n")
        tagText = rule.policy.tags.joined(separator: "\n")
        ttlText = rule.policy.ttlSecs.map(String.init) ?? ""
    }

    func validated() -> ApprovalPolicyRule? {
        guard !rule.policy.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var candidate = rule
        let ttl = ttlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if ttl.isEmpty {
            candidate.policy.ttlSecs = nil
        } else {
            guard let seconds = UInt64(ttl), seconds > 0 else { return nil }
            candidate.policy.ttlSecs = seconds
        }
        if hostText != rule.policy.hosts.joined(separator: "\n") { candidate.policy.hosts = Self.items(hostText) }
        if tagText != rule.policy.tags.joined(separator: "\n") { candidate.policy.tags = Self.items(tagText) }
        return candidate
    }

    private static func items(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

private struct ApprovalPolicyRuleEditor: View {
    @State var draft: ApprovalPolicyEditorDraft
    let canApply: () -> Bool
    let apply: (ApprovalPolicyRule) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(draft.rowID == nil ? L("新增审批策略") : L("编辑审批策略")).font(.title2)
                .padding([.top, .horizontal], 16)
            Form {
                TextField(L("名称"), text: $draft.rule.policy.name)
                    .accessibilityIdentifier("approval-policy-name")
                Toggle(L("启用此规则"), isOn: $draft.rule.enabled)
                    .accessibilityIdentifier("approval-policy-enabled")
                TextField(L("主机别名"), text: $draft.hostText, axis: .vertical)
                    .lineLimit(2...4)
                    .accessibilityIdentifier("approval-policy-hosts")
                TextField(L("主机标签"), text: $draft.tagText, axis: .vertical)
                    .lineLimit(2...4)
                    .accessibilityIdentifier("approval-policy-tags")
                Text(L("每行填写一个别名或标签，留空表示不限。主机与标签条件同时填写时，两者均须匹配。"))
                    .font(.caption).foregroundStyle(.secondary)
                Picker(L("最低风险"), selection: $draft.rule.policy.minRisk) {
                    Text(L("不限")).tag(nil as String?)
                    ForEach(["low", "medium", "high", "blocked"], id: \.self) { risk in
                        Text(approvalPolicyRisk(risk)).tag(Optional(risk))
                    }
                }
                .accessibilityIdentifier("approval-policy-risk")
                TextField(L("命令匹配"), text: Binding(
                    get: { draft.rule.policy.commandPattern ?? "" },
                    set: { draft.rule.policy.commandPattern = $0.isEmpty ? nil : $0 }
                ))
                .accessibilityIdentifier("approval-policy-pattern")
                Text(L("支持 * 和 ? 通配符。留空表示不限。"))
                    .font(.caption).foregroundStyle(.secondary)
                Toggle(L("需要审批"), isOn: $draft.rule.policy.requiresApproval)
                    .accessibilityIdentifier("approval-policy-requires-approval")
                TextField(L("审批有效期（秒）"), text: $draft.ttlText)
                    .accessibilityIdentifier("approval-policy-ttl")
                Text(L("填写正整数，留空使用默认有效期。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button(L("取消"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("approval-policy-form-cancel")
                Button(L("应用到草稿")) {
                    if let rule = draft.validated() { apply(rule) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.validated() == nil || !canApply())
                .accessibilityIdentifier("approval-policy-apply")
            }
            .padding(16)
        }
        .frame(width: 515, height: 560)
    }
}

private struct ApprovalPolicyPreviewView: View {
    let workspace: Workspace
    @State private var host = "local"
    @State private var command = ""
    @State private var output: ApprovalPolicyPreview?
    @State private var error: String?
    @State private var activeRun: UUID?
    private var store: ApprovalPolicyStore { workspace.approvalPolicies }
    private var target: ApprovalPolicyTarget? { workspace.approvalPolicyTarget }
    private var choices: [String] {
        ["local"] + Array(Set(workspace.hosts.map(\.name).filter { $0 != "local" })).sorted()
    }

    var body: some View {
        Form {
            Section {
                Text(L("用当前草稿模拟匹配、风险和 Agent 审批结果。测试不会运行命令或创建审批。"))
                    .fixedSize(horizontal: false, vertical: true)
                if target?.editorSupported != true {
                    Text(target == nil ? L("daemon 未连接。") : L("此版本仅可查看审批策略。"))
                        .foregroundStyle(.secondary)
                } else if store.boundTarget != target {
                    Label(L("请先在审批策略列表刷新当前服务。"), systemImage: "info.circle")
                    Button(L("查看审批策略")) { store.tab = .policies }
                } else {
                    Picker(L("目标主机"), selection: $host) {
                        Text(L("本机")).tag("local")
                        ForEach(choices.dropFirst(), id: \.self) { name in Text(name).tag(name) }
                        if !choices.contains(host) {
                            Text(L("已移除：\(host)")).tag(host)
                        }
                    }
                    .accessibilityIdentifier("approval-policy-preview-host")
                    TextField(L("命令"), text: $command, axis: .vertical)
                        .lineLimit(2...5)
                        .accessibilityIdentifier("approval-policy-preview-command")
                    Button(L("测试匹配"), action: run)
                        .disabled(activeRun != nil || store.busy || !choices.contains(host)
                                  || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("approval-policy-preview-run")
                    if activeRun != nil { ProgressView().controlSize(.small) }
                    if let error { Text(error).foregroundStyle(.orange) }
                }
            } header: {
                Text(L("审批检查"))
            }
            if let output { results(output) }
        }
        .formStyle(.grouped)
        .onChange(of: store.rules) { _, _ in clearRun() }
        .onChange(of: target) { _, _ in clearRun() }
        .onChange(of: workspace.hosts) { _, _ in clearRun() }
        .onChange(of: workspace.approvalMode.mode) { _, _ in clearRun() }
        .onChange(of: host) { _, _ in clearRun() }
        .onChange(of: command) { _, _ in clearRun() }
    }

    private func clearRun() {
        activeRun = nil
        error = nil
        output = nil
    }

    private func run() {
        guard let client = workspace.approvalPolicyClient, client.target == store.boundTarget,
              choices.contains(host) else { return }
        clearRun()
        let token = UUID()
        activeRun = token
        let request = ApprovalPolicyPreviewRequest(host: host, command: command, rules: store.rules)
        Task {
            defer { if activeRun == token { activeRun = nil } }
            do {
                let result = try await client.preview(request)
                guard client.isCurrent(), activeRun == token else { return }
                output = result
            } catch {
                guard client.isCurrent(), activeRun == token else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func results(_ preview: ApprovalPolicyPreview) -> some View {
        Section(L("测试结果")) {
            LabeledContent(L("匹配策略"), value: preview.matchedPolicy.map { name in
                preview.matchedIndex.map { L("第 \($0 + 1) 条 · \(name)") } ?? name
            } ?? L("未匹配"))
            LabeledContent(L("风险"), value: approvalPolicyRisk(preview.riskLevel))
            LabeledContent(L("Agent 审批模式"),
                           value: ApprovalMode(rawValue: preview.mode)?.title ?? preview.mode)
            LabeledContent(L("规则结果"), value: preview.matchedPolicy == nil ? L("未匹配")
                           : preview.policyRequiresApproval ? L("需要审批") : L("自动通过审批"))
            LabeledContent(L("模拟结果"), value: preview.blocked ? L("命令被风险规则阻止")
                           : preview.requiresApproval ? L("需要审批") : L("无需审批"))
            LabeledContent(L("主机标签"), value: preview.tags.isEmpty ? L("无") : preview.tags.joined(separator: ", "))
            if preview.requiresApproval {
                LabeledContent(L("审批有效期"), value: preview.ttlSecs.map { L("\($0) 秒") } ?? L("默认"))
            }
            Text(L("实际执行仍会检查执行门禁、限额和访问范围。"))
                .font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("approval-policy-preview-result")
    }
}

private func approvalPolicyRisk(_ risk: String) -> String {
    switch risk {
    case "low": L("低风险")
    case "medium": L("中风险")
    case "high": L("高风险")
    case "blocked": L("阻止")
    default: risk
    }
}

private func approvalPolicyConditions(_ rule: ApprovalPolicy) -> String {
    var details: [String] = [rule.requiresApproval ? L("需要审批") : L("自动通过审批")]
    if !rule.hosts.isEmpty { details.append(L("主机：\(rule.hosts.joined(separator: ", "))")) }
    if !rule.tags.isEmpty { details.append(L("标签：\(rule.tags.joined(separator: ", "))")) }
    if let risk = rule.minRisk { details.append(L("最低风险：\(approvalPolicyRisk(risk))")) }
    if let pattern = rule.commandPattern { details.append(L("命令：\(pattern)")) }
    if let ttl = rule.ttlSecs { details.append(L("有效期：\(ttl) 秒")) }
    return details.joined(separator: " · ")
}
