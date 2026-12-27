import Foundation

enum RemoteHostConnectionStatus: Equatable {
    case unretained
    case automatic(String)
    case unhealthy
    case reconnecting
    case retained

    init(_ connection: Connection) {
        if connection.reconnecting {
            self = .reconnecting
        } else if connection.connected || connection.state == "recovery_failed" {
            self = connection.healthy ? .retained : .unhealthy
        } else if let reuse = connection.autoReuse {
            self = .automatic(reuse.state)
        } else {
            self = .unretained
        }
    }

    var rank: Int {
        switch self {
        case .unretained: 0
        case .automatic: 1
        case .unhealthy: 2
        case .reconnecting: 3
        case .retained: 4
        }
    }

    var title: String {
        switch self {
        case .unretained: L("未建立保持连接")
        case .automatic("connecting"): L("自动复用 · 正在连接")
        case .automatic("active"): L("自动复用 · 使用中")
        case .automatic("idle"): L("自动复用 · 空闲")
        case .automatic: L("自动复用")
        case .unhealthy: L("保持连接异常")
        case .reconnecting: L("正在重连")
        case .retained: L("已保持连接")
        }
    }
}

struct RemoteConnectionSnapshot {
    struct Scope: Equatable {
        let service: String
        let instance: UUID
        let revision: UUID
        let routes: [String: RemoteEditorRoutePayload]
    }

    struct Read: Equatable {
        let id = UUID()
        let scope: Scope
    }

    enum State: Equatable {
        case unknown
        case offline
        case permissionRequired
        case unsupported
        case unavailable
        case loaded([String: RemoteHostConnectionStatus])

        var summary: String? {
            switch self {
            case .unknown: L("正在确认连接状态…")
            case .offline: L("服务离线，连接状态未知。")
            case .permissionRequired: L("查看连接状态需要完整登记和管理员令牌。")
            case .unsupported: L("连接状态需要两端 daemon 支持远程管理。")
            case .unavailable: L("暂时无法读取连接状态。")
            case .loaded: nil
            }
        }

        var statuses: [String: RemoteHostConnectionStatus] {
            if case .loaded(let statuses) = self { return statuses }
            return [:]
        }

        static func accessIssue(proxySupported: Bool, peerSupported: Bool, permitted: Bool?) -> Self? {
            guard proxySupported, peerSupported, let permitted else { return .unsupported }
            return permitted ? nil : .permissionRequired
        }

        init(failure: any Error) {
            let error = failure as? DaemonError
            switch (error?.code, error?.status) {
            case ("remote_unavailable", _): self = .offline
            case ("remote_workflow_management_unsupported", _),
                 ("remote_workflow_unsupported", _), (_, 404), (_, 405), (_, 501): self = .unsupported
            case ("remote_workflow_scoped", _), (_, 401), (_, 403): self = .permissionRequired
            default: self = .unavailable
            }
        }
    }

    private(set) var state: State = .unknown
    private var pending: Read?

    mutating func begin(_ scope: Scope) -> Read? {
        guard pending == nil else { return nil }
        let read = Read(scope: scope)
        pending = read
        return read
    }

    mutating func invalidate() {
        pending = nil
        state = .unknown
    }

    @discardableResult
    mutating func finish(_ read: Read, current: Scope?, result: Result<[Connection], any Error>) -> Bool {
        guard read == pending else { return false }
        pending = nil
        guard read.scope == current else { return false }
        switch result {
        case .success(let connections):
            // The daemon normally returns one row per configured host. A missing
            // or ambiguous row cannot establish that an alias is disconnected.
            let rows = Dictionary(grouping: connections, by: \.host)
            let statuses = rows.reduce(into: [String: RemoteHostConnectionStatus]()) { result, entry in
                guard read.scope.routes[entry.key] != nil, entry.value.count == 1,
                      let connection = entry.value.first else { return }
                result[entry.key] = RemoteHostConnectionStatus(connection)
            }
            state = .loaded(statuses)
        case .failure(let error):
            state = State(failure: error)
        }
        return true
    }
}
