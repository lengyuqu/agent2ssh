import Darwin
import Foundation

/// The bytes cross the daemon connection. The picked local path stays on the Mac.
struct RemoteClientFile: Sendable {
    static let limit = 16 * 1024 * 1024

    struct Payload: Encodable, Sendable {
        let operation: FileRequest.Operation
        let path: String
        let transferId: UUID
        let replace: Bool
        let contentBase64: String?
    }

    struct Reply: Decodable, Sendable {
        let ok: Bool
        let bytes: UInt64
        let contentBase64: String?
    }

    struct LocalVersion: Codable, Equatable, Sendable {
        let inode: ino_t
        let device: dev_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        let permissions: UInt16

        init(_ metadata: stat) {
            inode = metadata.st_ino
            device = metadata.st_dev
            size = metadata.st_size
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanos = metadata.st_mtimespec.tv_nsec
            changedSeconds = metadata.st_ctimespec.tv_sec
            changedNanos = metadata.st_ctimespec.tv_nsec
            permissions = metadata.st_mode & 0o777
        }
    }

    let payload: Payload
    private let local: URL
    private let previous: LocalVersion?
    private let suppliedBytes: Int?

    init(_ request: FileRequest) async throws {
        guard let localPath = request.localPath, let id = request.transferId,
              request.resume != true else {
            throw DaemonError(message: L("远程文件传输需要重新选择本机文件。"))
        }
        let url = URL(fileURLWithPath: localPath)
        let upload = request.operation == .upload
        let replace = request.replace == true
        let (previous, data): (LocalVersion?, Data?) = try await Task.detached {
            if upload { return (nil, try Self.read(url)) }
            let current = try Self.version(url)
            guard (current != nil) == replace else { throw Self.destinationChanged }
            return (current, nil)
        }.value
        self.local = url
        self.previous = previous
        self.suppliedBytes = data?.count
        self.payload = Payload(operation: request.operation, path: request.path, transferId: id,
                               replace: upload && replace, contentBase64: data?.base64EncodedString())
    }

    func finish(_ reply: Reply) async throws -> FileResult {
        guard reply.ok, reply.bytes <= Self.limit else { throw Self.invalidReply }
        if let suppliedBytes {
            guard reply.bytes == suppliedBytes else { throw Self.invalidReply }
        } else {
            guard let encoded = reply.contentBase64, let data = Data(base64Encoded: encoded),
                  data.count == reply.bytes else { throw Self.invalidReply }
            try Task.checkCancellation()
            try await Task.detached {
                try Self.publish(data, at: local, expected: previous)
            }.value
        }
        return FileResult(ok: true, bytes: reply.bytes, resumedFrom: 0)
    }

    static var invalidReply: DaemonError {
        DaemonError(message: L("远程服务未确认文件字节。请核对原位置。"), kind: .resultUnknown)
    }

    static var destinationChanged: DaemonError {
        DaemonError(message: L("本机目标文件已变化。请刷新文件列表。"), status: 409, kind: .response)
    }

    static func version(_ url: URL) throws -> LocalVersion? {
        var metadata = stat()
        if lstat(url.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFREG else { throw destinationChanged }
            return LocalVersion(metadata)
        }
        let code = errno
        if code == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    private static func read(_ url: URL) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw DaemonError(message: L("只能向远程服务上传本机普通文件。"))
        }
        guard metadata.st_size <= limit else { throw tooLarge }
        let data = try input.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw tooLarge }
        var after = stat()
        guard data.count == metadata.st_size, fstat(descriptor, &after) == 0,
              LocalVersion(metadata) == LocalVersion(after) else {
            throw DaemonError(message: L("本机源文件已变化。请重新选择上传。"))
        }
        return data
    }

    private static var tooLarge: DaemonError {
        DaemonError(message: L("通过远程服务传输时，每个文件最多 16 MiB。"))
    }

    private static func publish(_ bytes: Data, at url: URL, expected: LocalVersion?) throws {
        let stage = url.deletingLastPathComponent().appending(path: ".agent2ssh-\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: stage) }
        let descriptor = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try output.write(contentsOf: bytes)
        if let expected {
            guard fchmod(descriptor, expected.permissions) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try output.close()
        guard try version(url) == expected else { throw destinationChanged }
        if expected != nil {
            guard rename(stage.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, url.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw destinationChanged }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}
