import Foundation

/// The four P2 third-batch capabilities, each gated on its own `/health` marker.
///
/// They are judged **independently**: an older daemon missing `cli.path` must not
/// hide a working MCP panel, and no version number is allowed to stand in for a
/// capability. A missing capability disables exactly one section and says so.
enum AgentCapability: String, CaseIterable, Sendable {
    case approvalMode = "approval.mode"
    case mcp = "integrations.mcp"
    case cliPath = "cli.path"
    case skills = "integrations.skills"
    // P3 capabilities, each judged on its own marker.
    case configSnapshots = "config.snapshots"
    case configTemplates = "config.templates"
    case webdavSync = "webdav.dataset.v2"
    case containersDiscover = "containers.discover"
    case redactClipboard = "redact.clipboard"

    /// The section this capability enables, for the "why is this missing" line.
    var sectionTitle: String {
        switch self {
        case .approvalMode: L("审批模式")
        case .mcp: L("MCP 客户端")
        case .cliPath: L("命令行工具")
        case .skills: "Skills"
        case .configSnapshots: L("本地配置快照")
        case .configTemplates: L("配置模板")
        case .webdavSync: L("WebDAV 同步")
        case .containersDiscover: L("容器发现")
        case .redactClipboard: L("复制脱敏")
        }
    }
}

/// What a section is allowed to show right now.
///
/// These are distinct on purpose: "this daemon does not support it", "this token is
/// not allowed to use it", "the daemon is not reachable" and "the last read failed"
/// call for different advice, and collapsing them into one empty list would hide a
/// permission problem behind what looks like "nothing installed".
enum IntegrationAvailability: Equatable, Sendable {
    /// Supported and readable.
    case ready
    /// The daemon does not advertise the capability.
    case unsupported
    /// The token is not the unrestricted admin token (403).
    case unauthorized(String)
    /// No daemon connection at all.
    case offline
    /// Supported, but the last read failed.
    case failed(String)

    var isReady: Bool { self == .ready }

    var message: String? {
        switch self {
        case .ready: nil
        case .unsupported: L("当前 daemon 不支持这项功能。更新 daemon 后可用，其他功能不受影响。")
        case .unauthorized(let detail): L("当前凭据没有管理权限（需要不受限的管理员令牌）。\(detail)")
        case .offline: L("daemon 未连接，无法读取这项状态。")
        case .failed(let detail): detail
        }
    }
}
