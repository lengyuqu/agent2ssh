import CryptoKit
import Darwin
import Foundation

struct DirectoryTransferRoot: Identifiable, Sendable {
    let directory: String
    let entry: FileEntry
    var path: String { FilePath.join(directory, entry.name) }
    var id: Data { Data(path.utf8) }
}

struct DirectoryTransferPreview: Identifiable, Sendable {
    enum Decision: String, CaseIterable, Sendable {
        case skip, overwrite, keepBoth

        var title: String {
            switch self {
            case .skip: L("跳过")
            case .overwrite: L("覆盖")
            case .keepBoth: L("保留两份")
            }
        }
    }

    struct Conflict: Identifiable, Sendable {
        let id: Int
        let path: String
        let source: FileEntry.Kind
        let destination: FileEntry.Kind?
        var allowsOverwrite = true
        var destinationPath: String? = nil
        var duplicateSource: String? = nil
        var sourcePath: String? = nil

        var options: [Decision] {
            guard source == .regular || source == .directory else { return [.skip] }
            return allowsOverwrite && source == .regular && destination == .regular
                ? [.skip, .overwrite, .keepBoth] : [.skip, .keepBoth]
        }
    }

    fileprivate struct Item: Sendable {
        let id = UUID()
        let parent: Int?
        let path: String
        let source: String
        let entry: FileEntry
        let existing: FileEntry?
        let overwriteSHA256: String?
        let conflict: Conflict?
    }

    let id = UUID()
    let plan: FileTransferPlan
    let host: String
    let revision: UUID
    let terminal: UUID
    let targetNames: DirectoryTargetNames
    private let tree: Tree
    var conflicts: [Conflict] { tree.conflicts }
    var count: Int { tree.count }
    var singleFile: FileEntry? {
        guard tree.items.count == 1, let entry = tree.items.first?.entry, entry.kind == .regular,
              tree.items.first?.conflict == nil else { return nil }
        return entry
    }

    func versions(for conflict: Conflict) -> (FileEntry, FileEntry)? {
        guard let item = tree.items.first(where: { $0.conflict?.id == conflict.id }),
              let existing = item.existing else { return nil }
        return (item.entry, existing)
    }

    struct Tree: Sendable {
        let source: String
        let destination: String
        let targetNames: DirectoryTargetNames
        let hasMultipleSourceDirectories: Bool
        fileprivate let items: [Item]
        fileprivate let reserved: [Int?: Set<Data>]
        var conflicts: [Conflict] { items.compactMap(\.conflict) }
        var count: Int { items.count }
        var fileCount: Int { items.filter { $0.entry.kind == .regular }.count }
        var directoryCount: Int { items.filter { $0.entry.isDirectory }.count }

        func resolve(_ choices: [Int: Decision]) throws -> (steps: [DirectoryTransferStep], skipped: Int) {
            try DirectoryTransferPreview.resolveTree(self, choices: choices)
        }
    }

    @MainActor static func build(plan: FileTransferPlan, host: String, terminal: UUID, revision: UUID,
                                 targetNames: DirectoryTargetNames, matchSelectedVersion: Bool = false,
                                 list: (FileSide, String) async throws -> FileListing,
                                 fingerprint: (FileSide, String) async throws -> String) async throws -> Self {
        let tree = try await buildTree(source: plan.source, destination: plan.destination, side: plan.direction,
            selected: plan.entries, targetNames: targetNames, matchSelectedVersion: matchSelectedVersion,
            sourceRoots: plan.sourceRoots,
            list: list, fingerprint: fingerprint)
        return Self(plan: plan, host: host, revision: revision, terminal: terminal, targetNames: targetNames, tree: tree)
    }

    @MainActor static func buildTree(source: String, destination: String, side: FileSide, selected: [FileEntry],
                                     targetNames: DirectoryTargetNames, matchSelectedVersion: Bool = false,
                                     allowOverwrite: Bool = true,
                                     sourceRoots: [DirectoryTransferRoot]? = nil,
                                     list: (FileSide, String) async throws -> FileListing,
                                     fingerprint: (FileSide, String) async throws -> String) async throws -> Tree {
        var items: [Item] = []
        var reserved: [Int?: Set<Data>] = [:]
        var current: [Data: [Data: FileEntry]] = [:]
        func indexed(_ entries: [FileEntry]) throws -> [Data: FileEntry] {
            var result: [Data: FileEntry] = [:]
            for entry in entries {
                guard result.updateValue(entry, forKey: entry.id) == nil else {
                    throw DaemonError(message: L("目录内容已变化，请重新预览。"))
                }
            }
            return result
        }

        func sourceEntries(_ directory: String) async throws -> [Data: FileEntry] {
            let id = Data(directory.utf8)
            if let cached = current[id] { return cached }
            let listing = try await checkedListing(side, directory, list)
            let result = try indexed(listing.entries)
            current[id] = result
            return result
        }

        let chosen: [DirectoryTransferRoot]
        if let sourceRoots {
            var physicalPaths = Set<Data>()
            var roots: [DirectoryTransferRoot] = []
            for root in sourceRoots {
                try Task.checkCancellation()
                guard physicalPaths.insert(root.id).inserted,
                      let actual = try await sourceEntries(root.directory)[root.entry.id],
                      actual.transferable, actual.kind == root.entry.kind,
                      FileVersionHint(actual) == FileVersionHint(root.entry) else {
                    throw DaemonError(message: L("源项目已变化，请刷新目录后重新选择。") + " " + root.path)
                }
                roots.append(DirectoryTransferRoot(directory: root.directory, entry: actual))
            }
            chosen = roots
        } else {
            let listing = try await checkedListing(side, source, list)
            let current = try indexed(listing.entries)
            let selectedIds = Set(selected.map(\.id))
            let ordered = matchSelectedVersion ? selected : listing.entries.filter { selectedIds.contains($0.id) }
            chosen = ordered.compactMap { entry in
                guard let actual = current[entry.id], actual.transferable,
                      !matchSelectedVersion || actual.kind == entry.kind && FileVersionHint(actual) == FileVersionHint(entry)
                else { return nil }
                return DirectoryTransferRoot(directory: source, entry: actual)
            }
            guard chosen.count == selected.count, Set(chosen.map(\.id)).count == chosen.count else {
                throw DaemonError(message: L("源项目已变化，请刷新目录后重新选择。"))
            }
        }

        func walk(parent: Int?, destination: String?, relative: String,
                  roots: [DirectoryTransferRoot], depth: Int) async throws {
            guard depth < 64 else { throw DaemonError(message: L("目录深度超过 64 层。")) }
            var existing: [Data: FileEntry] = [:]
            if let destination {
                for row in try await checkedListing(side.other, destination, list).entries {
                    guard existing.updateValue(row, forKey: targetNames.key(row.name)) == nil else {
                        throw DaemonError(message: L("目录内容已变化，请重新预览。"))
                    }
                }
            }
            var used = Set(existing.keys)
            used.formUnion(roots.map { targetNames.key($0.entry.name) })
            var siblings: [Data: String] = [:]
            reserved[parent] = used

            for root in roots {
                try Task.checkCancellation()
                let entry = root.entry
                guard FilePath.validName(entry.name) else {
                    throw DaemonError(message: L("目录包含无法传输的名称。"))
                }
                let path = relative.isEmpty ? entry.name : FilePath.join(relative, entry.name)
                let from = root.path
                let key = targetNames.key(entry.name)
                let duplicate = siblings[key]
                if duplicate == nil { siblings[key] = from }
                if duplicate != nil, parent != nil || sourceRoots == nil {
                    throw DaemonError(message: L("目标文件系统将同一目录下的多个源名称视为相同，请先重命名。"))
                }
                let match = existing[key]
                let index = items.count
                let intoDirectory = duplicate == nil && entry.isDirectory && match?.isDirectory == true
                let conflict = !entry.transferable || duplicate != nil || (match != nil && !intoDirectory)
                    ? Conflict(id: index, path: path, source: entry.kind, destination: match?.kind,
                               allowsOverwrite: allowOverwrite && duplicate == nil,
                               destinationPath: match.flatMap { entry in destination.map { FilePath.join($0, entry.name) } },
                               duplicateSource: duplicate, sourcePath: sourceRoots == nil ? nil : from) : nil
                var hash: String?
                if allowOverwrite, duplicate == nil, entry.kind == .regular, let match, match.kind == .regular, let destination {
                    hash = try await fingerprint(side.other, FilePath.join(destination, match.name))
                }
                items.append(Item(parent: parent, path: path, source: from, entry: entry, existing: match,
                                  overwriteSHA256: hash, conflict: conflict))
                guard items.count <= 10_000 else { throw DaemonError(message: L("单个目录最多传输 10,000 项。")) }
                if entry.isDirectory {
                    let subtree = try await checkedListing(side, from, list)
                    let to = intoDirectory ? destination.map { FilePath.join($0, match?.name ?? entry.name) } : nil
                    let children = subtree.entries.map { DirectoryTransferRoot(directory: from, entry: $0) }
                    try await walk(parent: index, destination: to, relative: path, roots: children, depth: depth + 1)
                }
            }
        }

        try await walk(parent: nil, destination: destination, relative: "", roots: chosen, depth: 0)
        return Tree(source: source, destination: destination, targetNames: targetNames,
                    hasMultipleSourceDirectories: sourceRoots != nil, items: items, reserved: reserved)
    }

    @MainActor static func checkedListing(_ side: FileSide, _ path: String,
                               _ list: (FileSide, String) async throws -> FileListing) async throws -> FileListing {
        let listing = try await list(side, path)
        guard listing.path.utf8.elementsEqual(path.utf8) else {
            throw DaemonError(message: L("目录位置已变化：\(path)"))
        }
        return listing
    }

    func resolve(_ choices: [Int: Decision]) throws -> (steps: [DirectoryTransferStep], skipped: Int) {
        try tree.resolve(choices)
    }

    private static func resolveTree(_ tree: Tree, choices: [Int: Decision]) throws -> (steps: [DirectoryTransferStep], skipped: Int) {
        var destinations: [Int: String] = [:]
        var reserved = tree.reserved
        var steps: [DirectoryTransferStep] = []
        for (index, item) in tree.items.enumerated() {
            let parent = item.parent.flatMap { destinations[$0] }
            if item.parent != nil && parent == nil { continue }
            let base = parent ?? tree.destination
            let choice = item.conflict.map { choices[$0.id, default: .skip] }
            if let conflict = item.conflict, let choice, !conflict.options.contains(choice) {
                throw DaemonError(message: L("此项目无法使用选定的冲突处理方式。"))
            }
            if choice == .skip { continue }
            var name = item.existing?.name ?? item.entry.name
            if choice == .keepBoth {
                name = try tree.targetNames.availableCopy(of: item.entry, reserved: reserved[item.parent, default: []])
                reserved[item.parent, default: []].insert(tree.targetNames.key(name))
            }
            let destination = FilePath.join(base, name)
            let kind: DirectoryTransferStep.Kind
            if item.entry.isDirectory {
                destinations[index] = destination
                kind = item.existing?.isDirectory == true && choice == nil ? .existingDirectory : .createDirectory
            } else {
                kind = .file
            }
            steps.append(DirectoryTransferStep(id: item.id, kind: kind, relativePath: item.path,
                source: item.source, destination: destination,
                version: FileVersionHint(item.entry), overwriteSHA256: choice == .overwrite ? item.overwriteSHA256 : nil,
                targetVersion: choice == .overwrite ? item.existing.map(FileVersionHint.init) : nil))
        }
        return (steps, tree.items.count - steps.count)
    }
}

struct DirectoryTargetNames: Sendable {
    let local: Bool
    var caseSensitive = true

    func key(_ name: String) -> Data {
        guard local else { return Data(name.utf8) }
        let nfc = name.precomposedStringWithCanonicalMapping
        return Data((caseSensitive ? nfc : nfc.folding(options: .caseInsensitive, locale: nil)).utf8)
    }

    func availableCopy(of entry: FileEntry, reserved: Set<Data>) throws -> String {
        let ext = entry.isDirectory ? "" : (entry.name as NSString).pathExtension
        let base = ext.isEmpty ? entry.name : String(entry.name.dropLast(ext.count + 1))
        let suffix = ext.isEmpty ? "" : "." + ext
        for index in 1...10_001 {
            let marker = " (\(index))"
            let budget = 255 - marker.utf8.count - suffix.utf8.count
            guard budget > 0 else { break }
            var prefix = ""
            var length = 0
            for character in base {
                let width = String(character).utf8.count
                if length + width > budget { break }
                prefix.append(character)
                length += width
            }
            let candidate = prefix + marker + suffix
            if !reserved.contains(key(candidate)) { return candidate }
        }
        throw DaemonError(message: L("无法为「\(entry.name)」找到可用的副本名称。"))
    }
}

struct DirectoryTransferStep: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case existingDirectory, createDirectory, file }
    let id: UUID
    let kind: Kind
    let relativePath: String
    let source: String
    let destination: String
    let version: FileVersionHint
    let overwriteSHA256: String?
    let targetVersion: FileVersionHint?

    init(id: UUID = UUID(), kind: Kind, relativePath: String, source: String, destination: String,
         version: FileVersionHint, overwriteSHA256: String?, targetVersion: FileVersionHint? = nil) {
        self.id = id
        self.kind = kind
        self.relativePath = relativePath
        self.source = source
        self.destination = destination
        self.version = version
        self.overwriteSHA256 = overwriteSHA256
        self.targetVersion = targetVersion
    }
}

struct DirectoryTransferRun: Sendable {
    let taskID: UUID
    let direction: FileSide
    let destination: String
    let steps: [DirectoryTransferStep]
    let skipped: Int
    let hostKey: String?
    let terminal: UUID
    var next = 0
    var attempted = false
    var mkdirUnconfirmed = false
    var remaining: Int { steps.count - next }
}

enum DirectoryLocalFingerprint {
    static func read(_ path: String) throws -> String {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else {
            throw DaemonError(message: L("目标已变化：\(path)"))
        }
        var hash = SHA256()
        while let data = try file.read(upToCount: 256 * 1_024), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct DirectoryLocalCreate {
    static func run(_ path: String) throws {
        let parent = FilePath.parent(path)
        let fd = Darwin.open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var actual = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &actual) == 0,
              actual.prefix(while: { $0 != 0 }).map({ UInt8(bitPattern: $0) }).elementsEqual(parent.utf8) else {
            throw DaemonError(message: L("目录位置已变化：\(parent)"))
        }
        let name = (path as NSString).lastPathComponent
        guard mkdirat(fd, name, 0o777) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
