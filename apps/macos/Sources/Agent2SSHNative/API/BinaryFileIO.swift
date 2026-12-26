import Foundation

/// A complete file, never an editor string or a truncated SFTP page.
struct BinaryFileContent: Sendable, Equatable {
    let bytes: Data
    let sha256: String
    var base64: String { bytes.base64EncodedString() }

    init(bytes: Data) throws {
        guard bytes.count <= RemoteEditorLimits.maxBytes else { throw Self.tooLarge }
        self.bytes = bytes
        self.sha256 = RemoteTextEncoding.sha256Hex(bytes)
    }

    // Accept the two normal Base64 line endings, but never silently skip arbitrary
    // characters. An empty draft is not consent to truncate a file.
    init(base64: String) throws {
        let cap = ((RemoteEditorLimits.maxBytes + 2) / 3) * 4
        guard base64.utf8.count <= cap + (cap / 64 + 1) * 2 else { throw Self.tooLarge }
        let input = base64.utf8.filter { $0 != 13 && $0 != 10 }
        guard input.count <= cap else { throw Self.tooLarge }
        guard !input.isEmpty, let data = Data(base64Encoded: Data(input)),
              data.base64EncodedData().elementsEqual(input) else {
            throw DaemonError(message: L("请输入有效的 Base64 文件内容。空白输入不会写入。"))
        }
        try self.init(bytes: data)
    }

    static var tooLarge: DaemonError {
        DaemonError(message: L("文件内容超过 5 MiB，无法完整读写。"), code: "sftp_content_too_large")
    }
}

/// Only an explicit create can omit the precondition. Replacements and appends
/// bind the digest to the exact target read before confirmation.
struct BinaryFileSnapshot: Sendable {
    let target: RemoteEditorTarget
    let content: BinaryFileContent
}

enum BinaryFileWrite: Sendable {
    case create(RemoteEditorTarget)
    case replace(BinaryFileSnapshot)
    case append(BinaryFileSnapshot)

    var target: RemoteEditorTarget {
        switch self {
        case .create(let target): target
        case .replace(let file), .append(let file): file.target
        }
    }

    var prior: BinaryFileContent? {
        switch self {
        case .create: nil
        case .replace(let file), .append(let file): file.content
        }
    }

    func request(_ content: BinaryFileContent) -> RemoteSFTPWriteRequest {
        let append: Bool
        if case .append = self { append = true } else { append = false }
        return RemoteSFTPWriteRequest(host: target.host, path: target.path, contentBase64: content.base64,
                                      expectedSha256: prior?.sha256, append: append, verify: true,
                                      timeoutSecs: Int(RemoteEditorLimits.requestTimeout),
                                      expectedRoute: target.routePayload)
    }

    func finalContent(_ content: BinaryFileContent) throws -> BinaryFileContent {
        guard case .append(let old) = self else { return content }
        guard old.content.bytes.count <= RemoteEditorLimits.maxBytes - content.bytes.count else {
            throw BinaryFileContent.tooLarge
        }
        return try BinaryFileContent(bytes: old.content.bytes + content.bytes)
    }

    func accepts(_ receipt: RemoteSFTPWriteWire, expected: BinaryFileContent) -> Bool {
        receipt.path.utf8.elementsEqual(target.path.utf8)
            && receipt.verified == true && receipt.verificationError == nil
            && receipt.replaced == (prior != nil) && receipt.size == UInt64(expected.bytes.count)
            && receipt.sha256.lowercased() == expected.sha256
    }
}

@MainActor
enum BinaryFileIO {
    static func target(workspace: Workspace, host: String, path: String) throws -> RemoteEditorTarget {
        guard workspace.canUseIndependentFileTools, let revision = workspace.hostRevision,
              let route = workspace.sharedHostRoute(host),
              let name = path.components(separatedBy: "/").last, FilePath.validName(name),
              FilePath.shellQuoted(path) != nil else {
            throw DaemonError(message: L("请核对 SSH 主机和包含文件名的远端绝对路径。"))
        }
        return RemoteEditorTarget(paneID: UUID(), attachmentID: nil, originTitle: host,
                                  host: host, path: path, name: name, revision: revision, route: route,
                                  daemonInstanceID: workspace.daemonHealth?.instanceId,
                                  serviceBinding: workspace.remoteFileServiceBinding)
    }

    static func isCurrent(_ target: RemoteEditorTarget, workspace: Workspace) -> Bool {
        workspace.available && workspace.canUseIndependentFileTools
            && workspace.remoteFileServiceBinding == target.serviceBinding
            && workspace.hostRevision == target.revision
            && target.daemonInstanceID == workspace.daemonHealth?.instanceId
            && workspace.supportsShared("sftp.content") && workspace.supportsShared("sftp.content.bound_route")
            && workspace.sharedHostRoute(target.host).map(RemoteEditorRoutePayload.init(route:)) == target.routePayload
    }

    private static func check(_ target: RemoteEditorTarget, workspace: Workspace) throws {
        guard isCurrent(target, workspace: workspace) else {
            throw DaemonError(message: L("服务、主机路由或文件读写能力已变化，请重新选择并核对。"), code: "route_changed")
        }
    }

    static func read(_ target: RemoteEditorTarget, workspace: Workspace) async throws -> BinaryFileSnapshot {
        let selection = BinaryFileRange(kind: .bytes, start: 0, count: RemoteEditorLimits.maxBytes,
                                        budget: RemoteEditorLimits.maxBytes)
        let page = try await readPage(target, selection: selection, workspace: workspace)
        guard !page.truncated, page.size == UInt64(page.bytes.count) else { throw BinaryFileContent.tooLarge }
        return try BinaryFileSnapshot(target: target, content: BinaryFileContent(bytes: page.bytes))
    }

    static func readPage(_ target: RemoteEditorTarget, selection: BinaryFileRange,
                         workspace: Workspace) async throws -> BinaryFileReadPage {
        try check(target, workspace: workspace)
        let request = selection.request(for: target)
        let wire = try await workspace.sharedPost(
            RemoteSFTPReadWire.self, "/sftp/read", capability: "sftp.content.bound_route",
            revision: target.revision, body: request, timeout: RemoteEditorLimits.requestTimeout)
        try check(target, workspace: workspace)
        return try BinaryFileReadPage(wire: wire, requested: request)
    }

    static func isAmbiguousSFTPFailure(_ error: DaemonError) -> Bool {
        guard error.kind == .response, error.status == 400, !error.isPolicyRefusal else { return false }
        // A generic HTTP 400 may wrap a lost SSH rename reply. The daemon
        // separately identifies failed preconditions and explicit SFTP refusals.
        let rejected = ["sftp_conflict", "sftp_not_found", "sftp_permission_denied", "sftp_unsupported"]
        return !rejected.contains(error.code ?? "")
    }

    /// Dispatch exactly once. A response that cannot prove the complete result
    /// is a reason to offer a read-only check, never another automatic write.
    static func write(_ operation: BinaryFileWrite, content: BinaryFileContent,
                      workspace: Workspace) async throws -> BinaryFileSnapshot {
        let target = operation.target
        let expected = try operation.finalContent(content)
        try check(target, workspace: workspace)
        try Task.checkCancellation()
        let receipt: RemoteSFTPWriteWire
        do {
            receipt = try await workspace.sharedPost(
                RemoteSFTPWriteWire.self, "/sftp/write", capability: "sftp.content.bound_route",
                revision: target.revision, body: operation.request(content), timeout: RemoteEditorLimits.requestTimeout)
        } catch let error as DaemonError where Self.isAmbiguousSFTPFailure(error) || error.code == "remote_unavailable" {
            throw Daemon.uncertainMutation(error, trace: error.traceId)
        }
        guard isCurrent(target, workspace: workspace), operation.accepts(receipt, expected: expected) else {
            throw DaemonError(message: L("无法核实完整文件写入结果，请只读检查目标文件。"), kind: .resultUnknown)
        }
        return BinaryFileSnapshot(target: target, content: expected)
    }
}
