import CryptoKit
import Foundation

/// Why a P3 management route could not answer, classified once so each store
/// tells the same story for the same status.
///
/// The distinctions matter more than the wording: a 401/403 is a permission
/// problem, a 404 is a daemon that has no such route, a 409 is almost always a
/// locked credential vault, a 400/413/422 is a refused request, a 502 is a
/// remote (WebDAV) failure, and a lost reply is an unknown outcome that must
/// never be retried automatically. Collapsing them into "failed" would make an
/// old daemon look like a broken one and a locked vault look like bad input.
enum P3RequestFailure: Error, Equatable, Sendable {
    case offline
    case unauthorized(String)
    case unsupported(String)
    case conflict(String)
    case invalid(String)
    case remote(String)
    case resultUnknown(String)
    case failed(String)

    static func classify(_ error: any Error) -> P3RequestFailure {
        if let failure = error as? P3RequestFailure { return failure }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotConnectToHost, .networkConnectionLost, .timedOut, .notConnectedToInternet,
                 .cannotFindHost, .dnsLookupFailed:
                return .offline
            default:
                return .failed(urlError.localizedDescription)
            }
        }
        guard let daemon = error as? DaemonError else {
            return .failed(error.localizedDescription)
        }
        if daemon.kind == .resultUnknown { return .resultUnknown(daemon.message) }
        if daemon.kind == .diagnostic {
            let text = daemon.message.lowercased()
            if text.contains("waiting for the daemon")
                || text.contains("本地服务不可用")
                || text.contains("daemon 实例已变化")
                || text.contains("did not return an http response") {
                return .offline
            }
            return .failed(daemon.message)
        }
        switch daemon.status {
        case 401, 403:
            return .unauthorized(daemon.message)
        case 404:
            return .unsupported(daemon.message)
        case 409:
            return .conflict(daemon.message)
        case 400, 413, 415, 422:
            return .invalid(daemon.message)
        case 502, 503, 504:
            return .remote(daemon.message)
        default:
            return .failed(daemon.message)
        }
    }

    var daemonMessage: String {
        switch self {
        case .offline: ""
        case .unauthorized(let message), .unsupported(let message), .conflict(let message),
             .invalid(let message), .remote(let message), .resultUnknown(let message),
             .failed(let message):
            message
        }
    }

    /// Whether a write could have reached the daemon.
    var isUnknown: Bool {
        if case .resultUnknown = self { return true }
        return false
    }

    /// Whether this is a permission refusal rather than a broken request.
    var isPermission: Bool {
        if case .unauthorized = self { return true }
        return false
    }

    /// Whether the route/fixture is absent on this daemon.
    var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    var isLocked: Bool {
        if case .conflict = self { return true }
        return false
    }

    /// A readable sentence with a caller-supplied prefix for each class.
    func message(context: String, locked: String? = nil) -> String {
        switch self {
        case .offline:
            return L("daemon 未连接或本地服务不可用，\(context)未发送。")
        case .unauthorized:
            return L("当前令牌没有管理权限（需要不受限的管理员令牌），\(context)被拒绝。")
        case .unsupported:
            return L("当前 daemon 不支持该接口（可能需要更新 daemon），\(context)未发送。")
        case .conflict(let detail):
            if let locked { return locked }
            return L("请求冲突：\(detail)")
        case .invalid(let detail):
            return L("请求被拒绝：\(detail)")
        case .remote(let detail):
            return detail
        case .resultUnknown(let detail):
            return L("结果待确认：\(detail) 请求可能已送达本地服务；为避免重复执行不会自动重发，请刷新核对。")
        case .failed(let detail):
            return detail
        }
    }
}

enum P3Digest {
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

enum P3Bytes {
    static func human(_ count: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: count)
    }
}

enum P3Date {
    static func display(_ value: String?) -> String {
        guard let value, let date = APITime.date(value) else {
            return value ?? "—"
        }
        return date.formatted(date: .abbreviated, time: .standard)
    }
}

/// Section-level availability for P3 surfaces that have no dedicated `/health`
/// capability marker (recordings, algorithm prefs, redaction/highlight rules,
/// webhook). A 404 means the daemon predates the route; 401/403 is a token
/// problem; a transport failure is offline. None of these are collapsed into
/// "empty".
enum P3SectionState: Equatable, Sendable {
    case unknown
    case ready
    case unsupported
    case unauthorized(String)
    case offline
    case failed(String)

    var isReady: Bool { self == .ready }

    var isUnsupported: Bool { self == .unsupported }

    func message(subject: String) -> String? {
        switch self {
        case .unknown, .ready:
            return nil
        case .unsupported:
            return L("当前 daemon 没有\(subject)接口（可能是旧版本），该区块已隐藏。更新 daemon 后可用。")
        case .unauthorized:
            return L("当前令牌无权使用\(subject)：需要不受限的管理员令牌。")
        case .offline:
            return L("daemon 未连接，暂时无法读取\(subject)。")
        case .failed(let detail):
            return detail
        }
    }

    static func classify(_ error: any Error, subject: String) -> (state: P3SectionState, message: String) {
        let failure = P3RequestFailure.classify(error)
        switch failure {
        case .unsupported:
            return (.unsupported, L("当前 daemon 没有\(subject)接口（可能是旧版本），该区块已隐藏。更新 daemon 后可用。"))
        case .unauthorized:
            return (.unauthorized(failure.daemonMessage), L("当前令牌无权使用\(subject)：需要不受限的管理员令牌。"))
        case .offline:
            return (.offline, L("daemon 未连接，暂时无法读取\(subject)。"))
        default:
            return (.failed(failure.daemonMessage), L("读取\(subject)失败：\(failure.daemonMessage)"))
        }
    }
}
