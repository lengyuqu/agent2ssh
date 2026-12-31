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
