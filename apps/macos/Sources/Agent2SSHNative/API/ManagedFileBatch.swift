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
    var sourceRoots: [DirectoryTransferRoot]? = nil
}

struct ManagedFileUnit: Identifiable, Sendable {
    let request: ManagedTransferRequest
    let relativePath: String
    let size: UInt64?
    var id: UUID { request.transferId }
}

struct ManagedFileBatchPlan: Identifiable, Sendable {
    static let dispatchGroupSize = 32
    let id: UUID
    let source: ManagedFileEndpoint
    let sourceDirectory: String
    let destination: ManagedFileEndpoint
    let destinationDirectory: String
    let revision: UUID
    let directories: [String]
    let files: [ManagedFileUnit]
    let preview: ManagedFileBatchPreview?

    init(id: UUID = UUID(), source: ManagedFileEndpoint, sourceDirectory: String, destination: ManagedFileEndpoint,
         destinationDirectory: String, revision: UUID, directories: [String], files: [ManagedFileUnit],
         preview: ManagedFileBatchPreview? = nil) {
        self.id = id
        self.source = source
        self.sourceDirectory = sourceDirectory
        self.destination = destination
        self.destinationDirectory = destinationDirectory
        self.revision = revision
        self.directories = directories
        self.files = files
        self.preview = preview
    }

    var routes: [SharedHostRoute] { ManagedFileCopyLocation.routes(source, destination) }
    var isSameHostCopy: Bool { ManagedFileCopyLocation.sameHost(source, destination) }
    var replacements: [ManagedFileUnit] { files.filter { $0.request.replace } }
    var isExchange: Bool { source.route != nil && destination.route != nil }
    var itemCount: Int { directories.count + files.count }
    var dispatchGroupCount: Int {
        (files.count + Self.dispatchGroupSize - 1) / Self.dispatchGroupSize
    }
}

struct ManagedFileBatchPreview: Sendable {
    let tree: DirectoryTransferPreview.Tree
    let bindsVersions: Bool
}

private struct RemoteFileListRequest: Encodable, Sendable {
    let host: String
    let path: String
    let offset: Int
    let expectedRoute: RemoteEditorRoutePayload?
    let limit = 1000
    let source = "native"
}

struct RemoteFilePage: Decodable, Sendable {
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
            return FileEntry(name: name, kind: kind, size: size, modifiedUnix: modifiedUnix.map { Double($0) })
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
    var action = "resolve"
    let source = "native"
}

private struct ResolvedRemotePath: Decodable, Sendable { let path: String }
private struct ManagedFileFingerprint: Decodable, Sendable { let sha256: String }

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
    static let previewCapability = "sftp.managed_batch_preview"

    static func list(workspace: Workspace, endpoint: ManagedFileEndpoint,
                     path: String, revision: UUID, resolve: Bool = false) async throws -> FileListing {
        switch endpoint {
        case .local:
            return try await Task.detached { try LocalFiles.list(path) }.value
        case let .remote(route):
            let bound = RemoteEditorRoutePayload(route: route)
            let directory: String
            if resolve || !path.hasPrefix("/") {
                let result = try await workspace.sharedPost(ResolvedRemotePath.self, "/sftp/file",
                    capability: workspace.remoteServiceName == nil ? "sftp.file_ops" : remoteTreeCapability, revision: revision,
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
                    capability: workspace.remoteServiceName == nil ? "sftp.metadata" : remoteTreeCapability, revision: revision,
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
        guard source.endpoint.route != nil || destination.route != nil,
              workspace.remoteServiceName == nil || (source.endpoint.route != nil && destination.route != nil) else {
            throw DaemonError(message: L("请选择远端传输目标。"))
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
        var names = DirectoryTargetNames(local: destination.route == nil)
        if names.local {
            let url = URL(fileURLWithPath: to.path, isDirectory: true)
            names.caseSensitive = try url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames ?? false
        }
        let bindsVersions = workspace.supportsShared(previewCapability)
        let tree = try await DirectoryTransferPreview.buildTree(source: from.path, destination: to.path, side: .local,
            selected: source.entries, targetNames: names, matchSelectedVersion: true, allowOverwrite: bindsVersions,
            sourceRoots: source.sourceRoots,
            list: { side, path in
                if side == .local, path.utf8.elementsEqual(from.path.utf8) { return from }
                if side == .remote, path.utf8.elementsEqual(to.path.utf8) { return to }
                return try await list(workspace: workspace, endpoint: side == .local ? source.endpoint : destination,
                                      path: path, revision: source.revision, resolve: true)
            }, fingerprint: { _, path in
                try await fingerprint(workspace: workspace, endpoint: destination, path: path, revision: source.revision)
            })
        let preview = ManagedFileBatchPreview(tree: tree, bindsVersions: bindsVersions)
        let draft = ManagedFileBatchPlan(source: source.endpoint, sourceDirectory: from.path,
            destination: destination, destinationDirectory: to.path, revision: source.revision,
            directories: [], files: [], preview: preview)
        let steps = try tree.resolve([:]).steps
        try checkDirectoryCapability(steps, plan: draft, workspace: workspace)
        try await workspace.verifySharedHostRoutes(routes, revision: source.revision)
        return resolved(draft, steps: steps, bindsVersions: bindsVersions, preview: preview)
    }

    static func confirm(workspace: Workspace, plan: ManagedFileBatchPlan,
                        choices: [Int: DirectoryTransferPreview.Decision]) async throws -> ManagedFileBatchPlan {
        try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
        guard let preview = plan.preview else { return plan }
        guard !preview.bindsVersions || workspace.supportsShared(previewCapability) else {
            throw DaemonError(message: L("目录内容已变化，请重新预览。"))
        }
        let steps = try preview.tree.resolve(choices).steps
        try checkDirectoryCapability(steps, plan: plan, workspace: workspace)
        try await validate(steps, plan: plan, names: preview.tree.targetNames, workspace: workspace)
        try await workspace.verifySharedHostRoutes(plan.routes, revision: plan.revision)
        try Task.checkCancellation()
        return resolved(plan, steps: steps, bindsVersions: preview.bindsVersions)
    }

    private static func validate(_ steps: [DirectoryTransferStep], plan: ManagedFileBatchPlan,
                                 names: DirectoryTargetNames, workspace: Workspace) async throws {
        var sourceEntries: [Data: [Data: FileEntry]] = [:]
        var targetEntries: [Data: [Data: FileEntry]] = [:]
        var plannedDirectories = Set<Data>()
        let sourceNames = DirectoryTargetNames(local: false)
        for step in steps {
            try Task.checkCancellation()
            let sourceParent = FilePath.parent(step.source)
            let targetParent = FilePath.parent(step.destination)
            // SFTP names can differ only by Unicode normalization. Use the
            // physical UTF-8 path for every lookup and planned directory key.
            let sourceKey = Data(sourceParent.utf8)
            let targetKey = Data(targetParent.utf8)
            if sourceEntries[sourceKey] == nil {
                sourceEntries[sourceKey] = try await entries(workspace: workspace, endpoint: plan.source,
                    dir: sourceParent, revision: plan.revision, names: sourceNames)
            }
            guard let original = sourceEntries[sourceKey]?[Data(entryName(step.source).utf8)],
                  original.kind == (step.kind == .file ? .regular : .directory),
                  FileVersionHint(original) == step.version else {
                throw DaemonError(message: L("源项目已变化，请刷新目录后重新选择。") + " " + step.source)
            }
            let target: FileEntry?
            if plannedDirectories.contains(Data(targetParent.utf8)) {
                target = nil
            } else {
                if targetEntries[targetKey] == nil {
                    targetEntries[targetKey] = try await entries(workspace: workspace, endpoint: plan.destination,
                        dir: targetParent, revision: plan.revision, names: names)
                }
                target = targetEntries[targetKey]?[names.key(String(entryName(step.destination)))]
            }

            let unchanged: Bool
            switch step.kind {
            case .existingDirectory:
                unchanged = target?.isDirectory == true && target?.id == Data(entryName(step.destination).utf8)
            case .createDirectory:
                unchanged = target == nil
                plannedDirectories.insert(Data(step.destination.utf8))
            case .file:
                if let hash = step.overwriteSHA256, let target, target.kind == .regular,
                   target.id == Data(entryName(step.destination).utf8),
                   FileVersionHint(target) == step.targetVersion {
                    unchanged = try await fingerprint(workspace: workspace, endpoint: plan.destination,
                        path: step.destination, revision: plan.revision) == hash
                } else {
                    unchanged = step.overwriteSHA256 == nil && target == nil
                }
            }
            guard unchanged else { throw DaemonError(message: L("目标已变化：\(step.destination)")) }
        }
    }

    private static func entryName(_ path: String) -> Substring {
        path.split(separator: "/").last ?? ""
    }

    private static func entries(workspace: Workspace, endpoint: ManagedFileEndpoint, dir: String,
                                revision: UUID, names: DirectoryTargetNames) async throws -> [Data: FileEntry] {
        let listing = try await list(workspace: workspace, endpoint: endpoint, path: dir, revision: revision, resolve: true)
        guard listing.path.utf8.elementsEqual(dir.utf8) else {
            throw DaemonError(message: L("目录位置已变化：\(dir)"))
        }
        var entries: [Data: FileEntry] = [:]
        for item in listing.entries {
            guard entries.updateValue(item, forKey: names.key(item.name)) == nil else {
                throw DaemonError(message: L("目录内容已变化，请重新预览。"))
            }
        }
        return entries
    }

    private static func fingerprint(workspace: Workspace, endpoint: ManagedFileEndpoint,
                                    path: String, revision: UUID) async throws -> String {
        switch endpoint {
        case .local:
            return try await Task.detached { try DirectoryLocalFingerprint.read(path) }.value
        case let .remote(route):
            let result = try await workspace.sharedPost(ManagedFileFingerprint.self, "/sftp/file",
                capability: previewCapability, revision: revision,
                body: ResolveRemotePath(host: route.host.name, path: path,
                    expectedRoute: RemoteEditorRoutePayload(route: route), action: "fingerprint"), timeout: 600)
            return result.sha256
        }
    }

    private static func checkDirectoryCapability(_ steps: [DirectoryTransferStep], plan: ManagedFileBatchPlan,
                                                 workspace: Workspace) throws {
        let capability = workspace.remoteServiceName == nil ? "sftp.mkdir_exclusive" : remoteTreeCapability
        if plan.destination.route != nil, steps.contains(where: { $0.kind == .createDirectory }),
           !workspace.supportsShared(capability) {
            throw DaemonError(message: L("当前服务不支持并行创建目录。"))
        }
    }

    private static func resolved(_ plan: ManagedFileBatchPlan, steps: [DirectoryTransferStep], bindsVersions: Bool,
                                 preview: ManagedFileBatchPreview? = nil) -> ManagedFileBatchPlan {
        let directories = steps.filter { $0.kind == .createDirectory }.map(\.destination)
        let files = steps.filter { $0.kind == .file }.map { step in
            let replace = step.overwriteSHA256 != nil
            let routes = plan.routes.map(RemoteEditorRoutePayload.init)
            let guardVersion = bindsVersions ? DirectoryCopyCondition(source: step.version,
                overwriteHash: step.overwriteSHA256, destination: step.targetVersion) : nil
            let request: ManagedTransferRequest
            switch (plan.source.route, plan.destination.route) {
            case let (origin?, target?):
                request = ManagedTransferRequest(host: origin.host.name, operation: "exchange", path: step.source,
                    localPath: nil, transferId: step.id, replace: replace,
                    destinationHost: target.host.name, destinationPath: step.destination,
                    expectedRoutes: routes, directoryCopy: guardVersion)
            case let (nil, target?):
                request = ManagedTransferRequest(host: target.host.name, operation: "upload", path: step.destination,
                    localPath: step.source, transferId: step.id, replace: replace,
                    expectedRoutes: bindsVersions ? routes : nil, directoryCopy: guardVersion)
            case let (origin?, nil):
                request = ManagedTransferRequest(host: origin.host.name, operation: "download", path: step.source,
                    localPath: step.destination, transferId: step.id, replace: replace,
                    expectedRoutes: bindsVersions ? routes : nil, directoryCopy: guardVersion)
            case (nil, nil):
                preconditionFailure("A managed transfer requires a remote route")
            }
            return ManagedFileUnit(request: request, relativePath: step.relativePath, size: step.version.size)
        }
        return ManagedFileBatchPlan(id: plan.id, source: plan.source, sourceDirectory: plan.sourceDirectory,
            destination: plan.destination, destinationDirectory: plan.destinationDirectory, revision: plan.revision,
            directories: directories, files: files, preview: preview)
    }

    static func createDirectory(workspace: Workspace, endpoint: ManagedFileEndpoint, path: String,
                                revision: UUID) async throws {
        switch endpoint {
        case .local:
            try await Task.detached {
                try DirectoryLocalCreate.run(path)
            }.value
        case let .remote(route):
            let bound = RemoteEditorRoutePayload(route: route)
            let result = try await workspace.sharedPost(ExecResult.self, "/sftp/mkdir",
                capability: workspace.remoteServiceName == nil ? "sftp.mkdir_exclusive" : remoteTreeCapability, revision: revision,
                body: ExclusiveRemoteDirectory(host: route.host.name, path: path, expectedRoute: bound), timeout: 600)
            guard result.exitCode == 0 else {
                throw DaemonError(message: result.stderr.isEmpty ? L("创建目录失败。") : result.stderr)
            }
        }
    }
}
