import CryptoKit
import Darwin
import Foundation
import Observation

protocol NativeRecoveryRecord: Codable, Identifiable, Sendable where ID == UUID {
    var updatedAt: Date { get }
    func validated() throws -> Self
}

struct FileDraftRecord: NativeRecoveryRecord {
    enum Target: Codable, Sendable {
        case local(path: String, version: LocalEditorFileVersion)
        case remote(path: String, host: String, revision: UUID, instanceID: String?, routeSHA256: String)

        var path: String {
            switch self {
            case .local(let path, _), .remote(let path, _, _, _, _): path
            }
        }

        var host: String? {
            if case .remote(_, let host, _, _, _) = self { return host }
            return nil
        }
    }

    let id: UUID
    let target: Target
    let paneID: UUID
    let originTitle: String
    let baselineSHA256: String
    let baselineSize: UInt64
    let baselineModifiedUnix: UInt64?
    let attemptedSHA256: String?
    let bytes: Data
    let updatedAt: Date
    var remoteServiceBinding: String? = nil
    var remoteCanonicalPath: String? = nil

    var name: String { URL(fileURLWithPath: target.path).lastPathComponent }
    var location: String { target.host ?? FileSide.local.title }

    static func routeSHA256(_ route: SharedHostRoute) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // The payload holds only the fields used by the route-bound API. Disk
        // gets the digest, not the proxy credentials or a host configuration.
        return (try? encoder.encode(RemoteEditorRoutePayload(route: route)))
            .map(RemoteTextEncoding.sha256Hex) ?? ""
    }

    func matches(_ page: RemoteEditorReadPage) -> Bool {
        guard page.isComplete, page.sha256 == baselineSHA256, page.reportedSize == baselineSize,
              page.modifiedUnix == baselineModifiedUnix else { return false }
        if case .local(_, let version) = target { return page.localVersion == version }
        return true
    }

    func validated() throws -> Self {
        guard bytes.count <= RemoteEditorLimits.maxBytes else { throw FileDraftRecoveryError.tooLarge }
        guard target.path.hasPrefix("/"), !target.path.utf8.contains(0), !name.isEmpty,
              Self.isDigest(baselineSHA256),
              remoteServiceBinding.map(Self.isDigest) ?? true,
              remoteCanonicalPath.map({ FilePath.shellQuoted($0) != nil }) ?? true,
              attemptedSHA256.map(Self.isDigest) ?? true,
              baselineSize <= RemoteEditorLimits.maxBytes,
              case .success = RemoteTextEncoding.decode(bytes) else { throw FileDraftRecoveryError.corrupt }
        if case .remote(let path, let host, _, _, let route) = target {
            guard !host.isEmpty, FilePath.shellQuoted(path) != nil, Self.isDigest(route) else {
                throw FileDraftRecoveryError.corrupt
            }
        }
        return self
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

enum FileDraftRecoveryError: LocalizedError, Sendable {
    case unavailable, permissions, writeFailed, readFailed, corrupt, tooLarge

    var errorDescription: String? {
        switch self {
        case .unavailable: L("当前配置无法使用文件草稿恢复。")
        case .permissions: L("草稿恢复目录或文件的所有者或权限不正确。")
        case .writeFailed: L("草稿恢复副本未更新。请检查磁盘后重试。")
        case .readFailed: L("无法读取文件草稿恢复副本。")
        case .corrupt: L("草稿恢复副本损坏或使用了无法识别的格式。")
        case .tooLarge: L("草稿超过 5 MiB，无法保留这个版本的恢复副本。")
        }
    }
}

/// The cache is deliberately separate from the daemon's files and recovery
/// incident marker. The profile-local key avoids lock or Keychain prompts.
typealias FileDraftRecoveryDisk = NativeRecoveryDisk<FileDraftRecord>

struct NativeRecoveryDisk<Record: NativeRecoveryRecord>: Sendable {
    struct Contents: Sendable {
        var records: [Record] = []
        var unreadable = 0
    }

    private let directory: URL
    private static var keyName: String { "key-v1" }
    private let suffix: String
    private let maxEnvelope: Int
    private let maxRecords: Int

    init(profile: URL, folder: String = "native-editor-drafts",
         maxEnvelope: Int = 8 * 1024 * 1024, maxRecords: Int = .max,
         suffix: String = ".draft-v1") {
        directory = profile.resolvingSymlinksInPath().appending(path: folder, directoryHint: .isDirectory)
        self.suffix = suffix
        self.maxEnvelope = maxEnvelope
        self.maxRecords = maxRecords
    }

    func scan() throws -> Contents {
        let descriptor = try openDirectory(create: false)
        guard let descriptor else { return Contents() }
        defer { close(descriptor) }
        let names = try recordNames()
        guard !names.isEmpty else { return Contents() }
        let key = try readKey(in: descriptor)
        var contents = Contents()
        contents.unreadable = max(0, names.count - maxRecords)
        for name in names.prefix(maxRecords) {
            do {
                guard let id = UUID(uuidString: String(name.dropLast(suffix.count))) else {
                    throw FileDraftRecoveryError.corrupt
                }
                let envelope = try read(name, in: descriptor, maximum: maxEnvelope)
                let box = try AES.GCM.SealedBox(combined: envelope)
                let data = try AES.GCM.open(box, using: key, authenticating: Data(id.uuidString.utf8))
                let record = try JSONDecoder().decode(Record.self, from: data).validated()
                guard record.id == id else { throw FileDraftRecoveryError.corrupt }
                contents.records.append(record)
            } catch {
                contents.unreadable += 1
            }
        }
        contents.records.sort { $0.updatedAt > $1.updatedAt }
        return contents
    }

    func write(_ record: Record) throws {
        _ = try record.validated()
        guard let descriptor = try openDirectory(create: true) else { throw FileDraftRecoveryError.unavailable }
        defer { close(descriptor) }
        if !exists(fileName(record.id), in: descriptor), maxRecords != .max,
           try recordNames().count >= maxRecords { throw FileDraftRecoveryError.tooLarge }
        let key: SymmetricKey
        if exists(Self.keyName, in: descriptor) {
            key = try readKey(in: descriptor)
        } else {
            guard try diskNames().allSatisfy({ $0.hasPrefix(".staged-") }) else {
                throw FileDraftRecoveryError.corrupt
            }
            let generated = SymmetricKey(size: .bits256)
            do {
                try writeAtomic(generated.withUnsafeBytes { Data($0) }, to: Self.keyName,
                                in: descriptor, replacing: false)
                key = generated
            } catch {
                guard exists(Self.keyName, in: descriptor) else { throw error }
                key = try readKey(in: descriptor)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(record)
        let envelope = try AES.GCM.seal(data, using: key, authenticating: Data(record.id.uuidString.utf8))
        guard let combined = envelope.combined, combined.count <= maxEnvelope else {
            throw FileDraftRecoveryError.tooLarge
        }
        try writeAtomic(combined, to: fileName(record.id), in: descriptor, replacing: true)
    }

    func remove(_ id: UUID) throws {
        guard let descriptor = try openDirectory(create: false) else { return }
        defer { close(descriptor) }
        let name = fileName(id)
        guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else {
            throw FileDraftRecoveryError.writeFailed
        }
        guard fsync(descriptor) == 0 else { throw FileDraftRecoveryError.writeFailed }
    }

    private func fileName(_ id: UUID) -> String { id.uuidString + suffix }

    private func recordNames() throws -> [String] {
        try diskNames().filter { $0.hasSuffix(suffix) }
    }

    private func diskNames() throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw FileDraftRecoveryError.readFailed
        }
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        if create, mkdir(directory.path, 0o700) != 0, errno != EEXIST {
            throw FileDraftRecoveryError.writeFailed
        }
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor < 0 {
            if !create, errno == ENOENT { return nil }
            throw FileDraftRecoveryError.permissions
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            close(descriptor)
            throw FileDraftRecoveryError.permissions
        }
        return descriptor
    }

    private func exists(_ name: String, in directory: Int32) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
    }

    private func readKey(in directory: Int32) throws -> SymmetricKey {
        let data = try read(Self.keyName, in: directory, maximum: 32)
        guard data.count == 32 else { throw FileDraftRecoveryError.corrupt }
        return SymmetricKey(data: data)
    }

    private func read(_ name: String, in directory: Int32, maximum: Int) throws -> Data {
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileDraftRecoveryError.readFailed }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600 else {
            throw FileDraftRecoveryError.permissions
        }
        guard info.st_size > 0, info.st_size <= maximum else { throw FileDraftRecoveryError.corrupt }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let bytes = try? handle.read(upToCount: maximum + 1), bytes.count == info.st_size else {
            throw FileDraftRecoveryError.readFailed
        }
        return bytes
    }

    private func writeAtomic(_ bytes: Data, to name: String, in directory: Int32, replacing: Bool) throws {
        var current = stat()
        if fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 {
            guard replacing, current.st_mode & S_IFMT == S_IFREG,
                  current.st_uid == geteuid(), current.st_mode & 0o777 == 0o600 else {
                throw FileDraftRecoveryError.permissions
            }
        } else if errno != ENOENT { throw FileDraftRecoveryError.writeFailed }
        let temporary = ".staged-" + UUID().uuidString
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FileDraftRecoveryError.writeFailed }
        defer {
            close(descriptor)
            _ = unlinkat(directory, temporary, 0)
        }
        do { try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: bytes) }
        catch { throw FileDraftRecoveryError.writeFailed }
        guard fsync(descriptor) == 0 else { throw FileDraftRecoveryError.writeFailed }
        let result = replacing
            ? renameat(directory, temporary, directory, name)
            : renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
        guard result == 0, fsync(directory) == 0 else { throw FileDraftRecoveryError.writeFailed }
    }
}

/// New edits replace the pending snapshot for that file. Completed writes and
/// explicit quit/save/discard share one serial queue.
typealias FileDraftRecoveryWriter = NativeRecoveryWriter<FileDraftRecord>

final class NativeRecoveryWriter<Record: NativeRecoveryRecord>: @unchecked Sendable {
    private struct Job: Sendable {
        let record: Record
        let complete: @Sendable (String?) -> Void
    }

    private let lock = NSLock()
    private var pending: [UUID: Job] = [:]
    private let queue = DispatchQueue(label: "agent2ssh.native-draft-recovery", qos: .utility)
    private let disk: NativeRecoveryDisk<Record>

    init(profile: URL) { disk = NativeRecoveryDisk(profile: profile) }
    init(disk: NativeRecoveryDisk<Record>) { self.disk = disk }

    func flush() { queue.sync {} }


    func schedule(_ record: Record, complete: @escaping @Sendable (String?) -> Void) {
        let id = record.id
        lock.lock()
        let enqueue = pending.updateValue(Job(record: record, complete: complete), forKey: id) == nil
        lock.unlock()
        guard enqueue else { return }
        queue.async {
            self.lock.lock()
            let job = self.pending.removeValue(forKey: id)
            self.lock.unlock()
            guard let job else { return }
            job.complete(Self.failure { try self.disk.write(job.record) })
        }
    }

    func read(_ complete: @escaping @Sendable (Result<NativeRecoveryDisk<Record>.Contents, FileDraftRecoveryError>) -> Void) {
        queue.async {
            do { complete(.success(try self.disk.scan())) }
            catch { complete(.failure(error as? FileDraftRecoveryError ?? .readFailed)) }
        }
    }

    func write(_ record: Record) -> String? { queue.sync { Self.failure { try disk.write(record) } } }
    func remove(_ id: UUID) -> String? { queue.sync { Self.failure { try disk.remove(id) } } }

    private static func failure(_ operation: () throws -> Void) -> String? {
        do { try operation(); return nil }
        catch { return (error as? FileDraftRecoveryError ?? .writeFailed).localizedDescription }
    }
}

@MainActor @Observable
final class FileDraftRecovery {
    private(set) var records: [FileDraftRecord] = []
    private(set) var unreadable = 0
    private(set) var error: String?
    var presented = false
    @ObservationIgnored private let writer: FileDraftRecoveryWriter?
    @ObservationIgnored private let profile: URL?
    @ObservationIgnored private var generation = UUID()

    init(profile: URL?) {
        self.profile = profile?.resolvingSymlinksInPath()
        writer = profile.map(FileDraftRecoveryWriter.init(profile:))
        if writer == nil { error = FileDraftRecoveryError.unavailable.localizedDescription }
        reload()
    }

    var hasStorage: Bool { writer != nil }

    func matchesProfile(_ path: String) -> Bool {
        guard let profile else { return false }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == profile.path
    }

    func reload() {
        let token = UUID()
        generation = token
        writer?.read { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                switch result {
                case .success(let contents):
                    self.records = contents.records
                    self.unreadable = contents.unreadable
                    self.error = nil
                case .failure(let issue): self.error = issue.localizedDescription
                }
            }
        }
    }

    func checkpoint(_ record: FileDraftRecord, complete: @escaping @Sendable (String?) -> Void) {
        if let writer { writer.schedule(record, complete: complete) }
        else { complete(FileDraftRecoveryError.unavailable.localizedDescription) }
    }

    func keep(_ record: FileDraftRecord, list: Bool = false) -> String? {
        guard let writer else { return FileDraftRecoveryError.unavailable.localizedDescription }
        if let error = writer.write(record) { return error }
        if list {
            generation = UUID()
            records.removeAll { $0.id == record.id }
            records.insert(record, at: 0)
        }
        return nil
    }

    func remove(_ id: UUID) -> String? {
        guard let writer else { return nil }
        if let failure = writer.remove(id) {
            error = failure
            return failure
        }
        generation = UUID()
        records.removeAll { $0.id == id }
        return nil
    }
}

enum FileDraftVerificationError: LocalizedError {
    case offline, unsupported, routeChanged

    var errorDescription: String? {
        switch self {
        case .offline: L("本地服务离线。可以复制草稿或另存为。")
        case .unsupported: L("此 daemon 不支持只读核对恢复的远端文件。")
        case .routeChanged: L("原 daemon 实例或主机连接配置已变化。可以复制草稿或另存为。")
        }
    }
}
