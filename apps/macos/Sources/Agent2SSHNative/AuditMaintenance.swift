import Darwin
import Foundation
import Observation

extension Notification.Name {
    static let auditMaintenanceDidChange = Notification.Name("Agent2SSH.auditMaintenanceDidChange")
}

enum AuditMaintenanceAction: String, Encodable {
    case rotate, clear

    var title: String {
        switch self {
        case .rotate: L("手动轮转审计")
        case .clear: L("清空全部审计")
        }
    }

    var confirmationTitle: String {
        switch self {
        case .rotate: L("确认轮转")
        case .clear: L("确认清空全部审计")
        }
    }

    var impact: String {
        switch self {
        case .rotate:
            L("将活动审计归档为 audit.jsonl.1，保留最近 10 个归档，超出的最旧归档会被删除。查询仅显示新的活动审计。")
        case .clear:
            L("永久清空活动审计和所有编号归档。当前筛选条件和所选行不会限制清空范围。")
        }
    }

    func result(changed: Bool) -> String {
        switch (self, changed) {
        case (.rotate, true): L("活动审计已轮转。")
        case (.rotate, false): L("活动审计为空，无需轮转。")
        case (.clear, true): L("活动审计和编号归档已清空。")
        case (.clear, false): L("没有可清空的审计记录。")
        }
    }
}

struct AuditMaintenancePlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let action: AuditMaintenanceAction
    let configDirectory: String
    let revision: UUID
    let workspaceInstance: UUID
    var remoteService: String? = nil

    // Match the CLI's std::fs::canonicalize, including /private/tmp. Foundation
    // standardizes it back to /tmp, which is not the literal confirmed path.
    static func canonicalDirectory(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    var arguments: [String] {
        ["audit-maintenance", action.rawValue, "--expected-config-dir", configDirectory, "--confirm", "--json"]
    }
}

struct RemoteAuditMaintenanceRequest: Encodable, Sendable {
    let action: AuditMaintenanceAction
    let expectedConfigDir: String
    let confirm = true
}

struct AuditMaintenanceReply: Decodable, Sendable {
    let ok: Bool
    let changed: Bool
}

@MainActor @Observable
final class AuditMaintenanceController {
    private(set) var plan: AuditMaintenancePlan?
    private(set) var busy = false
    private(set) var notice: String?
    private(set) var failed = false

    func prepare(_ plan: AuditMaintenancePlan) {
        guard !busy, self.plan == nil else { return }
        notice = nil
        failed = false
        self.plan = plan
    }

    func cancel() { plan = nil }

    func confirm(_ id: UUID, apply: @MainActor (AuditMaintenancePlan) async throws -> AuditMaintenanceReply) async {
        guard !busy, let plan, plan.id == id else { return }
        self.plan = nil
        busy = true
        defer { busy = false }
        do {
            let reply = try await apply(plan)
            notice = plan.action.result(changed: reply.changed)
        } catch let error as DaemonError where error.kind == .resultUnknown {
            failed = true
            notice = L("审计操作结果待确认。请核对已刷新的记录和归档文件，再决定是否重新操作。")
        } catch {
            failed = true
            notice = error.localizedDescription
        }
    }
}
