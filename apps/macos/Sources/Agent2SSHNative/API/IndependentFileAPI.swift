import Darwin
import Foundation

/// Direct file requests on the selected daemon, with the SSH route attached
/// even when the daemon runs on this Mac.
@MainActor
enum IndependentFileAPI {
    private struct Request: Encodable, Sendable {
        let host: String
        let path: String
        let expectedRoute: RemoteEditorRoutePayload
        let source = "native"
        var action: String? = nil
        var offset: Int? = nil
        var limit: Int? = nil
        var exclusive: Bool? = nil
    }

    private struct Page: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            let name: String
            let fileType: String
            let size: UInt64?
            let modifiedUnix: Double?

            var file: FileEntry {
                let kind: FileEntry.Kind
                switch fileType {
                case "directory": kind = .directory
                case "file": kind = .regular
                case "symlink": kind = .symlink
                default: kind = .other
                }
                return FileEntry(name: name, kind: kind, size: size, modifiedUnix: modifiedUnix)
            }
        }

        let offset: Int
        let nextOffset: Int
        let total: Int
        let entries: [Entry]
    }

    static func listingAvailable(_ workspace: Workspace) -> Bool {
        if workspace.remoteServiceName != nil {
            return workspace.supportsShared(ManagedFilePlanner.remoteTreeCapability)
        }
        return workspace.supportsShared("sftp.metadata")
            && workspace.supportsShared("sftp.file_ops")
            && workspace.supportsShared("sftp.managed_exchange_tree")
    }

    static func browserPermissionsAvailable(_ workspace: Workspace) -> Bool {
        workspace.available && workspace.supportsShared("sftp.browser.attach")
            && workspace.supportsShared("sftp.terminal.advanced")
    }

    static func permissions<Reply: Decodable & Sendable>(_ type: Reply.Type, _ request: SftpAdvancedRequest,
                                                        scope: SftpAdvancedScope, workspace: Workspace) async throws -> Reply {
        guard browserPermissionsAvailable(workspace), workspace.instanceToken == scope.instance,
              workspace.hostRevision == scope.revision,
              workspace.sharedHostRoute(scope.host).map(RemoteEditorRoutePayload.init) == scope.route
        else { throw RemoteClientFile.destinationChanged }
        var body = request
        body.expectedRoute = scope.route
        var path = "/sftp/terminal/\(scope.terminal.uuidString)/advanced"
        if workspace.remoteServiceName != nil {
            path += "?host=" + DaemonSettings.pathSegment(scope.host)
        }
        return try await workspace.sharedPost(type, path, capability: "sftp.terminal.advanced",
                                              revision: scope.revision, body: body, timeout: 900,
                                              bindLocalInstance: true)
    }

    static func list(workspace: Workspace, endpoint: ManagedFileEndpoint, path: String,
                     revision: UUID?) async throws -> FileListing {
        guard let route = endpoint.route else {
            return try await Task.detached { try LocalFiles.list(path) }.value
        }
        guard listingAvailable(workspace) else { throw unavailable }
        let capability = ManagedFilePlanner.remoteTreeCapability
        let payload = RemoteEditorRoutePayload(route: route)
        let resolved = try await workspace.sharedPost(SftpResolveReply.self, "/sftp/file",
            capability: capability, revision: revision,
            body: Request(host: route.host.name, path: path, expectedRoute: payload, action: "resolve"))
        guard resolved.path.hasPrefix("/") else {
            throw DaemonError(message: L("远程目录路径无效。"))
        }
        var entries: [FileEntry] = []
        var seen = Set<Data>()
        var total: Int?
        while true {
            try Task.checkCancellation()
            let page = try await workspace.sharedPost(Page.self, "/sftp/entries",
                capability: capability, revision: revision,
                body: Request(host: route.host.name, path: resolved.path, expectedRoute: payload,
                              offset: entries.count, limit: 1000))
            guard page.offset == entries.count,
                  page.nextOffset == entries.count + page.entries.count,
                  page.nextOffset <= page.total, total == nil || total == page.total,
                  !page.entries.isEmpty || page.nextOffset == page.total else { throw directoryChanged }
            total = page.total
            for entry in page.entries.map(\.file) {
                guard FilePath.validName(entry.name), seen.insert(entry.id).inserted else { throw directoryChanged }
                entries.append(entry)
            }
            if page.nextOffset == page.total { return FileListing(path: resolved.path, entries: entries) }
        }
    }

    static func localFileRoots(_ urls: [URL]) async throws -> [DirectoryTransferRoot] {
        let invalid = directoryChanged
        return try await Task.detached {
            var directories: [Data: FileListing] = [:]
            var roots: [DirectoryTransferRoot] = []
            for url in urls {
                guard url.isFileURL, FilePath.validName(url.lastPathComponent) else { throw invalid }
                let directory = url.deletingLastPathComponent().path
                let key = Data(directory.utf8)
                let listing: FileListing
                if let known = directories[key] {
                    listing = known
                } else {
                    listing = try LocalFiles.list(directory)
                    directories[key] = listing
                }
                let name = Data(url.lastPathComponent.utf8)
                guard let entry = listing.entries.first(where: { $0.id == name }), entry.kind == .regular else {
                    throw DaemonError(message: L("请选择普通文件或目录。符号链接与特殊文件不参与传输。")
                        + " " + url.path)
                }
                roots.append(DirectoryTransferRoot(directory: listing.path, entry: entry))
            }
            return roots
        }.value
    }

    static func preview(workspace: Workspace, endpoint: ManagedFileEndpoint, path: String,
                        revision: UUID?, size: UInt64?) async throws -> FilePreviewContent {
        let limit = FilePreviewPlanner.byteLimit
        if let size, size > limit { return .truncated(size: size) }
        guard let route = endpoint.route else {
            return await Task.detached { LocalPreviewReader.read(path: path, limit: limit) }.value
        }
        guard workspace.supportsShared("sftp.content.bound_route") else { throw unavailable }
        let reply = try await workspace.sharedPost(RemoteSFTPReadWire.self, "/sftp/read",
            capability: "sftp.content.bound_route", revision: revision,
            body: RemoteSFTPReadRequest(host: route.host.name, path: path, offset: 0,
                maxBytes: Int(limit), timeoutSecs: 30, expectedRoute: .init(route: route)))
        guard reply.offset == 0, reply.encoding == "base64",
              reply.path.utf8.elementsEqual(path.utf8),
              let bytes = Data(base64Encoded: reply.contentBase64), bytes.count <= limit,
              reply.nextOffset == UInt64(bytes.count), RemoteTextEncoding.sha256Hex(bytes) == reply.sha256 else {
            throw DaemonError(message: L("文件预览回执无效。"))
        }
        if reply.truncated { return .truncated(size: reply.size) }
        guard reply.size == UInt64(bytes.count) else { throw directoryChanged }
        if bytes.isEmpty { return .empty }
        guard reply.utf8Text, !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
            return .binary
        }
        return .text(text)
    }

    static func mkdir(workspace: Workspace, endpoint: ManagedFileEndpoint, path: String,
                      revision: UUID?) async throws {
        guard let route = endpoint.route else {
            return try await Task.detached {
                try LocalFiles.change(FileRequest(operation: .mkdir, path: path))
            }.value
        }
        guard workspace.supportsShared(workspace.remoteServiceName == nil
                                      ? "sftp.mkdir_exclusive" : ManagedFilePlanner.remoteTreeCapability) else {
            throw unavailable
        }
        let reply = try await workspace.sharedPost(ExecResult.self, "/sftp/mkdir",
            capability: ManagedFilePlanner.remoteTreeCapability, revision: revision,
            body: Request(host: route.host.name, path: path, expectedRoute: .init(route: route),
                          exclusive: true), timeout: 600, bindLocalInstance: true)
        guard reply.exitCode == 0 else {
            throw DaemonError(message: reply.stderr.isEmpty ? L("创建目录失败。") : reply.stderr)
        }
    }

    static func change(workspace: Workspace, endpoint: ManagedFileEndpoint, revision: UUID?,
                       changes: [FileRequest]) async throws {
        guard let route = endpoint.route else {
            return try await Task.detached {
                for change in changes { try LocalFiles.change(change) }
            }.value
        }
        let capability = OrderedSFTPBatchModel.boundRoute
        guard workspace.supportsShared(capability), workspace.supportsShared("sftp.batch.stop_on_error") else {
            throw unavailable
        }
        let items = changes.map { change in
            let operation = switch change.operation {
            case .rename: "rename"
            default: change.directory == true ? "rm-rf" : "rm"
            }
            return OrderedSFTPItem(id: UUID(), host: route.host.name, operation: operation, path: change.path,
                expectedRoute: .init(route: route), oldPath: change.to.map { _ in change.path }, newPath: change.to)
        }
        let id = UUID()
        let received: OrderedSFTPReport
        do {
            received = try await workspace.sharedPost(OrderedSFTPReport.self, "/sftp/batch",
                capability: capability, revision: revision,
                body: OrderedSFTPRequest(batchId: id, items: items, stopOnError: true),
                timeout: 600, bindLocalInstance: true)
        } catch let error as DaemonError where error.kind == .resultUnknown {
            throw DaemonError(message: error.message + " · " + L("文件批次 ID：\(id.uuidString)"),
                              kind: .resultUnknown)
        }
        guard received.matches(id: id, items: items), received.finished else {
            throw DaemonError(message: L("文件批次 ID：\(id.uuidString)"), kind: .resultUnknown)
        }
        if let failed = received.results.first(where: { !$0.ok }) {
            let reason = failed.error?.error ?? failed.error?.message ?? L("文件操作失败。")
            throw DaemonError(message: items[failed.index].path + " · " + reason,
                              status: failed.status, kind: .response, code: failed.error?.code)
        }
        guard received.successful == items.count else {
            throw DaemonError(message: L("文件批次 ID：\(id.uuidString)"), kind: .resultUnknown)
        }
    }

    static var unavailable: DaemonError {
        DaemonError(message: L("当前服务未开放独立 SFTP。请检查服务权限或更新 daemon。"))
    }

    static var directoryChanged: DaemonError {
        DaemonError(message: L("目录内容已变化，请刷新后重试。"))
    }
}
