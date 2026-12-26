import Foundation

struct RemovedResponse: Decodable, Sendable {
    let removed: Bool
}

struct TrustImport: Encodable, Sendable {
    let path: String?
    let preview: Bool
}

struct TrustImportSummary: Decodable, Sendable {
    let imported: Int
    let skipped: Int
    let conflicts: Int
}

struct SystemTrustRequest: Encodable, Sendable {
    let hostName: String
    let port: Int
    let expectedPath: String
    let confirmRevision: String?
}

struct SystemTrustResult: Decodable, Sendable {
    let hostName: String
    let port: Int
    let path: String
    let backupPath: String
    let revision: String
    let matching: Int
    let removed: Int
}

struct ChangeMasterPassword: Encodable, Sendable {
    let newPassword: String
}
