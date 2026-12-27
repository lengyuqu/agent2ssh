import Foundation

struct StreamRecoveryScope: Sendable {
    let profile: URL
    let service: String

    var disk: NativeRecoveryDisk<StreamCheckpoint> {
        NativeRecoveryDisk(profile: profile, folder: "native-file-transfer-recovery",
                           maxEnvelope: 64 * 1024, maxRecords: 128)
    }

    func matches(_ checkpoint: StreamCheckpoint, host: String, route: RemoteEditorRoutePayload) -> Bool {
        checkpoint.service == service && checkpoint.host == host && checkpoint.route == route
    }
}

struct StreamCheckpoint: NativeRecoveryRecord {
    struct Page: Codable, Sendable {
        let offset: UInt64
        let digest: String
    }

    let id: UUID
    let service: String
    let host: String
    let route: RemoteEditorRoutePayload
    let localPath: String
    let remotePath: String
    let upload: Bool
    let replace: Bool
    let parentDevice: Int32
    let parentInode: UInt64
    let localVersion: RemoteClientFile.LocalVersion?
    let stageDevice: Int32
    let stageInode: UInt64
    var updatedAt = Date()
    var confirmed: Page
    var pending: Page?
    var total: UInt64?
    var localOverwriteHash: String? = nil

    var request: FileRequest {
        FileRequest(operation: upload ? .upload : .download, path: remotePath,
                    localPath: localPath, transferId: id, replace: replace)
    }

    var name: String { URL(fileURLWithPath: localPath).lastPathComponent }

    func validated() throws -> Self {
        let digest = { (value: String) in
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard digest(service), !host.isEmpty, route.profiles.first?.name == host,
              FilePath.shellQuoted(remotePath) != nil,
              localPath.hasPrefix("/"), !localPath.utf8.contains(0), !name.isEmpty,
              digest(confirmed.digest), confirmed.offset <= (total ?? UInt64.max) else {
            throw FileDraftRecoveryError.corrupt
        }
        if let localOverwriteHash {
            guard !upload, replace, digest(localOverwriteHash) else { throw FileDraftRecoveryError.corrupt }
        }
        if let pending {
            guard !upload, digest(pending.digest), pending.offset > confirmed.offset,
                  pending.offset - confirmed.offset <= UInt64(RemoteStreamFiles.pageSize),
                  pending.offset <= (total ?? UInt64.max) else { throw FileDraftRecoveryError.corrupt }
        }
        return self
    }
}

struct StreamRecoveryInspection: Sendable {
    let bytes: UInt64
    let total: UInt64
    let canResume: Bool
    let finished: Bool
}
