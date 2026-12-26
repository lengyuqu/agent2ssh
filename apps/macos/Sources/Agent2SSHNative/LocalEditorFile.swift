import Darwin
import Foundation

struct LocalEditorTarget: Sendable {
    let paneID: UUID
    let originTitle: String
    let url: URL

    var directory: URL { url.deletingLastPathComponent() }
}

struct LocalEditorFileVersion: Codable, Equatable, Sendable {
    struct Identity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    let directory: Identity
    let file: Identity
    let mode: mode_t
    let owner: uid_t
    let group: gid_t
    let flags: UInt32
    let modifiedSeconds: time_t
    let modifiedNanoseconds: Int
    let changedSeconds: time_t
    let changedNanoseconds: Int
    let size: off_t

    init(_ info: stat, directory: Identity) {
        self.directory = directory
        file = Identity(info)
        mode = info.st_mode
        owner = info.st_uid
        group = info.st_gid
        flags = info.st_flags
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
        size = info.st_size
    }

    // Renaming can change ctime. After exchanging the two names, verify the
    // displaced inode, its content, and the metadata a rename leaves intact.
    func matchesAfterRename(_ other: Self) -> Bool {
        directory == other.directory && file == other.file && mode == other.mode
            && owner == other.owner && group == other.group && flags == other.flags
            && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
            && size == other.size
    }
}

enum LocalEditorFileError: LocalizedError, Sendable {
    case missing, specialFile, noPermission, tooLarge, changed
    case system(Int32)
    case unconfirmed(recoveryPath: String?, staged: LocalEditorFileVersion.Identity)

    var errorDescription: String? {
        switch self {
        case .missing: return L("本机文件已不存在或已移动。")
        case .specialFile: return L("本机目标是目录、符号链接或特殊文件。")
        case .noPermission: return L("无法以所需权限访问本机文件或其所在目录。")
        case .tooLarge: return L("文件超过 5 MiB 编辑上限。")
        case .changed: return L("本机文件或其所在目录已变化。")
        case .system(let code):
            return NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription
        case .unconfirmed(let recoveryPath, _):
            if let recoveryPath {
                return L("文件在保存期间再次变化。请核对原路径和暂存副本：\(recoveryPath)")
            }
            return L("保存后无法确认本机路径上的内容。")
        }
    }

    static func posix(_ code: Int32 = errno) -> Self {
        switch code {
        case ENOENT: return .missing
        case ELOOP, ENOTDIR, EISDIR: return .specialFile
        case EACCES, EPERM, EROFS: return .noPermission
        default: return .system(code)
        }
    }
}

enum LocalEditorFile {
    private static let queue = DispatchQueue(label: "agent2ssh.local-editor", qos: .userInitiated)

    static func read(_ url: URL) async throws -> RemoteEditorReadPage {
        try await perform {
            try withDirectory(url) { directory in
                let page = try readEntry(url.lastPathComponent, in: directory, checkWriteAccess: true)
                try requireSameDirectory(url, directory)
                return page
            }
        }
    }

    static func write(_ url: URL, bytes: Data, expected: LocalEditorFileVersion,
                      expectedSHA256: String) async throws -> RemoteEditorReadPage {
        guard bytes.count <= RemoteEditorLimits.maxBytes else { throw LocalEditorFileError.tooLarge }
        try Task.checkCancellation()
        return try await perform {
            try withDirectory(url) { directory in
                try replace(url, in: directory, bytes: bytes, expected: expected, expectedSHA256: expectedSHA256)
            }
        }
    }

    static func saveRecoveryCopy(_ record: FileDraftRecord, to url: URL) async throws {
        try await perform {
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
            let name = url.lastPathComponent
            guard FilePath.validName(name) else { throw LocalEditorFileError.specialFile }
            let destination = parent.appendingPathComponent(name)
            if case .local(let path, _) = record.target {
                let original = URL(fileURLWithPath: path)
                let frozen = original.deletingLastPathComponent().resolvingSymlinksInPath()
                    .appendingPathComponent(original.lastPathComponent)
                guard frozen.path != destination.path else { throw LocalEditorFileError.changed }
            }
            try withDirectory(destination) { directory in
                let temporary = ".agent2ssh-recovered-\(UUID().uuidString)"
                let fd = openat(directory.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw LocalEditorFileError.posix() }
                defer {
                    close(fd)
                    _ = unlinkat(directory.descriptor, temporary, 0)
                }
                try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: record.bytes)
                guard fsync(fd) == 0 else { throw LocalEditorFileError.posix() }
                try requireSameDirectory(destination, directory)
                guard renameatx_np(directory.descriptor, temporary, directory.descriptor, name,
                                   UInt32(RENAME_EXCL)) == 0 else { throw LocalEditorFileError.posix() }
                let page = try readEntry(name, in: directory)
                guard page.bytes == record.bytes, fsync(directory.descriptor) == 0 else {
                    throw LocalEditorFileError.changed
                }
            }
        }
    }

    private static func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private struct Directory {
        let descriptor: Int32
        let identity: LocalEditorFileVersion.Identity
    }

    private static func withDirectory<T>(_ url: URL, _ operation: (Directory) throws -> T) throws -> T {
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw LocalEditorFileError.posix() }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw LocalEditorFileError.posix() }
        return try operation(Directory(descriptor: descriptor, identity: .init(info)))
    }

    private static func requireSameDirectory(_ url: URL, _ directory: Directory) throws {
        var current = stat()
        guard stat(url.deletingLastPathComponent().path, &current) == 0,
              LocalEditorFileVersion.Identity(current) == directory.identity else {
            throw LocalEditorFileError.changed
        }
    }

    private static func entryVersion(_ name: String, in directory: Directory) throws -> LocalEditorFileVersion {
        var info = stat()
        guard fstatat(directory.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw LocalEditorFileError.posix()
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw LocalEditorFileError.specialFile }
        return LocalEditorFileVersion(info, directory: directory.identity)
    }

    private static func openEntry(_ name: String, in directory: Directory, flags: Int32) throws -> Int32 {
        let descriptor = openat(directory.descriptor, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw LocalEditorFileError.posix() }
        return descriptor
    }

    private static func readEntry(_ name: String, in directory: Directory,
                                  checkWriteAccess: Bool = false) throws -> RemoteEditorReadPage {
        let version = try entryVersion(name, in: directory)
        let descriptor = try openEntry(name, in: directory, flags: O_RDONLY)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw LocalEditorFileError.posix() }
        guard LocalEditorFileVersion(info, directory: directory.identity) == version else {
            throw LocalEditorFileError.changed
        }
        guard version.size <= RemoteEditorLimits.maxBytes else { throw LocalEditorFileError.tooLarge }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let bytes = try handle.read(upToCount: RemoteEditorLimits.maxBytes + 1) ?? Data()
        guard bytes.count <= RemoteEditorLimits.maxBytes else { throw LocalEditorFileError.tooLarge }
        guard bytes.count == version.size, try entryVersion(name, in: directory) == version else {
            throw LocalEditorFileError.changed
        }
        let canWrite = checkWriteAccess
            && faccessat(directory.descriptor, name, W_OK, AT_EACCESS) == 0
            && faccessat(directory.descriptor, ".", W_OK | X_OK, AT_EACCESS) == 0
            && version.flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
        return RemoteEditorReadPage(bytes: bytes, reportedSize: UInt64(bytes.count),
                                    modifiedUnix: UInt64(exactly: version.modifiedSeconds),
                                    truncated: false, sha256: RemoteTextEncoding.sha256Hex(bytes),
                                    localVersion: version, localWritable: canWrite)
    }

    private static func replace(_ url: URL, in directory: Directory, bytes: Data,
                                expected: LocalEditorFileVersion,
                                expectedSHA256: String) throws -> RemoteEditorReadPage {
        let name = url.lastPathComponent
        guard directory.identity == expected.directory else { throw LocalEditorFileError.changed }
        let current = try readEntry(name, in: directory, checkWriteAccess: true)
        guard current.localVersion?.file == expected.file else { throw LocalEditorFileError.changed }
        guard current.localWritable else { throw LocalEditorFileError.noPermission }
        guard current.localVersion == expected, current.sha256 == expectedSHA256 else {
            throw LocalEditorFileError.changed
        }

        // The read/write descriptor checks the actual target's permissions.
        // Atomic replacement otherwise checks only the writable parent.
        let original = try openEntry(name, in: directory, flags: O_RDWR)
        defer { close(original) }
        var originalInfo = stat()
        guard fstat(original, &originalInfo) == 0 else { throw LocalEditorFileError.posix() }
        guard LocalEditorFileVersion(originalInfo, directory: directory.identity) == expected else {
            throw LocalEditorFileError.changed
        }

        let temporary = ".agent2ssh-edit-\(UUID().uuidString)"
        let staged = openat(directory.descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard staged >= 0 else { throw LocalEditorFileError.posix() }
        var stagedInfo = stat()
        guard fstat(staged, &stagedInfo) == 0 else {
            let failure = LocalEditorFileError.posix()
            close(staged)
            _ = unlinkat(directory.descriptor, temporary, 0)
            throw failure
        }
        let stagedIdentity = LocalEditorFileVersion.Identity(stagedInfo)
        var removeTemporaryIf: LocalEditorFileVersion.Identity? = stagedIdentity
        defer {
            close(staged)
            if let removeTemporaryIf, (try? entryVersion(temporary, in: directory).file) == removeTemporaryIf {
                _ = unlinkat(directory.descriptor, temporary, 0)
            }
        }
        let handle = FileHandle(fileDescriptor: staged, closeOnDealloc: false)
        try handle.write(contentsOf: bytes)
        // Copy stat, ACLs and extended attributes using the already-open file,
        // never by looking up an unverified replacement at the original path.
        guard fcopyfile(original, staged, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
              futimes(staged, nil) == 0, fsync(staged) == 0 else {
            throw LocalEditorFileError.posix()
        }
        guard fstat(staged, &stagedInfo) == 0 else { throw LocalEditorFileError.posix() }
        guard stagedInfo.st_mode == expected.mode, stagedInfo.st_uid == expected.owner,
              stagedInfo.st_gid == expected.group else { throw LocalEditorFileError.noPermission }
        guard try entryVersion(temporary, in: directory).file == stagedIdentity,
              try entryVersion(name, in: directory) == expected else { throw LocalEditorFileError.changed }
        try requireSameDirectory(url, directory)

        // Both names must exist. Unlike rename(2), this can't recreate a file
        // deleted between the preflight check and publication.
        func exchange() throws {
            guard renameatx_np(directory.descriptor, temporary, directory.descriptor, name,
                               UInt32(RENAME_SWAP)) == 0 else { throw LocalEditorFileError.posix() }
        }
        try exchange()
        removeTemporaryIf = nil

        // Detect an outside replacement in the final race window. Restore the
        // displaced file if our staged inode is still at the destination.
        if let displaced = try? readEntry(temporary, in: directory),
           let displacedVersion = displaced.localVersion,
           expected.matchesAfterRename(displacedVersion), displaced.sha256 == expectedSHA256 {
            removeTemporaryIf = expected.file
        } else {
            if (try? entryVersion(name, in: directory).file) == stagedIdentity,
               (try? exchange()) != nil {
                removeTemporaryIf = stagedIdentity
                throw LocalEditorFileError.changed
            }
            throw LocalEditorFileError.unconfirmed(
                recoveryPath: url.deletingLastPathComponent().appendingPathComponent(temporary).path,
                staged: stagedIdentity)
        }

        do {
            let result = try readEntry(name, in: directory, checkWriteAccess: true)
            try requireSameDirectory(url, directory)
            guard result.localVersion?.file == stagedIdentity, result.bytes == bytes else {
                throw LocalEditorFileError.unconfirmed(recoveryPath: nil, staged: stagedIdentity)
            }
            return result
        } catch {
            throw LocalEditorFileError.unconfirmed(recoveryPath: nil, staged: stagedIdentity)
        }
    }
}
