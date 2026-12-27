import Foundation

enum ManagedFileEndpoint: Sendable {
    case local
    case remote(SharedHostRoute)

    var route: SharedHostRoute? {
        if case let .remote(route) = self { return route }
        return nil
    }

    var title: String {
        switch self {
        case .local: L("本机")
        case let .remote(route): route.host.name + " · " + route.host.address
        }
    }
}

enum ManagedFileCopyLocation {
    static let sameHostCapability = "sftp.managed_exchange_same_host"

    static func sameHost(_ source: ManagedFileEndpoint, _ destination: ManagedFileEndpoint) -> Bool {
        guard let from = source.route, let to = destination.route else { return false }
        return from.host.name == to.host.name
    }

    static func routes(_ source: ManagedFileEndpoint, _ destination: ManagedFileEndpoint) -> [SharedHostRoute] {
        if let from = source.route, let to = destination.route,
           RemoteEditorRoutePayload(route: from) == RemoteEditorRoutePayload(route: to) { return [from] }
        return [source.route, destination.route].compactMap { $0 }
    }

    static func validateSameHostPaths(source: String, entries: [FileEntry], destination: String) throws {
        guard !source.utf8.elementsEqual(destination.utf8) else {
            throw DaemonError(message: L("源和目标是同一个目录。"))
        }
        for entry in entries where entry.isDirectory {
            let directory = FilePath.join(source, entry.name)
            guard !destination.utf8.elementsEqual(directory.utf8),
                  !destination.utf8.starts(with: (directory + "/").utf8) else {
                throw DaemonError(message: L("不能将目录复制到自身或其子目录。"))
            }
        }
    }
}

struct ManagedFileBatchSource: Sendable {
    let endpoint: ManagedFileEndpoint
    let directory: String
    let entries: [FileEntry]
    let revision: UUID
}

struct ManagedFileUnit: Identifiable, Sendable {
    let request: ManagedTransferRequest
    let relativePath: String
    let size: UInt64?
    var id: UUID { request.transferId }
}

struct ManagedFileBatchPlan: Identifiable, Sendable {
    static let dispatchGroupSize = 32
    let id = UUID()
    let source: ManagedFileEndpoint
    let sourceDirectory: String
    let destination: ManagedFileEndpoint
    let destinationDirectory: String
    let revision: UUID
    let directories: [String]
    let files: [ManagedFileUnit]

    var routes: [SharedHostRoute] { ManagedFileCopyLocation.routes(source, destination) }
    var isSameHostCopy: Bool { ManagedFileCopyLocation.sameHost(source, destination) }
    var replacements: [ManagedFileUnit] { files.filter { $0.request.replace } }
    var isExchange: Bool { source.route != nil && destination.route != nil }
    var itemCount: Int { directories.count + files.count }
    var dispatchGroupCount: Int {
        (files.count + Self.dispatchGroupSize - 1) / Self.dispatchGroupSize
    }
}

private struct RemoteFileListRequest: Encodable, Sendable {
    let host: String
    let path: String
    let offset: Int
    let expectedRoute: RemoteEditorRoutePayload?
    let limit = 1000
    let source = "native"
}

private struct RemoteFilePage: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let name: String
        let fileType: String
        let size: UInt64?
        let modifiedUnix: UInt64?

        var fileEntry: FileEntry {
            let kind: FileEntry.Kind
            switch fileType {
            case "directory": kind = .directory
            case "file": kind = .regular
            case "symlink": kind = .symlink
            default: kind = .other
            }
            return FileEntry(name: name, kind: kind, size: size, modifiedUnix: modifiedUnix.map(Double.init))
        }
    }
    let offset: Int
    let nextOffset: Int
    let total: Int
    let entries: [Entry]
}

private struct ResolveRemotePath: Encodable, Sendable {
    let host: String
    let path: String
    let expectedRoute: RemoteEditorRoutePayload?
    let action = "resolve"
    let source = "native"
}

private struct ResolvedRemotePath: Decodable, Sendable { let path: String }

private struct ExclusiveRemoteDirectory: Encodable, Sendable {
    let host: String
    let path: String
    let expectedRoute: RemoteEditorRoutePayload?
    let exclusive = true
    let source = "native"
}

/// Preview and directory walking are read-only. Each planned regular file has
/// its own durable transfer ID, and directories appear before their children.
@MainActor
enum ManagedFilePlanner {
    static let remoteTreeCapability = "sftp.managed_exchange_tree"

    static func list(workspace: Workspace, endpoint: ManagedFileEndpoint,
                     path: String, revision: UUID, resolve: Bool = false) async throws -> FileListing {
        switch endpoint {
        case .local:
            return try await Task.detached { try LocalFiles.list(path) }.value
        case let .remote(route):
            let remote = workspace.remoteServiceName != nil
            let bound = remote || workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability)
                ? RemoteEditorRoutePayload(route: route) : nil
            let directory: String
            if resolve || !path.hasPrefix("/") {
                let result = try await workspace.sharedPost(ResolvedRemotePath.self, "/sftp/file",
                    capability: remote ? remoteTreeCapability : "sftp.file_ops", revision: revision,
                    body: ResolveRemotePath(host: route.host.name, path: path, expectedRoute: bound), timeout: 60)
                directory = result.path
            } else {
                directory = path
            }
            guard directory.hasPrefix("/") else { throw DaemonError(message: L("远程目录路径无效。")) }
            var entries: [FileEntry] = []
            var seen = Set<Data>()
            var expectedTotal: Int?
            repeat {
                try Task.checkCancellation()
                let page = try await workspace.sharedPost(RemoteFilePage.self, "/sftp/entries",
                    capability: remote ? remoteTreeCapability : "sftp.metadata", revision: revision,
                    body: RemoteFileListRequest(host: route.host.name, path: directory,
                                               offset: entries.count, expectedRoute: bound),
                    timeout: 60)
                guard page.offset == entries.count, page.nextOffset == page.offset + page.entries.count,
                      page.nextOffset <= page.total, expectedTotal == nil || expectedTotal == page.total else {
                    throw DaemonError(message: L("目录内容已变化，请重新预览。"))
                }
                expectedTotal = page.total
                for entry in page.entries.map(\.fileEntry) {
                    guard FilePath.validName(entry.name), seen.insert(entry.id).inserted else {
                        throw DaemonError(message: L("目录内容已变化，请重新预览。"))
                    }
                    entries.append(entry)
                }
                if page.nextOffset == page.total { break }
                guard !page.entries.isEmpty else { throw DaemonError(message: L("目录内容已变化，请重新预览。")) }
            } while true
            return FileListing(path: directory, entries: entries)
        }
    }

    static func build(workspace: Workspace, source: ManagedFileBatchSource,
                      destination: ManagedFileEndpoint, destinationPath: String) async throws -> ManagedFileBatchPlan {
        guard !source.entries.isEmpty, source.entries.allSatisfy(\.transferable) else {
            throw DaemonError(message: L("请选择普通文件或目录。符号链接与特殊文件不参与传输。"))
        }
        let sameHost = ManagedFileCopyLocation.sameHost(source.endpoint, destination)
        guard !sameHost || workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability) else {
            throw DaemonError(message: L("请更新所选服务以支持同主机复制。"))
        }
        let routes = ManagedFileCopyLocation.routes(source.endpoint, destination)
        try await workspace.verifySharedHostRoutes(routes, revision: source.revision)
        let from = try await list(workspace: workspace, endpoint: source.endpoint, path: source.directory,
                                  revision: source.revision, resolve: true)
        let to = try await list(workspace: workspace, endpoint: destination, path: destinationPath,
                                revision: source.revision, resolve: true)
        if sameHost {
            try ManagedFileCopyLocation.validateSameHostPaths(source: from.path, entries: source.entries, destination: to.path)
        }
        var directories: [String] = []
        var files: [ManagedFileUnit] = []
        var selectedIds = Set<Data>()
        let pinDestination = workspace.supportsShared(remoteTreeCapability)
        for chosen in source.entries {
            guard selectedIds.insert(chosen.id).inserted,
                  let entry = from.entries.first(where: { $0.id == chosen.id && $0.kind == chosen.kind }) else {
                throw DaemonError(message: L("目录内容已变化，请重新预览。"))
            }
            let existing = to.entries.first { $0.id == chosen.id }
            if let existing, !(entry.kind == .regular && existing.kind == .regular) {
                throw DaemonError(message: L("目标已有同名项目「\(entry.name)」。请先另选目录或更名。"))
            }
            if entry.isDirectory {
                let mkdirCapability = workspace.remoteServiceName == nil ? "sftp.mkdir_exclusive" : remoteTreeCapability
                guard destination.route == nil || workspace.supportsShared(mkdirCapability) else {
                    throw DaemonError(message: L("当前服务不支持并行创建目录。"))
                }
                var pending: [(String, Int)] = [(entry.name, 0)]
                var index = 0
                while index < pending.count {
                    try Task.checkCancellation()
                    let (relative, depth) = pending[index]
                    index += 1
                    guard depth < 64 else { throw DaemonError(message: L("目录深度超过 64 层。")) }
                    directories.append(FilePath.join(to.path, relative))
                    let children = try await list(workspace: workspace, endpoint: source.endpoint,
                        path: FilePath.join(from.path, relative), revision: source.revision)
                    for child in children.entries {
                        guard child.transferable, FilePath.validName(child.name) else {
                            throw DaemonError(message: L("目录包含符号链接或特殊文件「\(child.name)」。"))
                        }
                        let next = FilePath.join(relative, child.name)
                        if child.isDirectory { pending.append((next, depth + 1)) }
                        else { files.append(try unit(source.endpoint, from.path, destination, to.path, next, child.size, replace: false)) }
                        guard pending.count + files.count <= 10_000 else {
                            throw DaemonError(message: L("单个目录最多传输 10,000 项。"))
                        }
                    }
                }
            } else {
                files.append(try unit(source.endpoint, from.path, destination, to.path, entry.name,
                    entry.size, replace: existing != nil,
                    expectedDestination: pinDestination ? existing.map(ManagedTransferRequest.DestinationHint.init) : nil))
            }
            guard directories.count + files.count <= 10_000 else {
                throw DaemonError(message: L("单个批次最多传输 10,000 项。"))
            }
        }
        try await workspace.verifySharedHostRoutes(routes, revision: source.revision)
        return ManagedFileBatchPlan(source: source.endpoint, sourceDirectory: from.path,
            destination: destination, destinationDirectory: to.path, revision: source.revision,
            directories: directories, files: files)
    }

    private static func unit(_ source: ManagedFileEndpoint, _ from: String, _ destination: ManagedFileEndpoint,
                             _ to: String, _ relative: String, _ size: UInt64?, replace: Bool,
                             expectedDestination: ManagedTransferRequest.DestinationHint? = nil) throws -> ManagedFileUnit {
        let sourcePath = FilePath.join(from, relative)
        let destinationPath = FilePath.join(to, relative)
        let request: ManagedTransferRequest
        switch (source, destination) {
        case let (.local, .remote(route)):
            request = ManagedTransferRequest(host: route.host.name, operation: "upload", path: destinationPath,
                localPath: sourcePath, transferId: UUID(), replace: replace)
        case let (.remote(route), .local):
            request = ManagedTransferRequest(host: route.host.name, operation: "download", path: sourcePath,
                localPath: destinationPath, transferId: UUID(), replace: replace)
        case let (.remote(sourceRoute), .remote(destinationRoute)):
            request = ManagedTransferRequest(host: sourceRoute.host.name, operation: "exchange", path: sourcePath,
                localPath: nil, transferId: UUID(), replace: replace,
                destinationHost: destinationRoute.host.name, destinationPath: destinationPath,
                expectedRoutes: ManagedFileCopyLocation.routes(source, destination).map(RemoteEditorRoutePayload.init),
                expectedDestination: expectedDestination)
        default:
            throw DaemonError(message: L("请选择远端传输目标。"))
        }
        return ManagedFileUnit(request: request, relativePath: relative, size: size)
    }

    static func createDirectory(workspace: Workspace, endpoint: ManagedFileEndpoint, path: String,
                                revision: UUID) async throws {
        switch endpoint {
        case .local:
            try await Task.detached {
                try LocalFiles.change(FileRequest(operation: .mkdir, path: path))
            }.value
        case let .remote(route):
            let remote = workspace.remoteServiceName != nil
            let bound = remote || workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability)
                ? RemoteEditorRoutePayload(route: route) : nil
            let result = try await workspace.sharedPost(ExecResult.self, "/sftp/mkdir",
                capability: remote ? remoteTreeCapability : "sftp.mkdir_exclusive", revision: revision,
                body: ExclusiveRemoteDirectory(host: route.host.name, path: path, expectedRoute: bound), timeout: 600)
            guard result.exitCode == 0 else {
                throw DaemonError(message: result.stderr.isEmpty ? L("创建目录失败。") : result.stderr)
            }
        }
    }
}
