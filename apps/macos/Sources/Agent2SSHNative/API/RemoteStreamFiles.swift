import CryptoKit
import Darwin
import Foundation
import os

/// The app owns Mac descriptors and paths. The service sees only the bound
/// SSH path, expected host route, an opaque ID and one bounded page per call.
actor RemoteStreamFiles {
    static let capability = "sftp.terminal.client_stream"
    static let recoveryCapability = "sftp.terminal.client_stream_recovery"
    static let pageSize = 512 * 1024

    struct Request: Encodable, Sendable {
        enum Operation: String, Encodable, Sendable {
            case begin, status, pause, resume, recover, finish, verify
            case uploadChunk = "upload_chunk"
            case downloadChunk = "download_chunk"
        }
        let operation: Operation
        let transferId: UUID
        var direction: FileRequest.Operation? = nil
        var path: String? = nil
        var replace: Bool? = nil
        var size: UInt64? = nil
        var expectedRoute: RemoteEditorRoutePayload? = nil
        var expectedVersion: FileVersionHint? = nil
        struct DirectoryPlan: Encodable, Sendable { let overwriteHash: String? }
        var directoryPlan: DirectoryPlan? = nil
        var offset: UInt64? = nil
        var contentBase64: String? = nil
        var sha256: String? = nil
        var recoverable: Bool? = nil
    }

    struct Reply: Decodable, Sendable {
        enum Status: String, Decodable, Sendable { case staged, paused, finished, unconfirmed }
        let ok: Bool
        let status: Status
        let bytes: UInt64
        let total: UInt64
        let resumedFrom: UInt64
        let offset: UInt64?
        let nextOffset: UInt64?
        let contentBase64: String?
        let sha256: String?
        let recoverable: Bool?

        func checked() throws -> Self {
            guard ok, bytes <= total else { throw RemoteClientFile.invalidReply }
            return self
        }
    }

    typealias Exchange = @Sendable (Request) async throws -> Reply

    enum Verification: Sendable {
        case staged
        case finished(FileResult)
    }

    private nonisolated let validity = OSAllocatedUnfairLock(initialState: true)
    private var files: [UUID: LocalFile] = [:]
    private var pausing = Set<UUID>()

    nonisolated func invalidate() { validity.withLock { $0 = false } }

    func run(_ request: FileRequest, route: RemoteEditorRoutePayload,
             scope: StreamRecoveryScope? = nil, restoring: StreamCheckpoint? = nil,
             exchange wire: @escaping Exchange) async throws -> FileResult {
        let exchange: Exchange = { request in
            var request = request
            if scope != nil { request.recoverable = true }
            return try await wire(request)
        }
        guard let id = request.transferId, let path = request.localPath else {
            throw DaemonError(message: L("远程文件传输需要重新选择本机文件。"))
        }
        let existing = files[id]
        let local: LocalFile
        if let existing {
            guard existing.matches(request) else { throw RemoteClientFile.destinationChanged }
            local = existing
        } else if let restoring, let scope, let host = route.profiles.first?.name {
            guard scope.matches(restoring, host: host, route: route) else { throw Self.routeChanged }
            local = try LocalFile(id: id, path: path, request: request, restoring: restoring)
            local.sentBegin = true
            files[id] = local
        } else {
            local = try LocalFile(id: id, path: path, request: request)
            if let scope, let host = route.profiles.first?.name {
                try local.createCheckpoint(id: id, scope: scope, host: host, route: route)
            }
            files[id] = local
        }
        if existing != nil || restoring != nil { pausing.remove(id) }
        try checkRunning(id)

        var reply: Reply
        if local.sentBegin {
            reply = try await exchange(Request(operation: .status, transferId: id)).checked()
            try local.check()
            if reply.status == .unconfirmed { throw RemoteClientFile.invalidReply }
            if reply.status != .finished {
                if scope != nil {
                    guard reply.recoverable == true else { throw Self.checkpointExpired }
                    let offset = local.upload ? reply.bytes : local.offset
                    let digest = local.upload ? try local.digest(count: offset) : local.prefix
                    reply = try await exchange(Request(operation: .recover, transferId: id, offset: offset,
                                                       sha256: digest)).checked()
                    guard reply.resumedFrom == (local.upload ? reply.bytes : offset) else {
                        throw RemoteClientFile.invalidReply
                    }
                } else {
                    reply = try await exchange(Request(operation: .resume, transferId: id)).checked()
                }
            }
        } else {
            local.sentBegin = true
            do {
                reply = try await exchange(Request(operation: .begin, transferId: id, direction: request.operation,
                                                   path: request.path, replace: local.upload && request.replace == true,
                                                   size: local.size, expectedRoute: route,
                                                   expectedVersion: local.upload ? request.destinationVersion : request.sourceVersion,
                                                   directoryPlan: request.directoryCopy.map {
                                                       .init(overwriteHash: local.upload ? $0.overwriteHash : nil)
                                                   })).checked()
            } catch {
                if let refused = error as? DaemonError, let status = refused.status,
                   refused.kind != .resultUnknown, (400..<500).contains(status), status != 409 {
                    try local.discardUnstarted(scope: scope)
                    files.removeValue(forKey: id)
                }
                throw Self.classifyWire(error)
            }
        }
        if let size = local.size, size != reply.total { throw RemoteClientFile.invalidReply }
        let total = reply.total
        var offset = local.upload ? reply.bytes : local.offset
        let resumed = offset
        guard offset <= total else { throw RemoteClientFile.invalidReply }
        if let scope {
            if !local.upload && reply.recoverable != true { throw Self.checkpointExpired }
            try local.saveReceipt(total: total, page: local.upload ? .init(
                offset: offset, digest: reply.sha256 ?? "") : nil, scope: scope)
        }

        do {
            if reply.status != .finished {
                while offset < total {
                    try checkRunning(id)
                    try local.check()
                    let length = Int(min(UInt64(Self.pageSize), total - offset))
                    if local.upload {
                        let bytes = try local.read(offset: offset, count: length)
                        let ack = try await exchange(Request(operation: .uploadChunk, transferId: id, offset: offset,
                                                             contentBase64: bytes.base64EncodedString())).checked()
                        guard ack.status == .staged, ack.bytes == offset + UInt64(length),
                              ack.total == total else { throw RemoteClientFile.invalidReply }
                        offset = ack.bytes
                        if let scope {
                            try local.saveReceipt(total: total, page: .init(offset: offset, digest: ack.sha256 ?? ""),
                                                  scope: scope)
                        }
                    } else {
                        let page = try await exchange(Request(operation: .downloadChunk, transferId: id,
                                                              offset: offset)).checked()
                        try checkRunning(id)
                        guard page.status == .staged, page.offset == offset,
                              page.nextOffset == offset + UInt64(length), page.total == total,
                              let encoded = page.contentBase64, encoded.utf8.count <= ((length + 2) / 3) * 4,
                              let bytes = Data(base64Encoded: encoded), bytes.count == length,
                              page.sha256 == RemoteTextEncoding.sha256Hex(bytes) else {
                            throw RemoteClientFile.invalidReply
                        }
                        try local.append(bytes, scope: scope)
                        offset = local.offset
                    }
                }
                try checkRunning(id)
                try local.check()
                let digest = try local.upload ? local.digest() : (scope == nil ? nil : local.prefix)
                let finished = try await exchange(Request(operation: .finish, transferId: id, sha256: digest)).checked()
                guard finished.status == .finished, finished.bytes == total,
                      finished.total == total else { throw RemoteClientFile.invalidReply }
            }
            if !local.upload {
                try checkRunning(id)
                guard local.offset == total else { throw RemoteClientFile.invalidReply }
                if scope != nil, reply.sha256 != local.prefix { throw RemoteClientFile.invalidReply }
                try local.preparePublication()
                try validity.withLockUnchecked { valid in
                    guard valid else { throw Self.closed }
                    try local.publish()
                }
            }
            if let scope { try scope.disk.remove(id) }
            files.removeValue(forKey: id)
            return FileResult(ok: true, bytes: total - resumed, resumedFrom: resumed)
        } catch {
            throw Self.classifyWire(error)
        }
    }

    func inspect(_ saved: StreamCheckpoint, route: RemoteEditorRoutePayload, scope: StreamRecoveryScope,
                 exchange: Exchange) async throws -> StreamRecoveryInspection {
        guard let host = route.profiles.first?.name, scope.matches(saved, host: host, route: route) else {
            throw Self.routeChanged
        }
        let reply = try await exchange(Request(operation: .verify, transferId: saved.id,
                                               recoverable: true)).checked()
        if reply.status == .unconfirmed { throw RemoteClientFile.invalidReply }
        if reply.status == .finished && (saved.upload || (try? LocalFile.alreadyPublished(saved)) == true) {
            try scope.disk.remove(saved.id)
            files.removeValue(forKey: saved.id)
            return .init(bytes: reply.total, total: reply.total, canResume: false, finished: true)
        }
        let local = try LocalFile(id: saved.id, path: saved.localPath, request: saved.request, restoring: saved)
        let bytes = saved.upload ? reply.bytes : local.offset
        guard bytes <= reply.total else { throw RemoteClientFile.invalidReply }
        return .init(bytes: bytes, total: reply.total,
                     canResume: reply.recoverable == true, finished: false)
    }

    func progress(_ id: UUID, recoverable: Bool = false, exchange: Exchange) async throws -> FileProgress {
        let response = try await exchange(Request(operation: .status, transferId: id, recoverable: recoverable)).checked()
        let completed = files[id].flatMap { $0.upload ? nil : $0.offset } ?? response.bytes
        return FileProgress(bytes: completed, total: response.total, resumedFrom: min(response.resumedFrom, completed))
    }

    func pause(_ id: UUID, recoverable: Bool = false, exchange: Exchange) async throws {
        pausing.insert(id)
        _ = try await exchange(Request(operation: .pause, transferId: id, recoverable: recoverable)).checked()
    }

    func verify(_ id: UUID, scope: StreamRecoveryScope? = nil, exchange: Exchange) async throws -> Verification {
        guard validity.withLock({ $0 }), let local = files[id] else { throw Self.closed }
        let reply: Reply
        do {
            reply = try await exchange(Request(operation: .verify, transferId: id, recoverable: scope != nil)).checked()
        } catch {
            throw Self.classifyWire(error)
        }
        if reply.status == .unconfirmed { throw RemoteClientFile.invalidReply }
        if reply.status == .finished, local.upload {
            if let scope { try scope.disk.remove(id) }
            files.removeValue(forKey: id)
            return .finished(FileResult(ok: true, bytes: reply.total, resumedFrom: 0))
        }
        try local.check()
        return .staged
    }

    private func checkRunning(_ id: UUID) throws {
        try Task.checkCancellation()
        guard validity.withLock({ $0 }) else { throw Self.closed }
        guard !pausing.contains(id) else {
            throw DaemonError(message: L("文件传输已暂停。"), status: 410, kind: .response, code: "sftp_stream_paused")
        }
    }

    private static var routeChanged: DaemonError {
        DaemonError(message: L("服务或主机路线已变化。请核对原始位置。"), status: 409, kind: .response,
                    code: "route_changed")
    }

    private static var checkpointExpired: DaemonError {
        DaemonError(message: L("传输检查点已过期。请核对原始位置。"), status: 409, kind: .response,
                    code: "sftp_stream_expired")
    }

    private static var closed: DaemonError {
        DaemonError(message: L("原终端连接已失效。请关闭此摘要并重新发起传输。"), status: 409, kind: .response)
    }

    private static func classifyWire(_ error: any Error) -> any Error {
        guard var daemon = error as? DaemonError else { return error }
        if daemon.code == "remote_unavailable" || daemon.code == "sftp_publication_unknown"
            || (daemon.status.map { (500..<600).contains($0) } ?? false) {
            daemon.kind = .resultUnknown
        }
        return daemon
    }
}

private final class LocalFile {
    typealias Version = RemoteClientFile.LocalVersion

    let upload: Bool
    let size: UInt64?
    private let original: URL
    private let path: URL
    private let remotePath: Data
    private let replace: Bool
    private let parentID: (dev_t, ino_t)
    private let version: Version?
    private let localOverwriteHash: String?
    private let staging: URL?
    private let descriptorID: (dev_t, ino_t)
    private let handle: FileHandle
    private(set) var offset: UInt64 = 0
    private var downloadHash = SHA256()
    var sentBegin = false
    private var checkpoint: StreamCheckpoint?
    var prefix: String { hex(downloadHash) }

    private func hex(_ hash: SHA256) -> String {
        hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    init(id: UUID, path: String, request: FileRequest, restoring saved: StreamCheckpoint? = nil) throws {
        original = URL(fileURLWithPath: path)
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        self.path = parent.appending(path: original.lastPathComponent)
        let directory = try Self.metadata(parent.path, descriptor: nil)
        parentID = (directory.st_dev, directory.st_ino)
        remotePath = Data(request.path.utf8)
        replace = request.replace == true
        upload = request.operation == .upload
        version = try RemoteClientFile.version(self.path)
        localOverwriteHash = saved?.localOverwriteHash ?? (upload ? nil : request.directoryCopy?.overwriteHash)
        if let localOverwriteHash {
            guard replace, !upload, try DirectoryLocalFingerprint.read(self.path.path) == localOverwriteHash else {
                throw RemoteClientFile.destinationChanged
            }
        }
        checkpoint = saved
        if let saved {
            guard (saved.parentDevice, saved.parentInode) == parentID, saved.localVersion == version else {
                throw RemoteClientFile.destinationChanged
            }
        }
        if let hint = upload ? request.sourceVersion : request.destinationVersion {
            guard let version,
                  hint.size.map({ $0 == UInt64(exactly: version.size) }) ?? true,
                  hint.modifiedUnix.map({
                      abs($0 - (Double(version.modifiedSeconds) + Double(version.modifiedNanos) / 1_000_000_000)) < 0.000_01
                  }) ?? true else {
                throw RemoteClientFile.destinationChanged
            }
        }
        if upload {
            guard let version, version.size >= 0 else { throw RemoteClientFile.destinationChanged }
            size = UInt64(version.size)
            staging = nil
        } else {
            guard (version != nil) == replace else { throw RemoteClientFile.destinationChanged }
            size = nil
            staging = parent.appending(path: ".agent2ssh-client-\(id.uuidString).part")
        }
        // Publication preserves the replaced file's mode. A crash after
        // chmod can leave a complete stage whose owner has read access only.
        let readyToPublish = saved.map { $0.confirmed.offset == $0.total } ?? false
        let mode = upload || readyToPublish ? O_RDONLY | O_NONBLOCK : O_RDWR | (saved == nil ? O_CREAT | O_EXCL : 0)
        let descriptor = open((staging ?? self.path).path, mode | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.posix }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let stat = try Self.metadata("", descriptor: descriptor)
        descriptorID = (stat.st_dev, stat.st_ino)
        if let saved {
            guard (saved.stageDevice, saved.stageInode) == descriptorID else {
                throw RemoteClientFile.destinationChanged
            }
            if !upload {
                guard stat.st_size >= 0 else { throw RemoteClientFile.destinationChanged }
                offset = UInt64(stat.st_size)
                guard let selected = [saved.confirmed, saved.pending].compactMap({ $0 }).first(where: {
                    $0.offset == offset
                }) else { throw RemoteClientFile.destinationChanged }
                downloadHash = try hash(count: offset)
                guard prefix == selected.digest else { throw RemoteClientFile.destinationChanged }
            }
        }
        try check()
    }

    deinit {
        guard checkpoint == nil, let staging, let stat = try? Self.metadata(staging.path, descriptor: nil),
              (stat.st_dev, stat.st_ino) == descriptorID else { return }
        try? FileManager.default.removeItem(at: staging)
    }

    func matches(_ request: FileRequest) -> Bool {
        Data((request.localPath ?? "").utf8) == Data(original.path.utf8)
            && remotePath == Data(request.path.utf8)
            && upload == (request.operation == .upload)
            && replace == (request.replace == true)
    }

    func check() throws {
        let parent = try Self.metadata(original.deletingLastPathComponent().resolvingSymlinksInPath().path, descriptor: nil)
        guard (parent.st_dev, parent.st_ino) == parentID,
              try RemoteClientFile.version(path) == version else {
            throw RemoteClientFile.destinationChanged
        }
        let stat = try Self.metadata("", descriptor: handle.fileDescriptor)
        if upload {
            guard stat.st_mode & S_IFMT == S_IFREG, Version(stat) == version else {
                throw RemoteClientFile.destinationChanged
            }
        } else if let staging {
            let named = try Self.metadata(staging.path, descriptor: nil)
            guard named.st_mode & S_IFMT == S_IFREG,
                  (named.st_dev, named.st_ino) == descriptorID,
                  Version(named) == Version(stat),
                  stat.st_size >= 0, UInt64(stat.st_size) == offset else {
                throw RemoteClientFile.destinationChanged
            }
        }
    }

    func read(offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let bytes = try handle.read(upToCount: count) ?? Data()
        guard bytes.count == count else { throw RemoteClientFile.destinationChanged }
        return bytes
    }

    func createCheckpoint(id: UUID, scope: StreamRecoveryScope, host: String,
                          route: RemoteEditorRoutePayload) throws {
        let saved = StreamCheckpoint(id: id, service: scope.service, host: host, route: route,
                                     localPath: original.path, remotePath: String(decoding: remotePath, as: UTF8.self),
                                     upload: upload, replace: replace, parentDevice: parentID.0, parentInode: parentID.1,
                                     localVersion: version, stageDevice: descriptorID.0, stageInode: descriptorID.1,
                                     confirmed: .init(offset: 0, digest: prefix), total: size,
                                     localOverwriteHash: localOverwriteHash)
        try scope.disk.write(saved)
        checkpoint = saved
    }

    func saveReceipt(total: UInt64, page: StreamCheckpoint.Page?, scope: StreamRecoveryScope) throws {
        guard var saved = checkpoint else { throw FileDraftRecoveryError.unavailable }
        if let original = saved.total, original != total { throw RemoteClientFile.invalidReply }
        saved.total = total
        saved.confirmed = page ?? .init(offset: offset, digest: prefix)
        saved.pending = nil
        saved.updatedAt = .now
        try scope.disk.write(saved)
        checkpoint = saved
    }

    func discardUnstarted(scope: StreamRecoveryScope?) throws {
        guard let scope, let checkpoint else { return }
        if let staging {
            try check()
            try FileManager.default.removeItem(at: staging)
        }
        try scope.disk.remove(checkpoint.id)
        self.checkpoint = nil
    }

    func append(_ bytes: Data, scope: StreamRecoveryScope?) throws {
        try check()
        var nextHash = downloadHash
        nextHash.update(data: bytes)
        let next = offset + UInt64(bytes.count)
        if let scope, var saved = checkpoint {
            saved.pending = .init(offset: next, digest: hex(nextHash))
            try scope.disk.write(saved)
            checkpoint = saved
        }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: bytes)
        if scope != nil { try handle.synchronize() }
        offset = next
        downloadHash = nextHash
        if let scope, let total = checkpoint?.total {
            try saveReceipt(total: total, page: nil, scope: scope)
        }
    }

    private func hash(count: UInt64) throws -> SHA256 {
        var hash = SHA256()
        var index: UInt64 = 0
        while index < count {
            let data = try read(offset: index, count: Int(min(count - index, UInt64(RemoteStreamFiles.pageSize))))
            hash.update(data: data)
            index += UInt64(data.count)
        }
        return hash
    }

    func digest(count: UInt64? = nil) throws -> String {
        let hash = try hash(count: count ?? size ?? offset)
        try check()
        return hex(hash)
    }

    static func alreadyPublished(_ saved: StreamCheckpoint) throws -> Bool {
        guard !saved.upload, let total = saved.total, saved.confirmed.offset == total else { return false }
        let file = URL(fileURLWithPath: saved.localPath)
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
        let directory = try metadata(parent.path, descriptor: nil)
        guard (directory.st_dev, directory.st_ino) == (saved.parentDevice, saved.parentInode) else { return false }
        let destination = parent.appending(path: file.lastPathComponent)
        guard let current = try RemoteClientFile.version(destination),
              (current.device, current.inode) == (saved.stageDevice, saved.stageInode) else { return false }
        let request = FileRequest(operation: .upload, path: saved.remotePath)
        let opened = try LocalFile(id: saved.id, path: destination.path, request: request)
        guard opened.size == total else { return false }
        return try opened.digest() == saved.confirmed.digest
    }

    func preparePublication() throws {
        guard try digest() == downloadHash.finalize().map({ String(format: "%02x", $0) }).joined() else {
            throw RemoteClientFile.destinationChanged
        }
        if let version, fchmod(handle.fileDescriptor, version.permissions) != 0 { throw Self.posix }
        try handle.synchronize()
    }

    func publish() throws {
        guard let staging else { throw RemoteClientFile.invalidReply }
        try check()
        if replace {
            if let localOverwriteHash, try DirectoryLocalFingerprint.read(path.path) != localOverwriteHash {
                throw RemoteClientFile.destinationChanged
            }
            guard rename(staging.path, path.path) == 0 else { throw Self.posix }
        } else {
            guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, path.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw RemoteClientFile.destinationChanged }
                throw Self.posix
            }
        }
    }

    private static var posix: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func metadata(_ path: String, descriptor: Int32?) throws -> stat {
        var result = stat()
        let code = descriptor.map { fstat($0, &result) } ?? lstat(path, &result)
        guard code == 0 else { throw posix }
        return result
    }
}
