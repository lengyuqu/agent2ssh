import Foundation

// MARK: - Local configuration snapshots (PA11, contract `config.snapshots`)

/// `ConfigSnapshotInfo` as the daemon serialises it (snake_case `created_at`).
struct ConfigSnapshotInfo: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String?
    let createdAt: String?
    let files: [String]

    var displayLabel: String {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? L("未命名快照") : trimmed
    }

    /// The daemon creates these automatically before a restore, template apply
    /// or cloud restore. They are ordinary snapshots, labelled here so the user
    /// can tell which ones were made for them.
    var isAutomatic: Bool {
        let value = (label ?? "").lowercased()
        return value == "pre-restore" || value == "pre-template" || value == "pre-cloud-restore"
    }

    var automaticTitle: String? {
        guard isAutomatic else { return nil }
        switch (label ?? "").lowercased() {
        case "pre-restore": return L("恢复前自动快照")
        case "pre-template": return L("模板应用前自动快照")
        case "pre-cloud-restore": return L("云端恢复前自动快照")
        default: return L("自动快照")
        }
    }

    var createdDisplay: String { P3Date.display(createdAt) }
}

struct ConfigSnapshotCreateRequest: Encodable, Sendable {
    let label: String?
}

struct ConfigSnapshotRestoreResponse: Decodable, Equatable, Sendable {
    let restored: ConfigSnapshotInfo
    let rollbackSnapshotId: String
    let rollbackSnapshot: ConfigSnapshotInfo
}

struct ConfigSnapshotDeleteResponse: Decodable, Equatable, Sendable {
    let deleted: Bool
}

// MARK: - Built-in configuration templates (PA12, `config.templates`)

/// The template definition is owned by the daemon (`src-tauri/src/config-templates.json`);
/// the client never hardcodes a template's name, description or file list.
struct ConfigTemplateInfo: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let templateDescription: String
    let files: [String]

    private enum CodingKeys: String, CodingKey {
        case id, name, files
        case templateDescription = "description"
    }

    var description: String { templateDescription }
}

struct ConfigTemplateApplyResponse: Decodable, Equatable, Sendable {
    let templateId: String
    let appliedFiles: [String]
    let rollbackSnapshotId: String
    let rollbackSnapshot: ConfigSnapshotInfo
}

// MARK: - Team configuration export / import (`config.export|import`)

struct TeamConfigImportPreview: Decodable, Equatable, Sendable {
    let hostsToAdd: [String]
    let hostsToSkip: [String]
    let hostsToUpdate: [String]
    let riskRulesChange: String?
    let playbooksChange: String?
    let summary: String
}

struct TeamConfigImportResult: Decodable, Equatable, Sendable {
    let hostsAdded: Int
    let hostsSkipped: Int
    let hostsUpdated: Int
    let riskRulesImported: Bool
    let playbooksImported: Bool
}

/// Refuses to save an export that still carries secrets.
///
/// The daemon strips `key_path`, `password` and `passphrase` from hosts and
/// never bundles key material or `known_hosts`. This check is a client-side
/// backstop: if a daemon ever returned one of those fields the file is not
/// written at all, and the user is told why.
enum TeamConfigExportSafety {
    struct UnsafeExport: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static let forbiddenTopLevelKeys: Set<String> = [
        "known_hosts", "knownHosts", "private_keys", "privateKeys", "keys", "recordings",
    ]
    static let forbiddenHostKeys: Set<String> = [
        "password", "passphrase", "key_path", "keyPath",
    ]

    static func validate(_ data: Data) throws {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw UnsafeExport(reason: L("导出内容不是有效 JSON，未写入文件。"))
        }
        guard let object = value.objectValue else {
            throw UnsafeExport(reason: L("导出内容不是配置对象，未写入文件。"))
        }
        for key in object.keys where forbiddenTopLevelKeys.contains(key) {
            throw UnsafeExport(reason: L("导出内容包含禁止导出的字段「\(key)」（私钥、known_hosts 等不随配置导出），已拒绝写入文件。"))
        }
        if let hosts = object["hosts"]?.arrayValue {
            for host in hosts {
                guard let fields = host.objectValue else { continue }
                for key in fields.keys where forbiddenHostKeys.contains(key) {
                    if let field = fields[key], !field.isNull {
                        throw UnsafeExport(reason: L("导出内容仍包含主机凭据字段「\(key)」，已拒绝写入文件。请更新 daemon 后重试。"))
                    }
                }
            }
        }
        let text = String(decoding: data, as: UTF8.self)
        if text.contains("PRIVATE KEY-----") {
            throw UnsafeExport(reason: L("导出内容疑似包含私钥材料，已拒绝写入文件。"))
        }
    }

    /// Reads an imported bundle and confirms it is a JSON object without
    /// altering it. The original bytes are kept so the preview and the write
    /// send exactly what the user reviewed.
    static func validateImport(_ data: Data) throws -> Int {
        let value: JSONValue
        do {
            value = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw UnsafeExport(reason: L("所选文件不是有效 JSON。"))
        }
        guard let object = value.objectValue else {
            throw UnsafeExport(reason: L("所选文件不是团队配置对象（需要包含 hosts 等字段）。"))
        }
        guard let hosts = object["hosts"]?.arrayValue else {
            throw UnsafeExport(reason: L("所选文件缺少 hosts 数组，不是团队配置导出文件。"))
        }
        return hosts.count
    }
}

// MARK: - SSH config sync (`ssh-sync/diff`, `ssh-sync/export`)

struct SshSyncHostDiff: Decodable, Equatable, Sendable {
    let name: String
    let host: String
    let user: String?
    let port: Int?

    var addressLine: String {
        var value = host
        if let user, !user.isEmpty { value = "\(user)@\(value)" }
        if let port { value += ":\(port)" }
        return value
    }
}

struct SshSyncHostConflict: Decodable, Equatable, Sendable {
    let name: String
    let field: String
    let agent2sshValue: String
    let sshConfigValue: String
}

struct SshSyncDiff: Decodable, Equatable, Sendable {
    let onlyInAgent2Ssh: [SshSyncHostDiff]
    let onlyInSshConfig: [SshSyncHostDiff]
    let conflicts: [SshSyncHostConflict]
    let matching: [String]
    let summary: String
}

extension SshSyncDiff {
    func matchesReviewedDiff(_ other: Self) -> Bool {
        // The daemon builds arrays from hash maps. Compare the rows without
        // making confirmation depend on their order on the wire.
        onlyInAgent2Ssh.sorted { $0.name < $1.name } == other.onlyInAgent2Ssh.sorted { $0.name < $1.name }
            && onlyInSshConfig.sorted { $0.name < $1.name } == other.onlyInSshConfig.sorted { $0.name < $1.name }
            && conflicts.sorted { ($0.name, $0.field) < ($1.name, $1.field) }
                == other.conflicts.sorted { ($0.name, $0.field) < ($1.name, $1.field) }
            && matching.sorted() == other.matching.sorted()
    }
}

struct RegisteredSyncToolsTarget: Hashable, Sendable {
    let serviceName: String
    let instance: UUID
    let hostRevision: UUID

    // Both endpoints use fixed paths resolved under the target daemon account.
    static let sshConfig = "~/.ssh/config"
    static let sshInclude = "~/.ssh/config.d/agent2ssh.conf"
}

struct RegisteredSshSyncDraft: Equatable, Sendable {
    let target: RegisteredSyncToolsTarget
    let diff: SshSyncDiff
}

struct SshSyncExportResult: Decodable, Equatable, Sendable {
    let path: String
    let hostsExported: Int
}
