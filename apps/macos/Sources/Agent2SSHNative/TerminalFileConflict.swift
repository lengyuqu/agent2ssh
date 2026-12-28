import Darwin
import Foundation

/// The two regular files displayed by the terminal's single-file overwrite prompt.
struct TerminalFileConflict: Sendable {
    struct Endpoint: Sendable {
        let side: FileSide
        let directory: String
        let entry: FileEntry
        var path: String { FilePath.join(directory, entry.name) }

        func inspect(using api: any TerminalFileTransport) async throws -> Snapshot {
            try Task.checkCancellation()
            if side == .local {
                let check = Task.detached { try inspectLocal() }
                return try await withTaskCancellationHandler {
                    try await check.value
                } onCancel: {
                    check.cancel()
                }
            }
            let before = try await remoteEntry(using: api)
            try Task.checkCancellation()
            let result = try await api.run(FileRequest(operation: .directoryFingerprint, path: path))
            guard result.ok, let fingerprint = result.sha256, fingerprint.utf8.count == 64,
                  fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw TerminalFileConflict.unverified
            }
            try Task.checkCancellation()
            let after = try await remoteEntry(using: api)
            guard FileVersionHint(before) == FileVersionHint(after) else { throw TerminalFileConflict.changed }
            return Snapshot(entry: after, fingerprint: fingerprint)
        }

        private func remoteEntry(using api: any TerminalFileTransport) async throws -> FileEntry {
            let listing = try await api.list(directory)
            guard listing.path.utf8.elementsEqual(directory.utf8),
                  let found = listing.entries.first(where: { $0.id == entry.id }), found.kind == .regular else {
                throw TerminalFileConflict.changed
            }
            return found
        }

        private func inspectLocal() throws -> Snapshot {
            let url = URL(fileURLWithPath: path)
            let parent = try localParent()
            guard let before = try RemoteClientFile.version(url), let size = UInt64(exactly: before.size) else {
                throw TerminalFileConflict.changed
            }
            try Task.checkCancellation()
            let fingerprint = try DirectoryLocalFingerprint.read(path)
            try Task.checkCancellation()
            guard try RemoteClientFile.version(url) == before, try localParent() == parent else {
                throw TerminalFileConflict.changed
            }
            let entry = FileEntry(name: self.entry.name, kind: .regular, size: size,
                modifiedUnix: Double(before.modifiedSeconds) + Double(before.modifiedNanos) / 1_000_000_000)
            return Snapshot(entry: entry, fingerprint: fingerprint, localVersion: before,
                            localParent: parent)
        }

        private func localParent() throws -> LocalParent {
            guard let resolved = Darwin.realpath(directory, nil) else { throw TerminalFileConflict.changed }
            defer { free(resolved) }
            var metadata = stat()
            guard let physical = String(validatingCString: resolved),
                  physical.utf8.elementsEqual(directory.utf8),
                  lstat(directory, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else {
                throw TerminalFileConflict.changed
            }
            return LocalParent(device: metadata.st_dev, inode: metadata.st_ino)
        }
    }

    struct LocalParent: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    struct Snapshot: Equatable, Sendable {
        let entry: FileEntry
        let fingerprint: String
        var localVersion: RemoteClientFile.LocalVersion? = nil
        var localParent: LocalParent? = nil

        var version: FileVersionHint { FileVersionHint(entry) }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.entry.id == rhs.entry.id && lhs.version == rhs.version && lhs.fingerprint == rhs.fingerprint &&
                lhs.localVersion == rhs.localVersion && lhs.localParent == rhs.localParent
        }
    }

    struct Comparison: Equatable, Sendable {
        let source: Snapshot
        let destination: Snapshot

        enum SizeDifference: Equatable {
            case same, sourceLarger(UInt64), destinationLarger(UInt64), unknown
        }

        enum ModificationOrder: Equatable {
            case same, sourceNewer, destinationNewer, unknown
        }

        var contentsMatch: Bool { source.fingerprint == destination.fingerprint }

        var sizeDifference: SizeDifference {
            guard let from = source.entry.size, let to = destination.entry.size else { return .unknown }
            if from == to { return .same }
            return from > to ? .sourceLarger(from - to) : .destinationLarger(to - from)
        }

        var modificationOrder: ModificationOrder {
            guard let from = source.entry.modifiedUnix, let to = destination.entry.modifiedUnix,
                  from.isFinite, to.isFinite else { return .unknown }
            if from == to { return .same }
            return from > to ? .sourceNewer : .destinationNewer
        }

        var condition: DirectoryCopyCondition {
            DirectoryCopyCondition(source: source.version, overwriteHash: destination.fingerprint,
                                   destination: destination.version)
        }
    }

    let id = UUID()
    let plan: FileTransferPlan
    let host: String
    let attachment: UUID
    let source: Endpoint
    let destination: Endpoint
    var comparison: Comparison?
    var checking = true
    var message: String?

    init(plan: FileTransferPlan, host: String, attachment: UUID, source: FileEntry, destination: FileEntry) {
        self.plan = plan
        self.host = host
        self.attachment = attachment
        self.source = Endpoint(side: plan.direction, directory: plan.source, entry: source)
        self.destination = Endpoint(side: plan.direction.other, directory: plan.destination, entry: destination)
    }

    func inspect(using api: any TerminalFileTransport) async throws -> Comparison {
        guard api.supportsDirectoryCopy else { throw Self.unverified }
        async let sourceSnapshot = source.inspect(using: api)
        async let destinationSnapshot = destination.inspect(using: api)
        return try await Comparison(source: sourceSnapshot, destination: destinationSnapshot)
    }

    static var changed: DaemonError {
        DaemonError(message: L("源文件或目标已变化，请重新核对。"), status: 409, kind: .response)
    }

    static var unverified: DaemonError {
        DaemonError(message: L("无法核验文件内容，覆盖不可用。"))
    }
}
