import Foundation

// MARK: - Desktop encrypted WebDAV backup (PA10, contract `webdav.sync`)
//
// `GET /webdav/config` returns the desktop backup configuration and its status.
// `GET /webdav/status` is deliberately not used here: that route reports the
// CLI's versioned multi-file sync (`webdav.toml`), a different store with
// different semantics.

struct DesktopWebDavStatus: Decodable, Equatable, Sendable {
    let configured: Bool
    let enabled: Bool
    let lastAction: String?
    let lastSuccess: Bool?
    let lastMessage: String?
    let lastSyncAt: String?
    let lastUploadedBytes: Int?
    let lastRemotePath: String?
    let portableDigest: String?
    let syncState: String
    let syncSummary: String

    var actionTitle: String {
        guard let lastAction else { return L("尚无操作") }
        switch lastAction {
        case "test": return L("测试连接")
        case "upload": return L("上传备份")
        case "download": return L("下载备份")
        case "restore": return L("恢复云端配置")
        default: return lastAction
        }
    }

    var resultTitle: String {
        switch lastSuccess {
        case true?: L("成功")
        case false?: L("失败")
        case nil: L("尚无结果")
        }
    }

    var timeDisplay: String { P3Date.display(lastSyncAt) }
}

struct DesktopWebDavConfigView: Decodable, Equatable, Sendable {
    let enabled: Bool
    let configured: Bool
    let url: String
    let username: String?
    let remotePath: String
    let passwordConfigured: Bool
    let syncPasswordConfigured: Bool
    let status: DesktopWebDavStatus
}

/// Every field is optional: absent keeps the saved value, a blank/omitted
/// secret keeps the stored secret, and `clear_*` deletes it. The client never
/// puts a saved secret into this request unless the user typed a replacement.
struct DesktopWebDavUpdateRequest: Encodable, Equatable, Sendable {
    var enabled: Bool?
    var url: String?
    var username: String?
    var remotePath: String?
    var password: String?
    var clearPassword: Bool?
    var syncPassword: String?
    var clearSyncPassword: Bool?
}

struct DesktopWebDavPullResult: Decodable, Equatable, Sendable {
    let id: String
    let path: String
    let bytes: Int
    let fileCount: Int
    let remotePath: String
}

struct DesktopWebDavTarget: Encodable, Equatable, Sendable {
    let url: String
    let username: String
    let remotePath: String
    let enabled: Bool

    init(_ config: DesktopWebDavConfigView) {
        url = config.url
        username = config.username ?? ""
        remotePath = config.remotePath
        enabled = config.enabled
    }
}

struct DesktopWebDavTargetRequest: Encodable, Sendable {
    let expectedTarget: DesktopWebDavTarget
    var syncContext: Bool? = nil
}

struct DesktopWebDavRestoreRequest: Encodable, Equatable, Sendable {
    let expectedTarget: DesktopWebDavTarget?
    let downloadId: String?
}

struct DesktopWebDavRestoreResult: Decodable, Equatable, Sendable {
    let backupId: String
    let fileCount: Int
    let source: String
    let downloadId: String?
    let remotePath: String

    var sourceTitle: String {
        source == "download" ? L("已下载的备份副本") : L("当前远端备份")
    }
}

// MARK: - Dataset V2

struct WebDavDatasetTarget: Codable, Equatable, Sendable {
    let serviceId: String
    let serviceInstanceId: UUID
    let url: String
    let username: String
    let remotePath: String
    let enabled: Bool

    var fingerprint: String {
        RemoteTextEncoding.sha256Hex(Data([serviceId, url, username, remotePath, enabled ? "1" : "0"]
            .joined(separator: "\u{0}").utf8))
    }

    // A URL can carry query parameters. The confirmation needs the server
    // and path, without exposing any opaque parameters in the interface.
    var displayDestination: String {
        var parts = URLComponents(string: url)
        parts?.user = nil
        parts?.password = nil
        parts?.query = nil
        parts?.fragment = nil
        return [parts?.string ?? "", remotePath].filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

struct WebDavDatasetConfig: Decodable, Sendable {
    let expectedTarget: WebDavDatasetTarget
    let passwordConfigured: Bool
    let syncPasswordConfigured: Bool
}

struct WebDavDatasetUpdate: Encodable, Sendable, Equatable {
    var enabled = false
    var url = ""
    var username = ""
    var remotePath = "dataset-v2/default/head.a2ssh-v2"
    var password: String?
    var syncPassword: String?
    var clearPassword = false

    init() {}

    init(_ config: WebDavDatasetConfig) {
        enabled = config.expectedTarget.enabled
        url = config.expectedTarget.url
        username = config.expectedTarget.username
        if !config.expectedTarget.remotePath.isEmpty { remotePath = config.expectedTarget.remotePath }
    }
}

enum WebDavDatasetKind: String, Codable, Sendable {
    case connection, group, proxy, managedKey = "managed_key", credential, profile, memory, snippet, playbook, preference
    case behaviorSetting = "behavior_setting"

    static func scope(credentials: Bool) -> [Self] {
        let portable: [Self] = [.connection, .group, .proxy, .managedKey, .profile, .memory, .snippet, .playbook, .preference]
        return credentials ? portable + [.credential] : portable
    }

    var title: String {
        switch self {
        case .connection: L("连接")
        case .group: L("分组")
        case .proxy: L("代理")
        case .managedKey: L("受管密钥")
        case .credential: L("凭据")
        case .profile: L("连接档案")
        case .memory: L("共享记忆")
        case .snippet: L("片段")
        case .playbook: L("剧本")
        case .preference: L("偏好设置")
        case .behaviorSetting: L("行为设置")
        }
    }
}

enum WebDavDatasetAction: String, Codable, Sendable {
    case join, sync, createBackup = "create_backup", restoreMerge = "restore_merge"
    case restoreReplaceScope = "restore_replace_scope"

    var title: String {
        switch self {
        case .join: L("首次接入")
        case .sync: L("双向同步")
        case .createBackup: L("创建版本备份")
        case .restoreMerge: L("合并恢复")
        case .restoreReplaceScope: L("替换恢复选定范围")
        }
    }

    var isSync: Bool { self == .join || self == .sync }
    var isRestore: Bool { self == .restoreMerge || self == .restoreReplaceScope }
}

struct WebDavDatasetObject: Codable, Hashable, Sendable {
    let kind: WebDavDatasetKind
    let id: UUID
}

struct WebDavDatasetPlanRequest: Encodable, Sendable {
    let operation: WebDavDatasetAction
    let expectedTarget: WebDavDatasetTarget
    var datasetId: UUID?
    let scope: [WebDavDatasetKind]
    var downloadId: UUID?
}

struct WebDavDatasetChoice: Codable, Hashable, Sendable {
    let type: Kind
    let target: WebDavDatasetObject?

    enum Kind: String, Codable, Sendable {
        case keepLocal = "keep_local", useRemote = "use_remote", keepBoth = "keep_both", associate
        case deferred = "defer"
    }

    var title: String {
        switch type {
        case .keepLocal: L("保留本地")
        case .useRemote: L("使用云端")
        case .keepBoth: L("保留两份")
        case .associate:
            if let target { L("关联 \(target.kind.title) \(target.id.uuidString.prefix(8))") }
            else { L("关联") }
        case .deferred: L("稍后处理")
        }
    }
}

struct WebDavDatasetConflict: Decodable, Identifiable, Sendable {
    let conflictId: UUID
    let object: WebDavDatasetObject
    let label: String
    let reason: String
    let decisions: [WebDavDatasetChoice]
    let dependencies: [WebDavDatasetObject]
    var id: UUID { conflictId }

    var reasonTitle: String {
        switch reason {
        case "association_required": L("需要确认对象关联")
        case "identity_changed": L("连接身份或路线已变化")
        case "concurrent_edit": L("本地和云端同时修改")
        case "credential_changed": L("本地和云端的凭据不同")
        case "delete_versus_edit": L("一端删除，另一端修改")
        case "referenced_object": L("该对象仍有引用")
        case "name_collision": L("名称重复")
        case "behavior_approval": L("需要确认行为设置")
        default: L("需要人工处理")
        }
    }
}

struct WebDavDatasetChanges: Decodable, Sendable {
    let received: Int
    let published: Int
    let merged: Int
    let unchanged: Int
    let conflicts: Int
    let needsCredentials: Int
    let needsConfirmation: Int
    let deletions: Int

    var hasWork: Bool { received > 0 || published > 0 || merged > 0 || deletions > 0 }
    var pending: WebDavDatasetPending {
        .init(conflicts: conflicts, needsCredentials: needsCredentials, needsConfirmation: needsConfirmation)
    }
}

struct WebDavDatasetPlan: Decodable, Identifiable, Sendable {
    let planId: UUID
    let operation: WebDavDatasetAction
    let expectedTarget: WebDavDatasetTarget
    let datasetId: UUID
    let scope: [WebDavDatasetKind]
    let createdAt: String
    let expiresAt: String
    let changes: WebDavDatasetChanges
    let conflicts: [WebDavDatasetConflict]
    var id: UUID { planId }
}

struct WebDavDatasetApply: Encodable, Sendable {
    struct Decision: Encodable, Sendable {
        let conflictId: UUID
        let choice: WebDavDatasetChoice
    }
    let planId: UUID
    let operationId: UUID
    let confirmedScope: [WebDavDatasetKind]
    let decisions: [Decision]
}

struct WebDavDatasetPending: Decodable, Sendable {
    let conflicts: Int
    let needsCredentials: Int
    let needsConfirmation: Int
    var hasItems: Bool { conflicts > 0 || needsCredentials > 0 || needsConfirmation > 0 }
}

struct WebDavDatasetReceipt: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case inProgress = "in_progress", completed, partial, blocked, failed, cancelled
        case outcomeUnknown = "outcome_unknown", recoveryRequired = "recovery_required"

        var needsLookup: Bool { self == .inProgress || self == .outcomeUnknown || self == .recoveryRequired }

        var title: String {
            switch self {
            case .inProgress: L("正在处理")
            case .completed: L("操作完成")
            case .partial: L("部分完成")
            case .blocked: L("操作已暂停")
            case .failed: L("操作失败")
            case .cancelled: L("操作已取消")
            case .outcomeUnknown: L("结果待确认")
            case .recoveryRequired: L("服务需恢复")
            }
        }
    }
    struct Remote: Decodable, Sendable {
        let status: String
        let commitId: UUID?
        let backupId: UUID?
    }
    let operationId: UUID
    let planId: UUID
    let status: Status
    let syncEffect: WebDavDatasetEffect
    let remote: Remote
    let local: String
    let remaining: WebDavDatasetPending
    let error: String?
}

enum WebDavDatasetEffect: String, Decodable, Sendable {
    case unchanged, received, uploaded, merged

    var title: String {
        switch self {
        case .unchanged: L("无变更")
        case .received: L("已接收")
        case .uploaded: L("已上传")
        case .merged: L("已合并")
        }
    }
}

struct WebDavDatasetStatus: Decodable, Sendable {
    let state: String
    let expectedTarget: WebDavDatasetTarget?
    let datasetId: UUID?
    let verifiedCommitId: UUID?
    let syncEffect: WebDavDatasetEffect?
    let remaining: WebDavDatasetPending
    let error: String?

    var title: String {
        switch state {
        case "in_sync": L("已同步")
        case "local_ahead": L("本地有待发布变更")
        case "remote_ahead": L("云端有待接收变更")
        case "partial": L("部分完成")
        case "conflict": L("有冲突待处理")
        case "needs_credentials": L("有凭据待补录")
        case "locked": L("凭据库已锁定")
        case "target_changed": L("目标已变化")
        case "outcome_unknown": L("结果待确认")
        case "unsupported": L("服务不支持所需操作")
        case "recovery_required": L("服务需恢复")
        case "unconfigured": L("尚未配置")
        default: L("同步状态未知")
        }
    }
}

struct WebDavLocalHistory: Decodable, Sendable {
    struct Entry: Decodable, Identifiable, Sendable {
        let downloadId: UUID
        let createdAt: String
        let scope: [WebDavDatasetKind]
        let objects: Int
        let connections: Int
        var id: UUID { downloadId }
    }
    let limit: Int
    let backups: [Entry]
}

struct WebDavLocalRetention: Encodable, Sendable {
    let expectedTarget: WebDavDatasetTarget
    let limit: Int
}

struct WebDavDatasetBackup: Decodable, Identifiable, Sendable {
    let backupId: UUID
    let createdAt: String
    let commitId: UUID
    var id: UUID { backupId }
}

struct WebDavDatasetBackupList: Decodable, Sendable {
    let backups: [WebDavDatasetBackup]
}

struct WebDavDatasetDownloadRequest: Encodable, Sendable {
    let expectedTarget: WebDavDatasetTarget
    var backupId: UUID?
    var legacyDownloadId: String?
    var legacyCliUrl: String?
}

struct WebDavDatasetDownload: Decodable, Sendable {
    let downloadId: UUID
    let datasetId: UUID
    let objects: Int
    let needsCredentials: Int
}

struct WebDavDatasetUndoRequest: Encodable, Sendable {
    let expectedTarget: WebDavDatasetTarget
    let operationId: UUID
}

struct WebDavDatasetUndo: Decodable, Sendable {
    let operationId: UUID
    let undone: Bool
}

@MainActor
protocol WebDavDatasetService: AnyObject {
    func datasetConfig() async throws -> WebDavDatasetConfig
    func datasetUpdate(_ request: WebDavDatasetUpdate) async throws -> WebDavDatasetConfig
    func datasetStatus() async throws -> WebDavDatasetStatus
    func datasetPlan(_ request: WebDavDatasetPlanRequest) async throws -> WebDavDatasetPlan
    func datasetApply(_ request: WebDavDatasetApply) async throws -> WebDavDatasetReceipt
    func datasetOperation(_ id: UUID) async throws -> WebDavDatasetReceipt
    func datasetLocalHistory(_ update: WebDavLocalRetention?) async throws -> WebDavLocalHistory
    func datasetBackups() async throws -> WebDavDatasetBackupList
    func datasetDownload(_ request: WebDavDatasetDownloadRequest) async throws -> WebDavDatasetDownload
    func datasetUndo(_ request: WebDavDatasetUndoRequest) async throws -> WebDavDatasetUndo
}

@MainActor
final class DaemonWebDavDatasetAPI: WebDavDatasetService {
    nonisolated static let capability = "webdav.dataset.v2"

    private let daemon: Daemon
    private let revision: UUID

    init(daemon: Daemon, revision: UUID) {
        self.daemon = daemon
        self.revision = revision
    }

    private func timeout(_ value: TimeInterval) -> TimeInterval {
        daemon.remoteWorkflow == nil ? value : max(value + 10, 55)
    }

    func datasetConfig() async throws -> WebDavDatasetConfig {
        try await daemon.webDavDatasetRead(WebDavDatasetConfig.self, "config", revision: revision, timeout: timeout(8))
    }

    func datasetUpdate(_ request: WebDavDatasetUpdate) async throws -> WebDavDatasetConfig {
        guard daemon.remoteWorkflow == nil else {
            throw DaemonError(message: L("请在服务所在设备上保存 V2 目标。"))
        }
        return try await daemon.webDavDatasetSend(WebDavDatasetConfig.self, "config", method: "PUT",
                                                  body: request, revision: revision, timeout: 30)
    }

    func datasetStatus() async throws -> WebDavDatasetStatus {
        try await daemon.webDavDatasetRead(WebDavDatasetStatus.self, "status", revision: revision, timeout: timeout(90))
    }

    func datasetPlan(_ request: WebDavDatasetPlanRequest) async throws -> WebDavDatasetPlan {
        try await send(WebDavDatasetPlan.self, "plan", request)
    }

    func datasetApply(_ request: WebDavDatasetApply) async throws -> WebDavDatasetReceipt {
        try await send(WebDavDatasetReceipt.self, "apply", request, limit: 180)
    }

    func datasetOperation(_ id: UUID) async throws -> WebDavDatasetReceipt {
        try await daemon.webDavDatasetRead(WebDavDatasetReceipt.self, "operations/" + id.uuidString,
                                           revision: revision, timeout: timeout(180))
    }

    func datasetLocalHistory(_ update: WebDavLocalRetention?) async throws -> WebDavLocalHistory {
        guard daemon.remoteWorkflow == nil else { throw DaemonError(message: L("请在服务所在设备上查看本机备份。")) }
        if let update {
            return try await daemon.webDavDatasetSend(WebDavLocalHistory.self, "local-backups", method: "PUT",
                                                      body: update, revision: revision, timeout: 30)
        }
        return try await daemon.webDavDatasetRead(WebDavLocalHistory.self, "local-backups", revision: revision, timeout: 30)
    }

    func datasetBackups() async throws -> WebDavDatasetBackupList {
        try await daemon.webDavDatasetRead(WebDavDatasetBackupList.self, "backups", revision: revision, timeout: timeout(90))
    }

    func datasetDownload(_ request: WebDavDatasetDownloadRequest) async throws -> WebDavDatasetDownload {
        try await send(WebDavDatasetDownload.self, "download", request)
    }

    func datasetUndo(_ request: WebDavDatasetUndoRequest) async throws -> WebDavDatasetUndo {
        try await send(WebDavDatasetUndo.self, "undo", request)
    }

    private func send<T: Decodable & Sendable>(_ type: T.Type, _ resource: String,
                                               _ body: any Encodable & Sendable,
                                               limit: TimeInterval = 90) async throws -> T {
        try await daemon.webDavDatasetSend(type, resource, method: "POST", body: body,
                                           revision: revision, timeout: timeout(limit))
    }
}
