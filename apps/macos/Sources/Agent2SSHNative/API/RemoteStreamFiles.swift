import CryptoKit
import Darwin
import Foundation
import os

/// The app owns Mac descriptors and paths. The service sees only the bound
/// SSH path, expected host route, an opaque ID and one bounded page per call.
actor RemoteStreamFiles {
    static let capability = "sftp.terminal.client_stream"
    static let pageSize = 512 * 1024

    struct Request: Encodable, Sendable {
        enum Operation: String, Encodable, Sendable {
            case begin, status, pause, resume, finish, verify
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
        var offset: UInt64? = nil
        var contentBase64: String? = nil
        var sha256: String? = nil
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
             exchange: Exchange) async throws -> FileResult {
        guard let id = request.transferId, let path = request.localPath else {
            throw DaemonError(message: L("远程文件传输需要重新选择本机文件。"))
        }
        let existing = files[id]
        let local: LocalFile
        if let existing {
            guard existing.matches(request) else { throw RemoteClientFile.destinationChanged }
            local = existing
        } else {
            local = try LocalFile(id: id, path: path, request: request)
            files[id] = local
        }
        if existing != nil { pausing.remove(id) }
        try checkRunning(id)

        var reply: Reply
        if existing != nil, local.sentBegin {
            reply = try await exchange(Request(operation: .status, transferId: id)).checked()
            try local.check()
            if reply.status == .unconfirmed { throw RemoteClientFile.invalidReply }
            if reply.status != .finished {
                reply = try await exchange(Request(operation: .resume, transferId: id)).checked()
            }
        } else {
            local.sentBegin = true
            do {
                reply = try await exchange(Request(operation: .begin, transferId: id, direction: request.operation,
                                                   path: request.path, replace: local.upload && request.replace == true,
                                                   size: local.size, expectedRoute: route,
                                                   expectedVersion: local.upload ? request.destinationVersion : request.sourceVersion)).checked()
            } catch {
                if let refused = error as? DaemonError, let status = refused.status,
                   refused.kind != .resultUnknown, (400..<500).contains(status), status != 409 {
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
                        try local.append(bytes)
                        offset = local.offset
                    }
                }
                try checkRunning(id)
                try local.check()
                let digest = try local.upload ? local.digest() : nil
                let finished = try await exchange(Request(operation: .finish, transferId: id, sha256: digest)).checked()
                guard finished.status == .finished, finished.bytes == total,
                      finished.total == total else { throw RemoteClientFile.invalidReply }
            }
            if !local.upload {
                try checkRunning(id)
                guard local.offset == total else { throw RemoteClientFile.invalidReply }
                try local.verifyStaging()
                try validity.withLockUnchecked { valid in
                    guard valid else { throw Self.closed }
                    try local.publish()
                }
            }
            files.removeValue(forKey: id)
            return FileResult(ok: true, bytes: total - resumed, resumedFrom: resumed)
        } catch {
            throw Self.classifyWire(error)
        }
    }

    func progress(_ id: UUID, exchange: Exchange) async throws -> FileProgress {
        let response = try await exchange(Request(operation: .status, transferId: id)).checked()
        let completed = files[id].flatMap { $0.upload ? nil : $0.offset } ?? response.bytes
        return FileProgress(bytes: completed, total: response.total, resumedFrom: min(response.resumedFrom, completed))
    }

    func pause(_ id: UUID, exchange: Exchange) async throws {
        pausing.insert(id)
        _ = try await exchange(Request(operation: .pause, transferId: id)).checked()
    }

    func verify(_ id: UUID, exchange: Exchange) async throws -> Verification {
        guard validity.withLock({ $0 }), let local = files[id] else { throw Self.closed }
        let reply: Reply
        do {
            reply = try await exchange(Request(operation: .verify, transferId: id)).checked()
        } catch {
            throw Self.classifyWire(error)
        }
        if reply.status == .unconfirmed { throw RemoteClientFile.invalidReply }
        if reply.status == .finished, local.upload {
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
    private let staging: URL?
    private let descriptorID: (dev_t, ino_t)
    private let handle: FileHandle
    private(set) var offset: UInt64 = 0
    private var downloadHash = SHA256()
    var sentBegin = false

    init(id: UUID, path: String, request: FileRequest) throws {
        original = URL(fileURLWithPath: path)
        let parent = original.deletingLastPathComponent().resolvingSymlinksInPath()
        self.path = parent.appending(path: original.lastPathComponent)
        let directory = try Self.metadata(parent.path, descriptor: nil)
        parentID = (directory.st_dev, directory.st_ino)
        remotePath = Data(request.path.utf8)
        replace = request.replace == true
        upload = request.operation == .upload
        version = try RemoteClientFile.version(self.path)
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
        let descriptor = open((staging ?? self.path).path,
                              (upload ? O_RDONLY | O_NONBLOCK : O_RDWR | O_CREAT | O_EXCL)
                                | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.posix }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let stat = try Self.metadata("", descriptor: descriptor)
        descriptorID = (stat.st_dev, stat.st_ino)
        try check()
    }

    deinit {
        guard let staging, let stat = try? Self.metadata(staging.path, descriptor: nil),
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

    func append(_ bytes: Data) throws {
        try check()
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: bytes)
        offset += UInt64(bytes.count)
        downloadHash.update(data: bytes)
    }

    func digest() throws -> String {
        let size = size ?? offset
        var hash = SHA256()
        var index: UInt64 = 0
        while index < size {
            let data = try read(offset: index, count: Int(min(size - index, UInt64(RemoteStreamFiles.pageSize))))
            hash.update(data: data)
            index += UInt64(data.count)
        }
        try check()
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func verifyStaging() throws {
        guard try digest() == downloadHash.finalize().map({ String(format: "%02x", $0) }).joined() else {
            throw RemoteClientFile.destinationChanged
        }
    }

    func publish() throws {
        guard let staging else { throw RemoteClientFile.invalidReply }
        try check()
        if let version, fchmod(handle.fileDescriptor, version.permissions) != 0 { throw Self.posix }
        try handle.synchronize()
        try check()
        if replace {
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
