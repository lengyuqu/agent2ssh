import Foundation

// MARK: - Persistent SSH PTY sessions

/// One entry of `GET /sessions`.
///
/// The daemon answers with exactly `id` and `host` — nothing else. There is no
/// creation time, no source and no activity flag, so this type carries none of
/// those. Inventing them (or deriving an "active" badge from a timestamp) would
/// be a claim the daemon never made.
struct PersistentSession: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let host: String
}

/// `GET /sessions/{id}/read`.
///
/// **This read consumes the buffer.** The daemon hands the caller whatever has
/// accumulated and drops it, so a second read returns only what arrived since.
/// Every call site in this client must be a deliberate, user-initiated one.
struct SessionRead: Decodable, Sendable {
    let output: String
}

/// `POST /sessions/{id}/write`.
///
/// The body field is `input`, not `command`: the daemon derives the command by
/// splitting at newlines and authorizes the last complete line. `ok` means the
/// input was accepted, never that a remote command succeeded.
struct SessionWriteBody: Encodable, Sendable {
    let input: String
}

struct SessionWriteAck: Decodable, Sendable {
    let ok: Bool
}

// MARK: - Resident local shells

/// One entry of `GET /resident-sessions`.
struct ResidentSessionSummary: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let host: String
    let label: String
    let idleSecs: Int?
    let dead: Bool

    /// `host` is the environment id (`local:pwsh`, `local:wsl:Ubuntu`, ...).
    var environment: String { host }
}

/// `GET /resident-sessions/{id}` — identity plus the rolling output buffer.
///
/// Unlike the persistent-PTY read, this one **consumes nothing** and does not
/// count as activity for the idle TTL, which is what makes a controlled poll of
/// a visible detail safe. It is still a rolling snapshot, not a stream: the same
/// bytes come back on every read until the buffer moves on, so a caller must
/// replace what it shows rather than append to it.
struct ResidentSessionDetail: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let host: String
    let label: String
    let idleSecs: Int?
    let dead: Bool
    let output: String
    let truncated: Bool
    let droppedBytes: Int?

    var environment: String { host }
}

// MARK: - Errors

/// Why a session route could not answer.
///
/// The three cases a client must keep apart are "this daemon has no such route"
/// (an older build), "the object is gone" and "this token may not see it". They
/// arrive as different statuses and must never be folded into one message.
enum SessionFailure: Error, Equatable, Sendable {
    /// The route is absent — a daemon that predates it.
    case routeMissing
    /// 400/404: no such session, or it already died.
    case gone
    /// 401/403: the token may not read or close this.
    case notPermitted
    /// 423: the execution gate is paused.
    case gatePaused
    /// 429: a rate or session limit.
    case limited(String)
    /// The daemon instance changed under the request.
    case instanceChanged
    /// The request may have reached the daemon but no definitive reply came
    /// back. Retrying could execute or consume twice, so it is never automatic.
    case resultUnknown
    /// Anything else, with the daemon's own wording.
    case failed(String)

    var text: String {
        switch self {
        case .routeMissing:
            L("这个本地服务没有会话接口。请在较新的版本中查看。")
        case .gone:
            L("会话已不存在，可能已被关闭或回收。")
        case .notPermitted:
            L("当前令牌无权访问这个会话。")
        case .gatePaused:
            L("执行已暂停，该操作需要先恢复执行。")
        case .limited(let reason):
            L("已达执行限额：\(reason)")
        case .instanceChanged:
            L("本地服务实例已变化，请重新加载会话列表。")
        case .resultUnknown:
            L("结果未知：请求可能已送达本地服务；为避免重复执行不会自动重试，请先刷新核对状态或审计。")
        case .failed(let message):
            message
        }
    }

    /// Classify one failed response. The distinction is by status, never by
    /// matching the daemon's English prose.
    static func classify(_ error: any Error) -> SessionFailure {
        guard let daemon = error as? DaemonError else {
            return .failed(error.localizedDescription)
        }
        if daemon.kind == .resultUnknown { return .resultUnknown }
        switch daemon.status {
        case 404 where daemon.kind == .response:
            // `DELETE /sessions/{id}` and the read both use 400 for "no such
            // live session"; 404 means the route itself is not there.
            return .routeMissing
        case 400:
            return .gone
        case 401, 403:
            return .notPermitted
        case 423:
            return .gatePaused
        case 429:
            return .limited(daemon.message)
        default:
            break
        }
        if daemon.message.contains("daemon 实例已变化") { return .instanceChanged }
        return .failed(daemon.message)
    }
}
