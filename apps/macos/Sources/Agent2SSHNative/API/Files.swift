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

struct FileRequest: Encodable, Sendable {
    enum Operation: String, Encodable, Sendable { case list, mkdir, rename, remove, upload, download }

    let operation: Operation
    let path: String
    var to: String? = nil
    var directory: Bool? = nil
    var recursive: Bool? = nil
    var localPath: String? = nil
    var transferId: UUID? = nil
    var replace: Bool? = nil
}

struct FileResult: Decodable, Sendable {
    let ok: Bool
    let bytes: UInt64?
}

struct FileProgress: Decodable, Sendable {
    let bytes: UInt64
    let total: UInt64?
}

struct TerminalFileAPI: Sendable {
    let daemon: Daemon
    let revision: UUID
    let terminal: UUID

    private var route: String { "/sftp/terminal/\(terminal.uuidString)" }
    private func transferRoute(_ id: UUID) -> String { "\(route)/transfers/\(id.uuidString)" }

    func list(_ path: String) async throws -> FileListing {
        try await daemon.post(FileListing.self, route, body: FileRequest(operation: .list, path: path),
                              revision: revision, timeout: 900)
    }

    func run(_ request: FileRequest) async throws -> FileResult {
        let result = try await daemon.post(FileResult.self, route, body: request, revision: revision,
                                           timeout: request.transferId == nil ? 900 : 3_600)
        guard result.ok else { throw DaemonError(message: "daemon 未确认文件操作。", kind: .resultUnknown) }
        return result
    }

    func progress(_ id: UUID) async throws -> FileProgress {
        try await daemon.get(FileProgress.self, transferRoute(id), revision: revision)
    }

    func cancel(_ id: UUID) async throws {
        _ = try await daemon.post(Acknowledgment.self, transferRoute(id), revision: revision)
    }
}
