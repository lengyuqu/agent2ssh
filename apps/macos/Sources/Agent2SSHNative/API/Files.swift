import Foundation

struct FileEntry: Decodable, Identifiable, Sendable {
    enum Kind: String, Decodable, Sendable { case directory, regular, symlink, other }

    let name: String
    let kind: Kind
    let size: UInt64?
    let modifiedUnix: Double?
    // Swift strings compare canonically equivalent Unicode spellings as equal.
    // An SFTP server can keep both spellings as separate filenames.
    var id: Data { Data(name.utf8) }
    var isDirectory: Bool { kind == .directory }
    var transferable: Bool { kind == .directory || kind == .regular }
}

struct FileListing: Decodable, Sendable {
    let path: String
    let entries: [FileEntry]
}

struct FileVersionHint: Codable, Sendable, Equatable {
    let size: UInt64?
    let modifiedUnix: Double?

    init(_ entry: FileEntry) {
        size = entry.size
        modifiedUnix = entry.modifiedUnix
    }
}

struct FileRequest: Encodable, Sendable {
    enum Operation: String, Encodable, Sendable { case list, mkdir, rename, remove, upload, download, read
        case directoryFingerprint = "directory_fingerprint"
    }

    let operation: Operation
    let path: String
    var to: String? = nil
    var directory: Bool? = nil
    var recursive: Bool? = nil
    var localPath: String? = nil
    var transferId: UUID? = nil
    var replace: Bool? = nil
    /// Only ever set when the daemon declared `sftp.terminal.resume`. An older
    /// daemon ignores an unknown field, so sending it unconditionally would be
    /// silently read as "full copy" — which is the exact failure this flag
    /// exists to prevent.
    var resume: Bool? = nil
    var largeFile: Bool? = nil
    /// Read only. Omitted means the daemon's own 1 MiB default. The encoder
    /// maps this to `max_bytes`, which the daemon accepts as an alias for
    /// `maxBytes`.
    var maxBytes: UInt64? = nil
    var sourceVersion: FileVersionHint? = nil
    var destinationVersion: FileVersionHint? = nil
    var directoryCopy: DirectoryCopyCondition? = nil
}

struct DirectoryCopyCondition: Codable, Sendable, Equatable {
    let source: FileVersionHint?
    let overwriteHash: String?
    var destination: FileVersionHint? = nil
}

struct DirectoryTransferReceipt: Decodable, Sendable {
    enum Status: String, Decodable, Sendable { case running, active, paused, failed, succeeded, unknown }
    let status: Status
    let bytes: UInt64?
}

struct FileResult: Decodable, Sendable {
    let ok: Bool
    /// Bytes copied by *this* request. A resumed copy reports only the new
    /// bytes, so the file on disk after success is `resumedFrom + bytes`.
    let bytes: UInt64?
    /// The offset a resumed copy continued from; zero or absent otherwise.
    let resumedFrom: UInt64?
    var sha256: String? = nil
}

struct FileProgress: Decodable, Sendable {
    /// Bytes staged so far, already including any resumed offset. It must never
    /// be added to `resumedFrom` a second time.
    let bytes: UInt64
    let total: UInt64?
    let resumedFrom: UInt64?
}

/// The daemon's answer to `operation: read`. `content` exists only when the
/// file was complete within the limit, valid UTF-8 and free of NUL bytes —
/// so a missing `content` is a fact to report, never an empty file.
struct FileReadResult: Decodable, Sendable {
    let ok: Bool
    let size: UInt64?
    let truncated: Bool
    let binary: Bool
    let content: String?

    private enum CodingKeys: String, CodingKey { case ok, size, truncated, binary, content }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        size = try container.decodeIfPresent(UInt64.self, forKey: .size)
        truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        binary = try container.decodeIfPresent(Bool.self, forKey: .binary) ?? false
        content = try container.decodeIfPresent(String.self, forKey: .content)
    }
}

protocol TerminalFileTransport: Sendable {
    var revision: UUID { get }
    var terminal: UUID { get }
    var capabilities: Set<String> { get }
    var supportsPreview: Bool { get }
    var supportsResume: Bool { get }
    var supportsClientStream: Bool { get }
    func list(_ path: String) async throws -> FileListing
    func run(_ request: FileRequest) async throws -> FileResult
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult
    func progress(_ id: UUID) async throws -> FileProgress
    func cancel(_ id: UUID) async throws
    func verify(_ id: UUID) async throws -> RemoteStreamFiles.Verification?
    func directoryReceipt(_ id: UUID) async throws -> DirectoryTransferReceipt?
    func invalidate()
}

extension TerminalFileTransport {
    var supportsClientStream: Bool { false }
    var supportsDirectoryCopy: Bool {
        if let api = self as? TerminalFileAPI, api.remoteHost != nil {
            return api.streamRecovery != nil && capabilities.contains("sftp.terminal.client_directory")
        }
        return capabilities.contains("sftp.terminal.directory_copy") && !supportsClientStream
    }
    func directoryReceipt(_ id: UUID) async throws -> DirectoryTransferReceipt? { nil }
    func verify(_ id: UUID) async throws -> RemoteStreamFiles.Verification? { nil }
    func invalidate() {}
}

struct TerminalFileAPI: TerminalFileTransport {
    let daemon: Daemon
    let revision: UUID
    let terminal: UUID
    /// The capabilities of the daemon instance this attachment belongs to. They
    /// travel with the API rather than being read from a live `Workspace`, so a
    /// request is always gated by the instance that will answer it.
    let capabilities: Set<String>

    var remoteHost: String? = nil
    var expectedRoute: RemoteEditorRoutePayload? = nil
    var recoveryScope: StreamRecoveryScope? = nil
    private let streams = RemoteStreamFiles()

    var streamRecovery: StreamRecoveryScope? {
        supportsClientStream && capabilities.contains(RemoteStreamFiles.recoveryCapability) ? recoveryScope : nil
    }

    var supportsClientStream: Bool {
        remoteHost != nil && expectedRoute != nil && capabilities.contains(RemoteStreamFiles.capability)
    }

    var supportsPreview: Bool { capabilities.contains("sftp.terminal.read") }
    var supportsResume: Bool {
        remoteHost == nil ? capabilities.contains("sftp.terminal.resume") : supportsClientStream
    }

    private var route: String { "/sftp/terminal/\(terminal.uuidString)" }
    private func scoped(_ path: String) -> String {
        guard let remoteHost else { return path }
        return path + "?host=" + DaemonSettings.pathSegment(remoteHost)
    }

    private func transferRoute(_ id: UUID) -> String { scoped("\(route)/transfers/\(id.uuidString)") }

    func list(_ path: String) async throws -> FileListing {
        try await daemon.post(FileListing.self, scoped(route), body: FileRequest(operation: .list, path: path),
                              revision: revision, timeout: 900)
    }

    func run(_ request: FileRequest) async throws -> FileResult {
        if remoteHost != nil, request.operation == .upload || request.operation == .download {
            if capabilities.contains(RemoteStreamFiles.capability) {
                guard let expectedRoute else {
                    throw DaemonError(message: L("主机连接配置已变化，请重新选择目标。"),
                                      status: 409, kind: .response, code: "route_changed")
                }
                if request.directoryCopy != nil, !supportsDirectoryCopy { throw FileDraftRecoveryError.unavailable }
                let saved = request.directoryCopy == nil ? nil : try await directoryCheckpoint(request.transferId)
                if let saved {
                    guard saved.remotePath.utf8.elementsEqual(request.path.utf8),
                          saved.localPath.utf8.elementsEqual((request.localPath ?? "").utf8),
                          saved.upload == (request.operation == .upload),
                          saved.replace == (request.replace == true) else {
                        throw RemoteClientFile.destinationChanged
                    }
                }
                return try await streams.run(request, route: expectedRoute, scope: streamRecovery,
                                             restoring: saved, exchange: streamExchange)
            }
            return try await transferClientBytes(request)
        }
        var body = request
        if remoteHost == nil, request.operation == .download, request.resume == true,
           capabilities.contains("sftp.terminal.large_download") {
            body.largeFile = true
        }
        let result = try await daemon.post(FileResult.self, scoped(route), body: body, revision: revision,
                                           timeout: request.transferId == nil ? 900 : 3_600)
        guard result.ok else { throw DaemonError(message: L("daemon 未确认文件操作。"), kind: .resultUnknown) }
        return result
    }

    /// Read-only preview on this terminal's own SFTP attachment. Nothing is
    /// written and no second SSH connection is opened.
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
        let result = try await daemon.post(
            FileReadResult.self, scoped(route),
            body: FileRequest(operation: .read, path: path, maxBytes: maxBytes),
            revision: revision, timeout: 900)
        guard result.ok else { throw DaemonError(message: L("daemon 未确认预览请求。"), kind: .resultUnknown) }
        return result
    }

    private func transferClientBytes(_ request: FileRequest) async throws -> FileResult {
        let exchange = try await RemoteClientFile(request)
        try Task.checkCancellation()
        let reply = try await daemon.post(RemoteClientFile.Reply.self, scoped(route + "/client-bytes"),
                                          body: exchange.payload, revision: revision, timeout: 3_600)
        return try await exchange.finish(reply)
    }

    func inspectSaved(_ record: StreamCheckpoint) async throws -> StreamRecoveryInspection {
        guard let streamRecovery, let expectedRoute else { throw FileDraftRecoveryError.unavailable }
        return try await streams.inspect(record, route: expectedRoute, scope: streamRecovery, exchange: streamExchange)
    }

    func resumeSaved(_ record: StreamCheckpoint) async throws -> FileResult {
        guard let streamRecovery, let expectedRoute else { throw FileDraftRecoveryError.unavailable }
        return try await streams.run(record.request, route: expectedRoute, scope: streamRecovery,
                                     restoring: record, exchange: streamExchange)
    }

    private func streamExchange(_ request: RemoteStreamFiles.Request) async throws -> RemoteStreamFiles.Reply {
        try await daemon.post(RemoteStreamFiles.Reply.self, scoped(route + "/client-stream"),
                              body: request, revision: revision,
                              timeout: [.begin, .finish, .verify, .recover].contains(request.operation) ? 900 : 60)
    }

    func progress(_ id: UUID) async throws -> FileProgress {
        if supportsClientStream { return try await streams.progress(id, recoverable: streamRecovery != nil, exchange: streamExchange) }
        return try await daemon.get(FileProgress.self, transferRoute(id), revision: revision)
    }

    func cancel(_ id: UUID) async throws {
        if supportsClientStream {
            try await streams.pause(id, recoverable: streamRecovery != nil, exchange: streamExchange)
        } else {
            _ = try await daemon.post(Acknowledgment.self, transferRoute(id), revision: revision)
        }
    }

    func verify(_ id: UUID) async throws -> RemoteStreamFiles.Verification? {
        guard supportsClientStream else { return nil }
        return try await streams.verify(id, scope: streamRecovery, exchange: streamExchange)
    }

    private func directoryCheckpoint(_ id: UUID?) async throws -> StreamCheckpoint? {
        guard let scope = streamRecovery, let id else { return nil }
        return try await Task.detached {
            try scope.disk.scan().records.first { $0.id == id }
        }.value
    }

    func directoryReceipt(_ id: UUID) async throws -> DirectoryTransferReceipt? {
        if supportsClientStream {
            guard let saved = try await directoryCheckpoint(id) else {
                return DirectoryTransferReceipt(status: .unknown, bytes: nil)
            }
            let result = try await inspectSaved(saved)
            return DirectoryTransferReceipt(
                status: result.finished ? .succeeded : (result.canResume ? .paused : .unknown), bytes: result.bytes)
        }
        do {
            return try await daemon.get(DirectoryTransferReceipt.self, "/transfers/\(id.uuidString)", revision: revision)
        } catch let error as DaemonError where error.status == 404 {
            if error.code == "transfer_result_unavailable", let status = error.transferPreviousStatus {
                return DirectoryTransferReceipt(status: status, bytes: nil)
            }
            return nil
        }
    }

    func invalidate() { streams.invalidate() }

}
