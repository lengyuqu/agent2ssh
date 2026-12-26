import Foundation
import Observation

enum ApprovalReviewTab: String, CaseIterable {
    case mode, policies, preview

    var title: String {
        switch self {
        case .mode: L("模式")
        case .policies: L("审批策略")
        case .preview: L("审批草稿试算")
        }
    }
}

struct ApprovalPolicy: Codable, Equatable, Sendable {
    var name: String
    var hosts: [String] = []
    var tags: [String] = []
    var minRisk: String?
    var commandPattern: String?
    var requiresApproval = true
    var ttlSecs: UInt64?
}

struct ApprovalPolicyRule: Codable, Equatable, Sendable {
    var origin: Int?
    var enabled = true
    var policy: ApprovalPolicy

    func hasSameFields(as other: Self) -> Bool {
        enabled == other.enabled && policy == other.policy
    }
}

struct ApprovalPolicySnapshot: Codable, Equatable, Sendable {
    let source: String?
    let revision: String?
    let rules: [ApprovalPolicyRule]

    func matches(source: String?, rules: [ApprovalPolicyRule]) -> Bool {
        self.source == source && self.rules.count == rules.count
            && zip(self.rules, rules).allSatisfy { $0.hasSameFields(as: $1) }
    }
}

struct ApprovalPolicyEdit: Encodable, Sendable {
    let revision: String
    let rules: [ApprovalPolicyRule]
}

struct ApprovalPolicyPreviewRequest: Encodable, Equatable, Sendable {
    let host: String
    let command: String
    let rules: [ApprovalPolicyRule]
}

struct ApprovalPolicyPreview: Decodable, Equatable, Sendable {
    let matchedIndex: Int?
    let matchedPolicy: String?
    let policyRequiresApproval: Bool
    let requiresApproval: Bool
    let riskLevel: String
    let blocked: Bool
    let tags: [String]
    let mode: String
    let ttlSecs: UInt64?
}

struct ApprovalPolicyTarget: Equatable, Sendable {
    let generation: UUID
    let directory: String
    let editorSupported: Bool
    let recoveryOrigin: String?

    init(generation: UUID, directory: String, editorSupported: Bool) {
        self.init(generation: generation, directory: directory, editorSupported: editorSupported, recoveryOrigin: nil)
    }

    init(generation: UUID, directory: String, editorSupported: Bool, recoveryOrigin: String?) {
        self.generation = generation
        self.directory = directory
        self.editorSupported = editorSupported
        self.recoveryOrigin = recoveryOrigin
    }
}

struct ApprovalPolicyClient {
    let target: ApprovalPolicyTarget
    let isCurrent: @MainActor () -> Bool
    let read: @MainActor () async throws -> ApprovalPolicySnapshot
    let write: @MainActor (ApprovalPolicyEdit) async throws -> ApprovalPolicySnapshot
    let preview: @MainActor (ApprovalPolicyPreviewRequest) async throws -> ApprovalPolicyPreview
}

struct ApprovalPolicyRow: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var rule: ApprovalPolicyRule

    init(rule: ApprovalPolicyRule) {
        id = UUID()
        self.rule = rule
    }
}

struct ApprovalPolicySavePlan: Identifiable, Equatable {
    let id = UUID()
    let target: ApprovalPolicyTarget
    let source: String?
    let edit: ApprovalPolicyEdit
    let changes: [String]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

struct ApprovalPolicyEditorDraft: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var rule: ApprovalPolicyRule
    let rowID: UUID?
    let source: String?

    var hostText: String
    var tagText: String
    var ttlText: String

    init(rule: ApprovalPolicyRule, rowID: UUID?, source: String?) {
        id = UUID()
        self.rule = rule
        self.rowID = rowID
        self.source = source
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
            guard let seconds = UInt64(ttl), seconds > 0,
                  source?.hasSuffix(".toml") != true || seconds <= UInt64(Int64.max) else { return nil }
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

@MainActor
@Observable
final class ApprovalPolicyStore {
    enum Status: Equatable {
        case saved, currentMatches, unchanged, conflict, changedTarget, awaitingRecoverySource, unknown, error(String)

        var message: String {
            switch self {
            case .saved: L("策略已保存，并已从服务重新读取。")
            case .currentMatches: L("已重新读取策略，当前内容与提交的草稿一致。")
            case .unchanged: L("服务仍返回保存前的版本。检查草稿后可再次确认保存。")
            case .conflict: L("服务端策略已改变。草稿仍保留。请核对服务端版本后重新编辑。")
            case .changedTarget: L("服务已变化。草稿仍保留。请刷新并核对当前服务。")
            case .awaitingRecoverySource: L("已恢复审批草稿。读取原策略文件的当前版本后才可保存。")
            case .unknown: L("策略写入结果待确认。刷新只会读取当前策略。")
            case .error(let detail): detail
            }
        }
    }

    var tab: ApprovalReviewTab = .mode
    var selected: UUID?
    var editor: ApprovalPolicyEditorDraft?
    private(set) var snapshot: ApprovalPolicySnapshot?
    private(set) var rows: [ApprovalPolicyRow] = []
    private(set) var status: Status?
    private(set) var external: ApprovalPolicySnapshot?
    private(set) var busy = false
    private(set) var writing = false
    private(set) var boundTarget: ApprovalPolicyTarget?
    private(set) var pending: ApprovalPolicySavePlan?
    private var conflicted = false
    private var recoveredDirectory: String?
    private var recoveredRemoteOrigin: String?
    private var unconfirmed: ApprovalPolicySavePlan?

    var rules: [ApprovalPolicyRule] { rows.map(\.rule) }
    var dirty: Bool { snapshot.map { $0.rules != rules } ?? false }
    var isDirtyOrWriting: Bool { dirty || editor != nil || writing || unconfirmed != nil }
    var canDiscardInMemory: Bool { !busy && unconfirmed == nil && snapshot != nil }
    var selectedIndex: Int? { rows.firstIndex { $0.id == selected } }
    var canRestoreWorkDraft: Bool { !busy && !isDirtyOrWriting }

    var workDraft: ApprovalPolicyWorkDraft? {
        guard isDirtyOrWriting, let snapshot, snapshot.revision != nil,
              let directory = boundTarget?.directory ?? recoveredDirectory else { return nil }
        return ApprovalPolicyWorkDraft(directory: directory, snapshot: snapshot, rows: rows,
                                       selected: selected, editor: editor,
                                       remoteOrigin: boundTarget?.recoveryOrigin ?? recoveredRemoteOrigin)
    }

    func restore(_ draft: ApprovalPolicyWorkDraft) {
        snapshot = draft.snapshot
        rows = draft.rows
        selected = draft.selected
        editor = draft.editor
        boundTarget = nil
        recoveredDirectory = draft.directory
        recoveredRemoteOrigin = draft.remoteOrigin
        pending = nil
        external = nil
        conflicted = false
        status = .awaitingRecoverySource
        tab = .policies
    }

    func canEdit(_ target: ApprovalPolicyTarget?) -> Bool {
        target != nil && target == boundTarget && target?.editorSupported == true
            && snapshot?.revision != nil && !busy
    }

    func canSave(_ target: ApprovalPolicyTarget?) -> Bool {
        canEdit(target) && dirty && !conflicted && unconfirmed == nil
    }

    func connectionChanged(_ target: ApprovalPolicyTarget?) {
        guard target != boundTarget else { return }
        pending = nil
        if isDirtyOrWriting, recoveredDirectory == nil { status = .changedTarget }
    }

    /// Explicit fresh reads are also the only recovery path for an ambiguous write.
    func reload(_ client: ApprovalPolicyClient, discardingDraft: Bool = false) async {
        guard !busy, client.isCurrent() else { return }
        pending = nil
        busy = true
        defer { busy = false }
        do {
            let fresh = try await client.read()
            guard client.isCurrent() else { status = .changedTarget; return }
            if discardingDraft || !isDirtyOrWriting {
                adopt(fresh, target: client.target)
                status = nil
            } else {
                reconcile(fresh, on: client.target)
            }
        } catch {
            status = client.isCurrent() ? (unconfirmed == nil ? .error(error.localizedDescription) : .unknown)
                : .changedTarget
        }
    }

    func update(_ rule: ApprovalPolicyRule, id: UUID?) {
        if let id {
            guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].rule = rule
        } else {
            let row = ApprovalPolicyRow(rule: rule)
            rows.append(row)
            selected = row.id
        }
        pending = nil
    }

    func removeSelected() {
        guard let index = selectedIndex else { return }
        rows.remove(at: index)
        selected = rows.isEmpty ? nil : rows[min(index, rows.count - 1)].id
        pending = nil
    }

    func moveSelected(_ offset: Int) {
        guard let index = selectedIndex, rows.indices.contains(index + offset) else { return }
        rows.swapAt(index, index + offset)
        pending = nil
    }

    func discardInMemory() {
        guard canDiscardInMemory, let snapshot else { return }
        if let boundTarget, !conflicted {
            adopt(snapshot, target: boundTarget)
        } else {
            self.snapshot = nil
            rows = []
            selected = nil
            editor = nil
            boundTarget = nil
            conflicted = false
            recoveredDirectory = nil
            recoveredRemoteOrigin = nil
            external = nil
            pending = nil
        }
        status = nil
    }

    func makePlan(_ target: ApprovalPolicyTarget?) {
        guard let target, canSave(target), let snapshot, let revision = snapshot.revision else { return }
        let original = snapshot.rules
        let changes = Self.changes(from: original, to: rules)
        pending = ApprovalPolicySavePlan(target: target, source: snapshot.source,
                                         edit: ApprovalPolicyEdit(revision: revision, rules: rules),
                                         changes: changes)
    }

    func cancelPlan() { pending = nil }

    /// Preflight and post-save reads use the same current target as the reviewed plan.
    /// A competing writer after the preflight is rejected using the document revision.
    func save(_ plan: ApprovalPolicySavePlan, using client: ApprovalPolicyClient) async {
        guard canSave(client.target), pending == plan, client.target == plan.target,
              client.isCurrent(), rules == plan.edit.rules else { return }
        pending = nil
        busy = true
        defer { busy = false; writing = false }

        do {
            let before = try await client.read()
            guard client.isCurrent() else { status = .changedTarget; return }
            guard before.source == plan.source, before.revision == plan.edit.revision else {
                conflicted = true
                external = before
                status = .conflict
                return
            }
        } catch {
            status = client.isCurrent() ? .error(error.localizedDescription) : .changedTarget
            return
        }

        writing = true
        do {
            let receipt = try await client.write(plan.edit)
            unconfirmed = plan
            guard client.isCurrent() else { status = .changedTarget; return }
            let fresh = try await client.read()
            guard client.isCurrent() else { status = .changedTarget; return }
            if fresh.revision == receipt.revision && fresh.matches(source: plan.source, rules: plan.edit.rules) {
                adopt(fresh, target: client.target)
                status = .saved
            } else {
                reconcile(fresh, on: client.target)
            }
        } catch let error as DaemonError where error.status == 409 && unconfirmed == nil {
            conflicted = true
            guard client.isCurrent(), error.code != "approval_instance_changed" else {
                status = .changedTarget
                return
            }
            // Clear permission to save until the conflicting version has been read.
            if let current = try? await client.read(), client.isCurrent() { external = current }
            status = .conflict
        } catch let error as DaemonError where error.kind == .response && unconfirmed == nil {
            status = client.isCurrent() ? .error(error.localizedDescription) : .changedTarget
        } catch {
            unconfirmed = plan
            guard client.isCurrent() else { status = .changedTarget; return }
            status = .unknown
            if let fresh = try? await client.read(), client.isCurrent() { reconcile(fresh, on: client.target) }
        }
    }

    private func reconcile(_ fresh: ApprovalPolicySnapshot, on target: ApprovalPolicyTarget) {
        guard target.directory == (boundTarget?.directory ?? recoveredDirectory),
              target.recoveryOrigin == (boundTarget?.recoveryOrigin ?? recoveredRemoteOrigin) else {
            conflicted = true
            external = fresh
            status = .changedTarget
            return
        }
        guard target.editorSupported else {
            conflicted = true
            external = fresh
            status = .changedTarget
            return
        }
        if let plan = unconfirmed, fresh.revision != plan.edit.revision,
           fresh.matches(source: plan.source, rules: plan.edit.rules),
           snapshot?.matches(source: plan.source, rules: plan.edit.rules) == false {
            adopt(fresh, target: target)
            status = .currentMatches
        } else if fresh.source == snapshot?.source && fresh.revision == snapshot?.revision {
            status = unconfirmed == nil ? nil : .unchanged
            unconfirmed = nil
            conflicted = false
            external = nil
            boundTarget = target
            recoveredDirectory = nil
            recoveredRemoteOrigin = nil
        } else {
            conflicted = true
            external = fresh
            status = .conflict
        }
    }

    private func adopt(_ value: ApprovalPolicySnapshot, target: ApprovalPolicyTarget) {
        snapshot = value
        rows = value.rules.map { ApprovalPolicyRow(rule: $0) }
        selected = rows.first?.id
        editor = nil
        boundTarget = target
        recoveredDirectory = nil
        recoveredRemoteOrigin = nil
        conflicted = false
        external = nil
        unconfirmed = nil
        pending = nil
    }

    static func changes(from previous: [ApprovalPolicyRule], to next: [ApprovalPolicyRule]) -> [String] {
        let oldPositions = Dictionary(previous.enumerated().compactMap { index, row in
            row.origin.map { ($0, index) }
        }, uniquingKeysWith: { first, _ in first })
        let retained = Set(next.compactMap(\.origin))
        var lines = previous.enumerated().compactMap { index, row in
            row.origin.map { retained.contains($0) } == true ? nil
                : L("删除第 \(index + 1) 条：\(row.policy.name)")
        }
        for (index, row) in next.enumerated() {
            let position = index + 1
            guard let origin = row.origin, let oldIndex = oldPositions[origin] else {
                lines.append(L("新增第 \(position) 条：\(row.policy.name)"))
                continue
            }
            let old = previous[oldIndex]
            if old.policy.name != row.policy.name {
                lines.append(L("重命名：\(old.policy.name) → \(row.policy.name)"))
            }
            let before = old.policy
            let after = row.policy
            if before.hosts != after.hosts || before.tags != after.tags || before.minRisk != after.minRisk
                || before.commandPattern != after.commandPattern || before.ttlSecs != after.ttlSecs
                || before.requiresApproval != after.requiresApproval {
                lines.append(L("修改匹配条件或审批结果：\(after.name)"))
                lines.append(L("原条件：\(approvalPolicyConditions(before))"))
                lines.append(L("新条件：\(approvalPolicyConditions(after))"))
            }
            if old.enabled != row.enabled {
                lines.append(row.enabled ? L("启用：\(row.policy.name)") : L("停用：\(row.policy.name)"))
            }
            if oldIndex != index {
                lines.append(L("移动：\(row.policy.name)（第 \(oldIndex + 1) 条 → 第 \(position) 条）"))
            }
        }
        return lines
    }
}

func approvalPolicyRisk(_ risk: String) -> String {
    switch risk {
    case "low": L("低风险")
    case "medium": L("中风险")
    case "high": L("高风险")
    case "blocked": L("阻止")
    default: risk
    }
}

func approvalPolicyConditions(_ rule: ApprovalPolicy) -> String {
    var details: [String] = [rule.requiresApproval ? L("需要审批") : L("自动通过审批")]
    if !rule.hosts.isEmpty { details.append(L("主机：\(rule.hosts.joined(separator: ", "))")) }
    if !rule.tags.isEmpty { details.append(L("标签：\(rule.tags.joined(separator: ", "))")) }
    if let risk = rule.minRisk { details.append(L("最低风险：\(approvalPolicyRisk(risk))")) }
    if let pattern = rule.commandPattern { details.append(L("命令：\(pattern)")) }
    if let ttl = rule.ttlSecs { details.append(L("有效期：\(ttl) 秒")) }
    return details.joined(separator: " · ")
}
