import CoreGraphics
import Foundation

struct RegisteredNotificationScope: Hashable, Sendable {
    let service: String
    let registry: String
    let daemonInstance: UUID
    let workspaceInstance: UUID
    let hostRevision: UUID
    let accessEpoch: UUID
}

enum RegisteredNotificationIssue: LocalizedError, Equatable {
    case changedService, changedAccess, unavailable, locked, busy, gone, duplicate

    var errorDescription: String? {
        switch self {
        case .changedService: L("通知所属的登记服务或实例已变化。")
        case .changedAccess: L("通知所属登记服务的权限已变化。")
        case .unavailable: L("无法核对这条登记服务通知。")
        case .locked: L("请先解锁 macOS，再查看登记服务通知。")
        case .busy: L("请先处理当前确认或草稿，再查看登记服务通知。")
        case .duplicate: L("这条通知的快捷操作已打开，请在应用内核对。")
        case .gone: L("通知对应的记录已不在列表中（可能已被处理、过期或已被淘汰）。")
        }
    }
}

struct RegisteredNotificationRefusal: Equatable {
    let id = UUID()
    let issue: RegisteredNotificationIssue
}

enum RegisteredNotificationSession {
    static func requireUnlocked() throws {
        let state = CGSessionCopyCurrentDictionary() as? [String: Any]
        try requireUnlocked(onConsole: state?[kCGSessionOnConsoleKey as String] as? Bool,
                            locked: state?["CGSSessionScreenIsLocked"] as? Bool)
    }

    static func requireUnlocked(onConsole: Bool?, locked: Bool?) throws {
        guard onConsole == true, locked != true else { throw RegisteredNotificationIssue.locked }
    }
}

extension RegisteredNotificationScope {
    func requireCurrent(_ current: Self?, presented: Bool, available: Bool, permitted: Bool) throws {
        guard presented, let current, service == current.service, registry == current.registry,
              daemonInstance == current.daemonInstance, workspaceInstance == current.workspaceInstance,
              hostRevision == current.hostRevision else { throw RegisteredNotificationIssue.changedService }
        guard available else { throw RegisteredNotificationIssue.unavailable }
        guard permitted, accessEpoch == current.accessEpoch else { throw RegisteredNotificationIssue.changedAccess }
    }
}

extension RegisteredNotificationIssue {
    static func verificationFailure(_ error: any Error) -> Self {
        if let issue = error as? Self { return issue }
        let daemon = error as? DaemonError
        switch daemon?.code {
        case "remote_instance_changed", "remote_registry_changed", "approval_instance_changed":
            return .changedService
        default:
            return daemon?.status == 401 || daemon?.status == 403 ? .changedAccess : .unavailable
        }
    }
}

enum RegisteredNotificationApproval {
    static func pending(route: SystemNotifier.Route, in rows: [Approval], busy: Set<String> = [],
                        uncertain: Set<String> = [], now: Date = .now) throws -> Approval {
        let matching = rows.filter { $0.id == route.id }
        guard matching.count == 1, let request = matching.first,
              route.host == nil || request.host == route.host else { throw RegisteredNotificationIssue.gone }
        switch ApprovalEligibility.of(id: route.id, in: matching, busy: busy, uncertain: uncertain, now: now) {
        case .ready: return request
        case .busy, .uncertain: throw RegisteredNotificationIssue.busy
        default: throw RegisteredNotificationIssue.gone
        }
    }
}
