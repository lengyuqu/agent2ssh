import Foundation

/// The six summaries the activity page's overview segment presents. Each card
/// uses workspace snapshots. Executions and audit anomalies share a dedicated
/// bounded query, independent of the review page's filters.
enum OverviewKind: String, CaseIterable, Identifiable, Sendable {
    case hosts, approvals, anomalies, executions, credentials, daemon

    var id: String { rawValue }
    var title: String {
        switch self {
        case .hosts: L("主机与连接")
        case .approvals: L("待审批事项")
        case .anomalies: L("异常与失败")
        case .executions: L("最近执行与审计")
        case .credentials: L("凭据状态")
        case .daemon: L("daemon 运行状态")
        }
    }
    var systemImage: String {
        switch self {
        case .hosts: "server.rack"
        case .approvals: "checkmark.shield"
        case .anomalies: "exclamationmark.triangle"
        case .executions: "terminal"
        case .credentials: "key"
        case .daemon: "bolt.horizontal.circle"
        }
    }
}

/// What a card can be clicked through to. The host maps these onto existing
/// pages and panels; nothing here opens a new window or starts a connection.
enum OverviewRoute: String, Equatable, Sendable {
    case hosts, approvals, anomalies, audit, tunnels, credentials, diagnostics, topology
}

/// A card's data state. `offline` means the daemon is unreachable and this is
/// the last valid snapshot; `unknown` means no trustworthy value exists yet.
enum OverviewCardState: Equatable, Sendable {
    case loading
    case ready
    case empty
    case offline
    case unknown(String)
    case failed(String)
}

struct OverviewCard: Identifiable, Equatable, Sendable {
    let kind: OverviewKind
    let value: String
    let detail: String
    let state: OverviewCardState
    /// The time window and limit when the number comes from a bounded sample.
    let scope: String?
    let route: OverviewRoute
    let actionTitle: String

    var id: OverviewKind { kind }
}

struct OverviewSnapshot: Equatable, Sendable {
    let cards: [OverviewCard]
    let online: Bool
    let generatedAt: Date?

    func card(_ kind: OverviewKind) -> OverviewCard? { cards.first { $0.kind == kind } }
}

/// Plain inputs, so the summary arithmetic is testable without a daemon.
struct OverviewInputs {
    var available = false
    var hostsLoaded = false
    var hostsReadError: String?
    var hosts: [Host] = []
    var connections: [Connection] = []
    var openTerminalCount = 0
    var eventStreamOnline = false
    var pendingApprovals = 0
    var resolvedApprovals = 0
    var tunnels: [Tunnel] = []
    var tunnelsLoaded = false
    var gate: Gate?
    var audit: OverviewAuditSample?
    var auditWindow: OverviewAuditWindow?
    var auditLoading = false
    var auditError: String?
    var credentialsSupported = false
    var credentialStatus: CredentialStatus?
    var credentialReadFailed = false
    var daemonVersion: String?
    var daemonPID: Int?
    var syncedAt: Date?
    var lastOnlineAt: Date?
}

enum OverviewModel {
    /// Builds the six cards. Every count is derived from the same snapshot the
    /// rest of the app reads; no card ever turns "no active connection" into
    /// "offline" for a host, and no connection is attempted here.
    @MainActor
    static func snapshot(_ workspace: Workspace) -> OverviewSnapshot {
        var inputs = OverviewInputs()
        inputs.available = workspace.available
        inputs.hostsLoaded = workspace.hostsLoaded
        inputs.hostsReadError = workspace.hostsReadError
        inputs.hosts = workspace.hosts
        inputs.connections = workspace.connections
        inputs.openTerminalCount = workspace.topologyTerminalCounts.values.reduce(0, +)
        inputs.eventStreamOnline = workspace.eventStreamOnline
        inputs.pendingApprovals = workspace.approvals.count
        inputs.resolvedApprovals = workspace.review.resolved.count
        inputs.tunnels = workspace.tunnels.tunnels
        inputs.tunnelsLoaded = workspace.tunnels.loaded
        inputs.gate = workspace.gate
        inputs.audit = workspace.overviewAudit.sample
        inputs.auditWindow = workspace.overviewAudit.requestedWindow
        inputs.auditLoading = workspace.overviewAudit.loading
        inputs.auditError = workspace.overviewAudit.error
        inputs.credentialsSupported = workspace.credentials.supported
        inputs.credentialStatus = workspace.credentials.status
        inputs.credentialReadFailed = workspace.credentials.unlockMessage != nil && workspace.credentials.status == nil
        inputs.daemonVersion = workspace.daemonVersion
        inputs.daemonPID = workspace.daemonPID
        inputs.syncedAt = workspace.syncedAt
        inputs.lastOnlineAt = workspace.lastOnlineAt
        return build(inputs)
    }

    static func build(_ inputs: OverviewInputs) -> OverviewSnapshot {
        OverviewSnapshot(cards: [
            hostsCard(inputs),
            approvalsCard(inputs),
            anomaliesCard(inputs),
            executionsCard(inputs),
            credentialsCard(inputs),
            daemonCard(inputs)
        ], online: inputs.available, generatedAt: inputs.syncedAt ?? inputs.lastOnlineAt)
    }

    // MARK: Cards

    private static func hostsCard(_ inputs: OverviewInputs) -> OverviewCard {
        let connected = inputs.connections.filter { $0.connected && $0.healthy }
        let reconnecting = inputs.connections.filter { $0.reconnecting }
        let withError = inputs.connections.filter { $0.lastError != nil }
        let terminals = inputs.openTerminalCount
        var detail = L("保持连接 \(connected.count) 台 · 重连中 \(reconnecting.count) 台 · 终端会话 \(terminals) 个")
        if !withError.isEmpty { detail += L(" · 最近出错 \(withError.count) 台") }
        // A host with no active connection is simply not connected; it is never
        // reported as offline. "离线" belongs to the daemon, not to a host.
        detail += L("。未连接的主机不计为异常。")
        let state: OverviewCardState
        let value: String
        if !inputs.available {
            value = inputs.hostsLoaded ? L("\(inputs.hosts.count) 台主机") : L("未知")
            detail = inputs.hostsLoaded ? L("离线 · 最后快照：\(detail)") : L("离线，尚未取得主机快照。")
            state = .offline
        } else if let error = inputs.hostsReadError, !error.isEmpty {
            value = L("读取失败")
            detail = error
            state = .failed(error)
        } else if !inputs.hostsLoaded {
            value = L("读取中…")
            state = .loading
        } else if inputs.hosts.isEmpty {
            value = L("0 台主机")
            detail = L("尚未配置主机。")
            state = .empty
        } else {
            value = L("\(inputs.hosts.count) 台主机")
            state = .ready
        }
        return OverviewCard(kind: .hosts, value: value, detail: detail, state: state,
                            scope: nil, route: .hosts, actionTitle: L("查看主机"))
    }

    private static func approvalsCard(_ inputs: OverviewInputs) -> OverviewCard {
        let pending = inputs.pendingApprovals
        let value = L("\(pending) 条待审批")
        var detail = L("最近已处理 \(inputs.resolvedApprovals) 条（本次快照）")
        if inputs.gate?.paused == true { detail += L(" · 执行已暂停") }
        let state: OverviewCardState
        if !inputs.available {
            detail = L("离线 · 最后快照：\(detail)")
            state = .offline
        } else if pending == 0 {
            state = .empty
            detail += L("。没有等待决定的请求。")
        } else {
            state = .ready
        }
        return OverviewCard(kind: .approvals, value: value, detail: detail, state: state,
                            scope: nil, route: .approvals, actionTitle: L("查看待审批"))
    }

    private static func anomaliesCard(_ inputs: OverviewInputs) -> OverviewCard {
        let audit = !inputs.auditLoading && inputs.auditError == nil ? inputs.audit : nil
        let failedAudit = audit?.failed ?? 0
        let failedTunnels = inputs.tunnels.filter { $0.stats?.state.isFailure == true || $0.stats?.state == .error }
        let brokenConnections = inputs.connections.filter { $0.lastError != nil || $0.reconnecting }
        var parts: [String] = []
        if failedAudit > 0 { parts.append(L("审计中失败执行 \(failedAudit) 条")) }
        if !failedTunnels.isEmpty { parts.append(L("隧道失败 \(failedTunnels.count) 条")) }
        if !brokenConnections.isEmpty { parts.append(L("连接异常 \(brokenConnections.count) 条")) }
        if inputs.gate?.paused == true { parts.append(L("执行开关已暂停")) }
        let total = failedAudit + failedTunnels.count + brokenConnections.count + (inputs.gate?.paused == true ? 1 : 0)
        let state: OverviewCardState
        let value: String
        let detail: String
        if !inputs.available {
            value = L("离线")
            detail = L("daemon 离线，异常状态无法确认。")
            state = .offline
        } else if audit == nil && !inputs.tunnelsLoaded {
            value = L("未知")
            detail = L("审计与隧道状态尚未读取。")
            state = .unknown(L("尚未读取"))
        } else if total == 0 {
            value = L("未发现异常")
            detail = audit == nil ? L("仅检查了已载入的隧道与连接状态。") : L("基于已载入的审计记录、隧道与连接状态。")
            state = .empty
        } else {
            value = L("\(total) 项")
            detail = parts.joined(separator: " · ")
            state = .ready
        }
        return OverviewCard(kind: .anomalies, value: value, detail: detail, state: state,
                            scope: audit?.scope,
                            route: .anomalies, actionTitle: L("查看审计"))
    }

    private static func executionsCard(_ inputs: OverviewInputs) -> OverviewCard {
        let value: String
        let detail: String
        let state: OverviewCardState
        let scope: String?
        if !inputs.available && inputs.audit == nil {
            value = L("离线")
            detail = L("daemon 离线，尚未取得审计记录。")
            scope = nil
            state = .offline
        } else if inputs.available, let error = inputs.auditError {
            value = L("读取失败")
            detail = error
            scope = inputs.auditWindow.map(OverviewAuditSample.scope(for:))
            state = .failed(error)
        } else if inputs.available && inputs.auditLoading {
            value = L("读取中…")
            detail = L("正在查询过去 24 小时的审计记录。")
            scope = inputs.auditWindow.map(OverviewAuditSample.scope(for:))
            state = .loading
        } else if let audit = inputs.audit {
            value = L("\(audit.count) 条记录")
            var outcomes = [L("执行成功 \(audit.succeeded)"), L("执行失败 \(audit.failed)")]
            if audit.otherExecutions > 0 { outcomes.append(L("其他执行结果 \(audit.otherExecutions)")) }
            let summary = outcomes.joined(separator: " · ")
            detail = inputs.available ? summary : L("离线 · 最后快照：\(summary)")
            scope = audit.scope
            state = inputs.available ? (audit.count == 0 ? .empty : .ready) : .offline
        } else {
            value = L("尚未读取")
            detail = L("刷新概览以读取过去 24 小时的审计记录。")
            scope = nil
            state = .unknown(L("尚未读取"))
        }
        return OverviewCard(kind: .executions, value: value, detail: detail, state: state,
                            scope: scope, route: .audit, actionTitle: L("打开审计"))
    }

    private static func credentialsCard(_ inputs: OverviewInputs) -> OverviewCard {
        let value: String
        let detail: String
        let state: OverviewCardState
        if !inputs.credentialsSupported {
            value = inputs.available ? L("此 daemon 不支持") : L("未知")
            detail = inputs.available ? L("daemon 未声明 secrets.unlock；凭据状态不可查询。") : L("离线，凭据状态未知。")
            state = inputs.available ? .unknown(L("未声明 secrets.unlock")) : .offline
        } else if let status = inputs.credentialStatus {
            value = status.label
            // The summary never names passwords, keys or tokens — only the
            // lock state and whether automatic encryption is in use.
            var rows = [L("自动加密：\(status.automatic == true ? L("是") : L("否"))")]
            rows.append(L("已初始化：\(status.initialized ? L("是") : L("否"))"))
            detail = rows.joined(separator: " · ")
            state = inputs.available ? (status.ready ? .ready : .empty) : .offline
            if !inputs.available { return OverviewCard(kind: .credentials, value: value, detail: L("离线 · 最后状态"), state: .offline, scope: nil, route: .credentials, actionTitle: L("查看凭据")) }
        } else if inputs.credentialReadFailed || !inputs.available {
            value = L("尚未确认")
            detail = L("凭据状态暂时无法确认，可打开凭据页重试。")
            state = inputs.available ? .unknown(L("读取失败")) : .offline
        } else {
            value = L("读取中…")
            detail = L("正在查询凭据库状态。")
            state = .loading
        }
        return OverviewCard(kind: .credentials, value: value, detail: detail, state: state,
                            scope: nil, route: .credentials, actionTitle: L("查看凭据"))
    }

    private static func daemonCard(_ inputs: OverviewInputs) -> OverviewCard {
        let value: String
        let detail: String
        let state: OverviewCardState
        if inputs.available {
            value = L("运行中") + (inputs.daemonVersion.map { " · \($0)" } ?? "")
            var parts: [String] = []
            if let pid = inputs.daemonPID { parts.append("PID \(pid)") }
            parts.append(inputs.eventStreamOnline ? L("事件流在线") : L("事件流离线"))
            if let sync = inputs.syncedAt { parts.append(L("最近同步 \(OverviewModel.time(sync))")) }
            detail = parts.joined(separator: " · ")
            state = inputs.eventStreamOnline ? .ready : .failed(L("事件流离线"))
        } else {
            value = L("离线")
            if let last = inputs.lastOnlineAt {
                detail = L("最后一次在线：\(OverviewModel.time(last))")
            } else {
                detail = L("尚未连接到本地 daemon。")
            }
            state = .offline
        }
        return OverviewCard(kind: .daemon, value: value, detail: detail, state: state,
                            scope: nil, route: .diagnostics, actionTitle: L("打开诊断"))
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }
}
