import SwiftUI
import UniformTypeIdentifiers

struct LocalMaintenanceView: View {
    let cli: LocalMaintenanceCLI?
    @State private var pairs: [ConfigRepairPair]?
    @State private var selected: Int?
    @State private var review: LocalMaintenanceReview?
    @State private var policy: UnifiedPolicyValidation?
    @State private var policyPath: URL?
    @State private var pickingPolicy = false
    @State private var busy = false
    @State private var issue: LocalMaintenanceIssue?
    @State private var notice: String?

    init(cli: LocalMaintenanceCLI? = DaemonManagementCLI.bundled().map(LocalMaintenanceCLI.init)) {
        self.cli = cli
    }

    var body: some View {
        Form {
            Section(L("本机配置修复")) {
                if let cli {
                    Text(cli.profile.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("maintenance-profile")
                }
                Text(L("从同一份快照恢复主机与凭据，或处理无法重放的配置事务。"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                pairList
                HStack {
                    Button(L("刷新配对快照")) { operate { try await loadPairs($0) } }
                        .accessibilityIdentifier("maintenance-pairs-refresh")
                    Spacer()
                    Button(L("预览恢复…")) {
                        guard let selected else { return }
                        preview(.restore(selected))
                    }
                    .disabled(selected == nil)
                    .accessibilityIdentifier("maintenance-restore-preview")
                }
                Button(L("预览待处理事务…")) { preview(.discard) }
                    .accessibilityIdentifier("maintenance-discard-preview")
            }
            .disabled(cli == nil || busy)

            Section(L("审批历史")) {
                Button(L("预览清理过期记录…")) { preview(.clean) }
                    .accessibilityIdentifier("maintenance-clean-preview")
            }
            .disabled(cli == nil || busy)

            Section(L("统一策略文件校验")) {
                Text(L("读取策略文件并检查其格式，显示风险规则和审批策略的数量。"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button(L("校验当前文件")) { validatePolicy() }
                        .accessibilityIdentifier("maintenance-policy-validate")
                    Button(L("选择文件…")) { pickingPolicy = true }
                        .accessibilityIdentifier("maintenance-policy-choose")
                }
                if let policy {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(L("策略文件有效")).fontWeight(.medium)
                        if let policyPath {
                            Text(policyPath.lastPathComponent).foregroundStyle(.secondary)
                        }
                        Text(L("阻止 \(policy.riskRules.blocked) · 高风险 \(policy.riskRules.high) · 中风险 \(policy.riskRules.medium) · 审批策略 \(policy.approvalPolicies)"))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("maintenance-policy-result")
                }
            }
            .disabled(cli == nil || busy)

            OfflineMaintenanceSections(cli: cli.map { OfflineMaintenanceCLI(helper: $0.helper) })

            if let issue {
                Label(issue.message, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    .accessibilityIdentifier("maintenance-status")
            } else if let notice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    .accessibilityIdentifier("maintenance-status")
            }
            if busy { ProgressView().controlSize(.small) }
        }
        .formStyle(.grouped)
        .task {
            guard let cli, pairs == nil, !busy else {
                if cli == nil { issue = .missingHelper }
                return
            }
            busy = true
            defer { busy = false }
            do { try await loadPairs(cli) }
            catch { issue = error as? LocalMaintenanceIssue ?? .unavailable }
        }
        .sheet(item: $review) { plan in
            LocalMaintenanceReviewView(plan: plan, cancel: { review = nil }) {
                review = nil
                operate {
                    try await $0.apply(plan)
                    notice = switch plan.action {
                    case .restore: L("已恢复配对的主机与凭据快照。")
                    case .discard: L("已移除无法重放的事务记录。现有主机与凭据数据已保留。")
                    case .clean: L("审批历史清理完成。")
                    }
                    if plan.action != .clean { try await loadPairs($0) }
                }
            }
            .nativeAppTheme()
        }
        .fileImporter(isPresented: $pickingPolicy, allowedContentTypes: [.data]) { result in
            if case .success(let path) = result { validatePolicy(path: path) }
        }
    }

    @ViewBuilder private var pairList: some View {
        if let pairs, pairs.isEmpty {
            Text(L("没有配对快照。")).foregroundStyle(.secondary)
        } else if let pairs {
            List(selection: $selected) {
                ForEach(pairs.reversed()) { pair in
                    VStack(alignment: .leading) {
                        Text(L("快照 \(pair.index) · 凭据代次 \(pair.secretsGeneration)"))
                        Text(Date(timeIntervalSince1970: TimeInterval(pair.createdAt)), style: .date)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(pair.index)
                    .accessibilityIdentifier("maintenance-pair-\(pair.index)")
                }
            }
            .scrollContentBackground(.hidden)
            .frame(height: min(CGFloat(pairs.count) * 51 + 8, 165))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("maintenance-pairs")
        }
    }

    private func loadPairs(_ cli: LocalMaintenanceCLI) async throws {
        let fresh = try await cli.pairs()
        if let selected, !fresh.contains(where: { $0.index == selected }) { self.selected = nil }
        pairs = fresh
    }

    private func preview(_ action: LocalMaintenanceAction) {
        operate { review = try await $0.preview(action) }
    }

    private func validatePolicy(path: URL? = nil) {
        policy = nil
        policyPath = nil
        operate { cli in
            let accessing = path?.startAccessingSecurityScopedResource() == true
            defer { if accessing { path?.stopAccessingSecurityScopedResource() } }
            policy = try await cli.validatePolicy(path: path)
            policyPath = path
        }
    }

    private func operate(_ operation: @escaping @MainActor (LocalMaintenanceCLI) async throws -> Void) {
        guard !busy, let cli else { return }
        busy = true
        issue = nil
        notice = nil
        Task {
            defer { busy = false }
            do { try await operation(cli) }
            catch { issue = error as? LocalMaintenanceIssue ?? .unavailable }
        }
    }
}

private struct LocalMaintenanceReviewView: View {
    let plan: LocalMaintenanceReview
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            detail
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L("取消"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("maintenance-review-cancel")
                Button(L("确认应用"), role: .destructive, action: confirm)
                    .disabled(!plan.preview.canApply)
                    .accessibilityIdentifier("maintenance-review-confirm")
            }
        }
        .padding(20)
        .frame(width: 430)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("maintenance-review")
    }

    private var title: String {
        switch plan.preview {
        case .restore: L("复核配对快照")
        case .discard: L("复核待处理事务")
        case .clean: L("复核审批历史清理")
        }
    }

    @ViewBuilder private var detail: some View {
        switch plan.preview {
        case .restore(let preview):
            Text(L("快照 \(preview.index) · 凭据代次 \(preview.pair.secretsGeneration)"))
            Text(Date(timeIntervalSince1970: TimeInterval(preview.pair.createdAt)), style: .date)
            if preview.hasPendingCommit {
                Label(L("请先处理待处理的配置事务。"), systemImage: "exclamationmark.circle")
            } else if !plan.preview.canApply {
                Label(L("快照文件缺失或校验失败。"), systemImage: "exclamationmark.circle")
            } else {
                Text(L("确认后，快照中的 hosts.json 和 secrets.enc 将一并替换当前文件。"))
            }
        case .discard(let preview):
            if !preview.hasPending {
                Text(L("没有待处理的配置事务。"))
            } else if preview.canDiscard == nil {
                Text(L("请更新命令行工具以判断事务能否安全移除。"))
            } else if preview.canDiscard == false {
                Text(L("此事务仍可重放或无法确认其状态。请刷新本机配置后再检查。"))
            } else {
                Text(L("只移除事务记录，保留当前主机和凭据数据。"))
                Text(L("保留 \(preview.orphanAccounts.count) 个未引用的凭据账户。"))
                if preview.tmpExists { Text(L("已准备的临时文件会保留。")) }
            }
        case .clean(let preview):
            Text(L("删除 \(preview.dropped) 条过期记录，保留 \(preview.kept) 条记录。"))
        }
    }
}
