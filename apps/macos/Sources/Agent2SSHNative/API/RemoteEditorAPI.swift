import Foundation

/// JSON shape of Rust `route_binding::ExpectedRoute`. Encoded by `Daemon.post`
/// with `.convertToSnakeCase`; `protocol` values are the daemon's own lowercase
/// `"http"` / `"socks5"` strings already decoded in `HostProxy.protocolName`.
struct RemoteEditorRoutePayload: Codable, Sendable, Equatable {
    struct Profile: Codable, Sendable, Equatable {
        let name: String
        let host: String
        let user: String?
        let port: Int?
        let keyPath: String?
        let jumpHost: String?
        let proxyId: String?
    }
    struct Proxy: Codable, Sendable, Equatable {
        let id: String
        let name: String
        let `protocol`: String
        let host: String
        let port: Int
        let username: String?
    }

    let profiles: [Profile]
    let proxies: [Proxy]

    init(route: SharedHostRoute) {
        profiles = route.profiles.map { profile in
            Profile(name: profile.name, host: profile.host, user: profile.user,
                    port: profile.port, keyPath: profile.keyPath,
                    jumpHost: profile.jumpHost, proxyId: profile.proxyId)
        }
        proxies = route.proxies.map { proxy in
            Proxy(id: proxy.id, name: proxy.name, protocol: proxy.protocolName,
                  host: proxy.host, port: proxy.port, username: proxy.username)
        }
    }
}

/// Everything an open/save/reload operation is bound to. Frozen at open and never
/// re-derived from the currently active pane, host selection or path draft box.
struct RemoteEditorTarget: Sendable {
    let paneID: UUID
    let attachmentID: UUID?
    let originTitle: String
    let host: String
    let path: String
    let name: String
    let revision: UUID
    let route: SharedHostRoute
    var daemonInstanceID: String? = nil
    var serviceBinding: String? = nil
    var expectedCanonicalPath: String? = nil

    var routePayload: RemoteEditorRoutePayload { RemoteEditorRoutePayload(route: route) }
}

struct RemoteSFTPReadRequest: Encodable, Sendable {
    let host: String
    let path: String
    let offset: UInt64
    let maxBytes: Int
    let timeoutSecs: Int
    let expectedRoute: RemoteEditorRoutePayload
    var operation: String? = nil
    var tailBytes: UInt64? = nil
    var tailLines: Int? = nil
    var startLine: UInt64? = nil
    var lineCount: Int? = nil
}

struct RemoteSFTPWriteRequest: Encodable, Sendable {
    let host: String
    let path: String
    let contentBase64: String
    let expectedSha256: String?
    let append: Bool
    let verify: Bool
    let timeoutSecs: Int
    let expectedRoute: RemoteEditorRoutePayload
    var operation: String? = nil
    var expectedCanonicalPath: String? = nil
}

/// Decoded by `Daemon.decode` (`convertFromSnakeCase`). Do not write snake_case
/// CodingKeys here — they would collide with the decoder's key strategy.
struct RemoteSFTPReadWire: Decodable, Sendable {
    let path: String
    let offset: UInt64
    let nextOffset: UInt64
    let truncated: Bool
    let size: UInt64?
    let modifiedUnix: UInt64?
    let contentBase64: String
    let encoding: String
    let utf8Text: Bool
    let sha256: String
    let canonicalPath: String?
}

struct RemoteSFTPWriteWire: Decodable, Sendable {
    let path: String
    let size: UInt64
    let sha256: String
    let replaced: Bool
    let verified: Bool?
    let verificationError: String?
}

struct RemoteEditorReadPage: Equatable, Sendable {
    let bytes: Data
    let reportedSize: UInt64?
    let modifiedUnix: UInt64?
    let truncated: Bool
    /// Verified local SHA-256 of `bytes` (equal to the page digest the daemon sent).
    let sha256: String
    var localVersion: LocalEditorFileVersion? = nil
    var localWritable = false

    /// Complete iff the page was not clipped and, when the server reported a
    /// file size, the page length matches it (catches a file shrinking mid-read).
    var isComplete: Bool {
        !truncated && (reportedSize.map { $0 == UInt64(bytes.count) } ?? false)
    }
}

struct RemoteEditorWriteOutcome: Equatable, Sendable {
    let path: String
    let size: UInt64
    let sha256: String
    let replaced: Bool
    let verified: Bool?
    let verificationError: String?

    func matches(expectedBytes: Data, expectedSHA256: String) -> Bool {
        replaced && verified == true && verificationError == nil
            && size == UInt64(expectedBytes.count)
            && sha256.caseInsensitiveCompare(expectedSHA256) == .orderedSame
    }
}

/// Main-actor transport seam. Unit tests substitute an in-memory transport;
/// the app uses `WorkspaceRemoteEditorTransport` over `Workspace.sharedPost`.
@MainActor
protocol RemoteEditorTransport: AnyObject {
    var canonicalPath: String? { get }
    func hasBoundRouteCapability() -> Bool
    func isInstanceCurrent(_ revision: UUID) -> Bool
    func isRouteCurrent(_ route: SharedHostRoute) -> Bool
    func readFile(_ target: RemoteEditorTarget) async throws -> RemoteEditorReadPage
    func writeFile(_ target: RemoteEditorTarget, bytes: Data, expectedSHA256: String) async throws -> RemoteEditorWriteOutcome
}

extension RemoteEditorTransport {
    var canonicalPath: String? { nil }
}

@MainActor
final class WorkspaceRemoteEditorTransport: RemoteEditorTransport {
    private weak var workspace: Workspace?
    private(set) var canonicalPath: String?
    private let browserIsCurrent: (@MainActor () -> Bool)?

    init(workspace: Workspace, browserIsCurrent: (@MainActor () -> Bool)? = nil) {
        self.workspace = workspace
        self.browserIsCurrent = browserIsCurrent
    }

    func hasBoundRouteCapability() -> Bool {
        guard let workspace else { return false }
        if workspace.remoteServiceName != nil { return workspace.supportsShared("sftp.terminal.editor") }
        return workspace.supportsShared("sftp.content")
            && workspace.supportsShared("sftp.content.bound_route")
    }

    func isInstanceCurrent(_ revision: UUID) -> Bool {
        workspace?.hostRevision == revision && (browserIsCurrent?() ?? true)
    }

    func isRouteCurrent(_ route: SharedHostRoute) -> Bool {
        guard let workspace else { return false }
        guard let current = workspace.sharedHostRoute(route.host.name) else { return false }
        return RemoteEditorRoutePayload(route: current) == RemoteEditorRoutePayload(route: route)
    }

    func readFile(_ target: RemoteEditorTarget) async throws -> RemoteEditorReadPage {
        var body = RemoteSFTPReadRequest(
            host: target.host, path: target.path, offset: 0,
            maxBytes: RemoteEditorLimits.maxBytes,
            timeoutSecs: Int(RemoteEditorLimits.requestTimeout),
            expectedRoute: target.routePayload)
        if target.serviceBinding != nil { body.operation = "read" }
        let wire = try await editorPost(RemoteSFTPReadWire.self, "/sftp/read", target: target, body: body)
        if target.serviceBinding != nil {
            guard let path = wire.canonicalPath, path.hasPrefix("/"),
                  (canonicalPath ?? target.expectedCanonicalPath).map({ $0.utf8.elementsEqual(path.utf8) }) ?? true else {
                throw Self.changed
            }
            canonicalPath = path
        }
        guard wire.encoding == "base64", wire.offset == 0,
              let bytes = Data(base64Encoded: wire.contentBase64) else {
            throw DaemonError(message: L("daemon 返回了无法识别的文件编码，未展示内容。"), kind: .diagnostic)
        }
        let localDigest = RemoteTextEncoding.sha256Hex(bytes)
        guard localDigest.caseInsensitiveCompare(wire.sha256) == .orderedSame else {
            throw DaemonError(message: L("读取内容哈希与回执不一致，已丢弃本次读取结果。"), kind: .diagnostic)
        }
        return RemoteEditorReadPage(bytes: bytes, reportedSize: wire.size,
                                    modifiedUnix: wire.modifiedUnix,
                                    truncated: wire.truncated, sha256: localDigest)
    }

    func writeFile(_ target: RemoteEditorTarget, bytes: Data,
                   expectedSHA256: String) async throws -> RemoteEditorWriteOutcome {
        guard bytes.count <= RemoteEditorLimits.maxBytes else {
            throw DaemonError(message: L("内容超过 5 MiB 编辑上限，未发送写入。"), status: 400, kind: .response,
                              code: "sftp_content_too_large")
        }
        var body = RemoteSFTPWriteRequest(
            host: target.host, path: target.path,
            contentBase64: bytes.base64EncodedString(),
            expectedSha256: expectedSHA256, append: false, verify: true,
            timeoutSecs: Int(RemoteEditorLimits.requestTimeout),
            expectedRoute: target.routePayload)
        if target.serviceBinding != nil {
            guard let canonicalPath else { throw Self.changed }
            body.operation = "write"
            body.expectedCanonicalPath = canonicalPath
        }
        let wire = try await editorPost(RemoteSFTPWriteWire.self, "/sftp/write", target: target, body: body)
        return RemoteEditorWriteOutcome(
            path: wire.path, size: wire.size, sha256: wire.sha256,
            replaced: wire.replaced, verified: wire.verified,
            verificationError: wire.verificationError)
    }

    private static var changed: DaemonError {
        DaemonError(message: L("原终端连接已失效，无法在这条连接上继续。请重新开始。"),
                    status: 409, kind: .response, code: "route_changed")
    }

    private func editorPost<T: Decodable & Sendable>(
        _ type: T.Type, _ localRoute: String, target: RemoteEditorTarget, body: any Encodable & Sendable
    ) async throws -> T {
        guard let workspace else { throw Self.changed }
        if let browserIsCurrent {
            guard browserIsCurrent(), workspace.remoteFileServiceBinding == target.serviceBinding,
                  isInstanceCurrent(target.revision), isRouteCurrent(target.route) else { throw Self.changed }
        }
        if let binding = target.serviceBinding {
            guard workspace.remoteFileServiceBinding == binding,
                  let attachment = target.attachmentID,
                  browserIsCurrent != nil || workspace.tabs.live.contains(where: {
                      $0.id == target.paneID && $0.files.sessionID == attachment
                  }), isInstanceCurrent(target.revision), isRouteCurrent(target.route) else { throw Self.changed }
            let queryHost = DaemonSettings.pathSegment(target.host)
            do {
                return try await workspace.sharedPost(
                    type, "/sftp/terminal/\(attachment.uuidString)/editor?host=\(queryHost)",
                    capability: "sftp.terminal.editor", revision: target.revision, body: body,
                    timeout: RemoteEditorLimits.requestTimeout)
            } catch var error as DaemonError {
                if error.code == "remote_unavailable" || error.code == "sftp_connection_lost" {
                    error.kind = .resultUnknown
                }
                throw error
            }
        }
        guard workspace.remoteServiceName == nil else { throw Self.changed }
        return try await workspace.sharedPost(
            type, localRoute, capability: "sftp.content.bound_route",
            revision: target.revision, body: body, timeout: RemoteEditorLimits.requestTimeout,
            bindLocalInstance: browserIsCurrent != nil)
    }
}

/// Pure classifier shared by save and diff-read paths so status codes and
/// structured `code` fields never get flattened into one generic "failed".
enum RemoteEditorErrorClassifier {
    enum WriteFailure: Equatable, Sendable {
        /// Optimistic-concurrency refusal; remote was not overwritten.
        case conflict(String)
        /// Original file is gone. Never auto-create it.
        case missing(String)
        /// Pre-dispatch refusal (approval rejected, gate paused, route changed
        /// before I/O, invalid request). Guaranteed zero write.
        case refused(String)
        /// Reply lost, timeout, 5xx, transport drop, cancellation mid-flight or
        /// failed post-write verification: outcome unknown, read-only check only.
        case unconfirmed(String)
    }

    static func classifyWriteError(_ error: any Error, cancelled: Bool = false) -> WriteFailure {
        if cancelled || error is CancellationError {
            return .unconfirmed(L("保存请求在完成前被取消，远端可能已写入，结果待确认。"))
        }
        guard let daemon = error as? DaemonError else {
            return .unconfirmed(error.localizedDescription)
        }
        if daemon.kind == .resultUnknown || daemon.code == "sftp_connection_lost" {
            return .unconfirmed(daemon.message)
        }
        if daemon.code == "route_changed" {
            // 409 route_changed is returned by the daemon strictly before any
            // SSH/SFTP I/O, both before approval and after approval.
            return .refused(L("主机路由已变化，远端未写入任何内容。请核对当前主机配置。") + "\n" + daemon.message)
        }
        if daemon.code == "sftp_conflict" || daemon.status == 409 {
            // Overwriting an existing file that was deleted (or replaced by a
            // symlink/directory) fails the server precondition with conflict
            // text, not sftp_not_found. Never auto-create it.
            let lower = daemon.message.lowercased()
            if lower.contains("creation or replacement conflict")
                || lower.contains("no such remote file") || lower.contains("does not exist") {
                return .missing(daemon.message)
            }
            return .conflict(daemon.message)
        }
        if daemon.code == "sftp_not_found" || daemon.status == 404 {
            return .missing(L("远端原文件已不存在（可能已删除或改名），未自动新建。") + "\n" + daemon.message)
        }
        if daemon.code == "sftp_content_too_large" {
            return .refused(daemon.message)
        }
        if let status = daemon.status, (400..<500).contains(status) {
            // Includes sftp_permission_denied, 403 scope/approval refusal,
            // 423 gate paused, 408 approval timeout and 429 rate limit: all are
            // answered by preflight before write I/O or by SFTP precondition.
            return .refused(daemon.message)
        }
        if let status = daemon.status, (500..<600).contains(status) {
            return .unconfirmed(daemon.message)
        }
        return .refused(daemon.message)
    }
}
