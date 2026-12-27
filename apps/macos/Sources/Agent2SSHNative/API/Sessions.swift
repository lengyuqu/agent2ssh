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
    var source: String? = nil
}

struct PersistentSessionOpenBody: Encodable, Sendable {
    let host: String
    let source = "native"
    var expectedRoute: RemoteEditorRoutePayload? = nil
}

struct PersistentSessionOpenReply: Decodable, Sendable {
    let id: String
}

struct SessionWriteAck: Decodable, Sendable {
    let ok: Bool
}

// MARK: - Resident local shells

struct ResidentSessionOpenBody: Encodable, Equatable, Sendable {
    let host: String
    let reason: String?
    let changeId: String?
    let source = "native"
}

struct ResidentSessionOpenReply: Decodable, Equatable, Sendable {
    let id: String
    let host: String
    let label: String
    let warmupMs: Int
}

struct ResidentSessionCloseReply: Decodable, Sendable {
    let closed: Bool
    let id: String
}

struct ResidentSessionExecBody: Encodable, Equatable, Sendable {
    let command: String
    let timeoutSecs: Int?
    let reason: String?
    let changeId: String?
    let source = "native"
}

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

// MARK: - Confirmed actions

/// Navigation supplied by the command palette. Creation targets are prefills.
enum SessionNavigation: Equatable, Sendable {
    case persistent(id: String?)
    case resident(id: String?)
    case createPersistent(host: String?)
    case createResident(environment: String?)
    case occupancy
}

struct SessionNavigationRequest: Equatable {
    let id = UUID()
    let target: SessionNavigation
    var paletteScope: RemotePaletteScope? = nil
}

enum SessionOperation: Equatable, Sendable {
    case openPersistent(host: String)
    case openResident(ResidentSessionOpenBody)
    case writePersistent(PersistentSession, line: String)
    case execResident(ResidentSessionSummary, ResidentSessionExecBody)

    enum Route: Hashable, Sendable {
        case openPersistent, openResident, writePersistent, execResident
    }

    enum Target: Hashable, Sendable {
        case newPersistent(String)
        case newResident(String)
        case persistent(String)
        case resident(String)

        var route: Route {
            switch self {
            case .newPersistent: .openPersistent
            case .newResident: .openResident
            case .persistent: .writePersistent
            case .resident: .execResident
            }
        }
    }

    var target: Target {
        switch self {
        case .openPersistent(let host): .newPersistent(host)
        case .openResident(let body): .newResident(body.host)
        case .writePersistent(let session, _): .persistent(session.id)
        case .execResident(let session, _): .resident(session.id)
        }
    }

    var host: String {
        switch self {
        case .openPersistent(let host): host
        case .openResident(let body): body.host
        case .writePersistent(let session, _): session.host
        case .execResident(let session, _): session.host
        }
    }

    var command: String {
        switch self {
        case .openPersistent: "session_open"
        case .openResident: "resident-session open"
        case .writePersistent(_, let line): line
        case .execResident(_, let body): body.command
        }
    }

    var timeoutSecs: Int? {
        if case .execResident(_, let body) = self { return body.timeoutSecs }
        return nil
    }

    var validationFailure: SessionFailure? {
        switch self {
        case .openPersistent, .openResident:
            if host.isEmpty { return .failed(L("请先选择会话目标。")) }
        case .writePersistent(_, let line):
            return SessionOperation.lineFailure(line)
        case .execResident(_, let body):
            if body.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failed(L("请输入命令。"))
            }
            if let timeout = body.timeoutSecs, !(1...86_400).contains(timeout) {
                return .failed(L("超时时间必须是 1–86400 之间的整数秒。"))
            }
        }
        return nil
    }

    static func lineFailure(_ line: String) -> SessionFailure? {
        if line.trimmingCharacters(in: .whitespaces).isEmpty { return .failed(L("请输入一行命令。")) }
        if line.unicodeScalars.contains(where: CharacterSet.newlines.contains) {
            return .failed(L("一次只能提交一行，不能包含换行。"))
        }
        if line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return .failed(L("命令不能包含控制字符。"))
        }
        return nil
    }
}

struct SessionOperationPrompt: Equatable, Identifiable {
    let id = UUID()
    let operation: SessionOperation
    let revision: UUID
    var expectedRoute: RemoteEditorRoutePayload? = nil
    var preview: String?
    var failure: SessionFailure?
    var checking = true
}

enum SessionOperationResponse: Equatable {
    case persistentOpened(PersistentSession)
    case residentOpened(ResidentSessionOpenReply)
    case inputAccepted
    case executed(ExecResult)
    case failure(SessionFailure)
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

    /// Mutation handlers reuse status 400 for input, refusal, failed warm-up,
    /// worker errors and expiry. Preserve the daemon's reason for these routes.
    static func operation(_ error: any Error) -> SessionFailure {
        guard let daemon = error as? DaemonError, daemon.kind == .response else {
            return classify(error)
        }
        switch daemon.status {
        case 400, 403:
            return .failed(daemon.message)
        case 408:
            return .failed(L("审批已超时，操作未执行。"))
        default:
            return classify(error)
        }
    }

    /// Classify one failed response. The distinction is by status, never by
    /// matching the daemon's English prose.
    static func classify(_ error: any Error) -> SessionFailure {
        guard let daemon = error as? DaemonError else {
            return .failed(error.localizedDescription)
        }
        if daemon.kind == .resultUnknown { return .resultUnknown }
        if daemon.message == L("daemon 实例已变化，请刷新。") { return .instanceChanged }
        switch daemon.status {
        case 404, 405:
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
        return .failed(daemon.message)
    }
}
