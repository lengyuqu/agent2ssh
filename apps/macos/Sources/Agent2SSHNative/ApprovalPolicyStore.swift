import Foundation
import Observation

enum ApprovalReviewTab: String, CaseIterable {
    case mode, policies, preview

    var title: String {
        switch self {
        case .mode: L("模式")
        case .policies: L("审批策略")
        case .preview: L("审批检查")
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

struct ApprovalPolicySnapshot: Decodable, Equatable, Sendable {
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
}

struct ApprovalPolicyClient {
    let target: ApprovalPolicyTarget
    let isCurrent: @MainActor () -> Bool
    let read: @MainActor () async throws -> ApprovalPolicySnapshot
    let write: @MainActor (ApprovalPolicyEdit) async throws -> ApprovalPolicySnapshot
    let preview: @MainActor (ApprovalPolicyPreviewRequest) async throws -> ApprovalPolicyPreview
}

struct ApprovalPolicyRow: Identifiable, Equatable {
    let id = UUID()
    var rule: ApprovalPolicyRule
}

struct ApprovalPolicySavePlan: Identifiable, Equatable {
    let id = UUID()
    let target: ApprovalPolicyTarget
    let source: String?
    let edit: ApprovalPolicyEdit
    let changes: [String]

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

@MainActor
@Observable
final class ApprovalPolicyStore {
    enum Status: Equatable {
        case saved, currentMatches, unchanged, conflict, changedTarget, unknown, error(String)

        var message: String {
            switch self {
            case .saved: L("策略已保存，并已从服务重新读取。")
            case .currentMatches: L("已重新读取策略，当前内容与提交的草稿一致。")
            case .unchanged: L("服务仍返回保存前的版本。检查草稿后可再次确认保存。")
            case .conflict: L("服务端策略已改变。草稿仍保留；请核对服务端版本后重新编辑。")
            case .changedTarget: L("服务已变化。草稿仍保留；请刷新并核对当前服务。")
            case .unknown: L("策略写入结果待确认。刷新只会读取当前策略。")
            case .error(let detail): detail
            }
        }
    }

    var tab: ApprovalReviewTab = .mode
    var selected: UUID?
    private(set) var snapshot: ApprovalPolicySnapshot?
    private(set) var rows: [ApprovalPolicyRow] = []
    private(set) var status: Status?
    private(set) var external: ApprovalPolicySnapshot?
    private(set) var busy = false
    private(set) var writing = false
    private(set) var boundTarget: ApprovalPolicyTarget?
    private(set) var pending: ApprovalPolicySavePlan?
    private var conflicted = false
    private var unconfirmed: ApprovalPolicySavePlan?

    var rules: [ApprovalPolicyRule] { rows.map(\.rule) }
    var dirty: Bool { snapshot.map { $0.rules != rules } ?? false }
    var isDirtyOrWriting: Bool { dirty || writing || unconfirmed != nil }
    var selectedIndex: Int? { rows.firstIndex { $0.id == selected } }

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
        if dirty || unconfirmed != nil { status = .changedTarget }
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
            if discardingDraft || (!dirty && unconfirmed == nil) {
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
        guard !busy, let snapshot, let boundTarget, !conflicted, unconfirmed == nil else { return }
        adopt(snapshot, target: boundTarget)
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
            guard client.isCurrent() else { status = .changedTarget; return }
            // Clear permission to save until the conflicting version has been read.
            conflicted = true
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
        guard target.directory == boundTarget?.directory else {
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
        if let plan = unconfirmed, fresh.matches(source: plan.source, rules: plan.edit.rules) {
            adopt(fresh, target: target)
            status = .currentMatches
        } else if fresh.source == snapshot?.source && fresh.revision == snapshot?.revision {
            status = unconfirmed == nil ? nil : .unchanged
            unconfirmed = nil
            conflicted = false
            external = nil
            boundTarget = target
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
        boundTarget = target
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
