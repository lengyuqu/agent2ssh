import Foundation

/// One tunnel as `GET /forwards` reports it: the *rule*, not its live state.
///
/// `bindPort` is the port the rule was created with. A rule created with `0`
/// keeps that `0` forever — the port the OS actually picked is only ever
/// reported by `GET /forwards/stats` as `effectivePort`, and only while the
/// listener is live. Treating `bindPort` as "the port it is listening on" is
/// the mistake this type exists to prevent.
struct ForwardRule: Codable, Identifiable, Sendable, Equatable {
    enum Direction: String, Codable, Sendable, CaseIterable {
        case local, remote

        var title: String { self == .local ? L("本地转发") : L("远程转发") }
        var short: String { self == .local ? L("本地") : L("远程") }

        /// `-L` / `-R`, the shape people recognise from `ssh`.
        var flag: String { self == .local ? "-L" : "-R" }

        var summary: String {
            self == .local
                ? L("本机端口转发到远端目标（-L）")
                : L("远端端口转发回本机目标（-R）")
        }
    }

    let id: UUID
    let host: String
    let direction: Direction
    let bindPort: Int
    let targetHost: String
    let targetPort: Int
    let name: String?
    let groupId: String?
    /// The jump host captured with `?via=` at creation. Non-null replaces the
    /// host profile's own `jump_host` for this tunnel.
    let via: String?

    var label: String { name?.isEmpty == false ? name! : "\(host) \(direction.flag)" }
}

/// The five fields `POST /forwards` actually reads. `via` is deliberately not
/// here: the daemon reads it only from the query string.
struct ForwardAddRequest: Encodable, Sendable {
    let host: String
    let direction: ForwardRule.Direction
    let bindPort: Int
    let targetHost: String
    let targetPort: Int
}

/// One rule's live state from `GET /forwards/stats`.
///
/// Joined to `ForwardRule` by `id`, never by position: the daemon's response
/// order comes from an internal map and is not promised.
struct ForwardStats: Decodable, Sendable, Equatable {
    enum State: String, Decodable, Sendable {
        case starting, active, stopped, error, stoppingError = "stopping_error"

        var title: String {
            switch self {
            case .starting: L("正在启动")
            case .active: L("运行中")
            case .stopped: L("已停止")
            case .error: L("出错")
            case .stoppingError: L("停止时出错")
            }
        }

        /// Only a live listener can accept a connection. `starting` is a
        /// transition, not availability.
        var isLive: Bool { self == .active }

        var isFailure: Bool { self == .error || self == .stoppingError }
    }

    let id: UUID
    let host: String
    let state: State
    let connected: Bool
    /// True only when `state == .active && connected`. The daemon guarantees
    /// this; the client re-checks rather than trusting a single field.
    let listening: Bool
    let connections: Int
    let bytesTx: Int64
    let bytesRx: Int64
    /// The bound port, and **only** while `listening`. `null` after a stop even
    /// though the core remembers the last port, so a stopped rule can never be
    /// shown as reachable.
    let effectivePort: Int?
    var saved: SavedPolicy? = nil
    var configured: Bool? = nil
    var targetProbe: Probe? = nil

    struct SavedPolicy: Decodable, Sendable, Equatable {
        let autoStart: Bool
        let desiredRunning: Bool
    }

    struct Probe: Decodable, Sendable, Equatable {
        let reachable: Bool
        let checkedAt: String
        let error: String?
    }

    /// The port to show as "actually listening", or `nil`. Both conditions are
    /// required: a rule can report `effectivePort` history while not listening,
    /// and `listening` without a usable port is not something to advertise.
    var listeningPort: Int? {
        guard listening, state.isLive, let effectivePort, effectivePort > 0 else { return nil }
        return effectivePort
    }
}

/// A rule and its live state, which is what every row renders.
struct Tunnel: Identifiable, Sendable, Equatable {
    let rule: ForwardRule
    let stats: ForwardStats?
    /// True when this daemon answered `GET /forwards/stats` at all. Distinguishes
    /// "no statistics available on this daemon" from "this rule has none yet".
    let statsAvailable: Bool

    var id: UUID { rule.id }

    /// The state to display. Without a stats capability the rule is known to
    /// exist but its live state is not knowable, so it is reported as unknown
    /// rather than guessed as running or stopped.
    var state: ForwardStats.State? { stats?.state }
    var listeningPort: Int? { stats?.listeningPort }
    var connections: Int? { stats?.connections }
    var bytesTx: Int64? { stats?.bytesTx }
    var bytesRx: Int64? { stats?.bytesRx }

    /// Whether start/stop can be offered. They are rule operations and work on
    /// an older daemon too, but a rule whose state is unknown must not be shown
    /// as if a click would change something the client cannot see.
    var canToggle: Bool { stats != nil }

    var isRunning: Bool { stats?.state == .active }

    /// What the row says about the binding. `bindPort == 0` means the OS chose,
    /// so the requested port is never rendered as the live one.
    var bindingSummary: String {
        if let port = listeningPort {
            return L("监听 \(rule.bindPort == 0 ? L("自动分配") : L("已请求")) 端口 \(port)")
        }
        if rule.bindPort == 0 {
            return stats == nil ? L("绑定端口由 daemon 分配（状态未知）") : L("绑定端口由 daemon 分配（未监听）")
        }
        return L("绑定端口 \(rule.bindPort)（未监听）")
    }
}

/// Why the tunnel list cannot show live state, if it cannot.
enum TunnelCapability {
    /// The daemon answered `/forwards/stats`; live state is trustworthy.
    case live
    /// The daemon does not declare `forwards.stats`. Rules still list and can
    /// still be started/stopped, but state, counters and the listening port are
    /// unknown — and must not be filled with zeros.
    case withoutStats
    /// The daemon is too old for the tunnel routes themselves.
    case unsupported

    var title: String {
        switch self {
        case .live: L("实时统计可用")
        case .withoutStats: L("此 daemon 不提供隧道实时统计")
        case .unsupported: L("此 daemon 不提供隧道接口")
        }
    }

    var detail: String {
        switch self {
        case .live: ""
        case .withoutStats: L("可以查看、启动、停止和删除已有规则；状态、连接数与流量需要更新 daemon 后才会显示。")
        case .unsupported: L("请更新本地服务后再管理隧道。")
        }
    }
}

/// The tunnel form's working copy, and the checks that keep a bad rule from
/// being created.
enum TunnelDraft {
    /// Ports a user may type. `0` is meaningful — it asks the OS (local) or the
    /// server (remote) to pick — so it is allowed and rendered as "自动分配".
    static let automaticPort = 0
    static let portRange: ClosedRange<Int> = 1...65_535

    /// Validates a create/replace request. The messages are what the form shows
    /// next to the offending field.
    static func validate(_ request: ForwardAddRequest) -> String? {
        if request.host.trimmingCharacters(in: .whitespaces).isEmpty {
            return L("请选择隧道所属主机。")
        }
        if request.bindPort != automaticPort, !portRange.contains(request.bindPort) {
            return L("绑定端口需在 1–65535 之间，或留空由服务分配。")
        }
        if request.targetHost.trimmingCharacters(in: .whitespaces).isEmpty {
            return L("请填写目标主机。")
        }
        if !portRange.contains(request.targetPort) {
            return L("目标端口需在 1–65535 之间。")
        }
        return nil
    }

    /// Whether this rule would compete for a port that another rule of the same
    /// direction already binds. Two `local` rules on one port cannot both
    /// listen; the daemon would answer 400, so the form warns first.
    static func portConflict(_ request: ForwardAddRequest, against rules: [ForwardRule],
                             ignoring id: UUID? = nil) -> ForwardRule? {
        guard request.bindPort != automaticPort else { return nil }
        return rules.first { rule in
            rule.id != id
                && rule.direction == request.direction
                && rule.bindPort == request.bindPort
                && rule.host == request.host
        }
    }
}
