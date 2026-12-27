import Foundation

struct CredentialStatus: Decodable, Sendable {
    let initialized: Bool
    let unlocked: Bool
    let migrationWarning: String?
    let automatic: Bool?
    let keyMissing: Bool?

    var ready: Bool { unlocked || (automatic == true && !initialized) }
    var canRotate: Bool { unlocked && automatic != true }

    var label: String {
        if keyMissing == true { return L("请恢复系统钥匙串或本机密钥文件后重试") }
        if automatic == true { return ready ? L("凭据自动加密，无需主密码") : L("需要原主密码恢复已有凭据") }
        if unlocked { return L("凭据库已解锁") }
        return initialized ? L("凭据库已锁定") : L("尚未设置主密码")
    }

    var registeredRecoveryGuide: String? {
        if keyMissing == true {
            return L("请在登记服务所在设备恢复系统钥匙串或本机密钥文件，然后刷新状态。")
        }
        guard !ready else { return nil }
        if automatic == true {
            return L("请在登记服务所在设备使用原主密码恢复已有凭据，然后刷新状态。")
        }
        return initialized
            ? L("请在登记服务所在设备解锁凭据库，然后刷新状态。")
            : L("请在登记服务所在设备初始化凭据库，然后刷新状态。")
    }

    var intent: UnlockIntent? {
        ready || keyMissing == true ? nil : (initialized ? .unlock : .initialize)
    }
}

enum UnlockIntent: String, Encodable, Identifiable, Sendable {
    case initialize, unlock
    var id: String { rawValue }
    var title: String { self == .initialize ? L("设置主密码") : L("解锁凭据库") }
}

struct UnlockCredentials: Encodable, Sendable {
    let intent: UnlockIntent
    let password: String
}

struct AuthenticationPrompt: Decodable, Sendable, Identifiable, Equatable {
    let nonce: String
    let promptText: String
    var id: String { nonce }
    var shortID: String { String(nonce.prefix(8)) }

    struct List: Decodable, Sendable {
        let pending: [AuthenticationPrompt]
    }

    struct Answer: Encodable, Sendable {
        let nonce: String
        let answer: String
    }

    struct Receipt: Decodable, Sendable {
        let nonce: String
        let status: String
    }
}


struct RemoteCredentialContext: Equatable, Hashable, Sendable {
    let service: String
    let instance: UUID
    let revision: UUID
    let binding: UUID
}

struct PassphraseCacheHost: Identifiable, Equatable {
    let id: String
    let route: RemoteEditorRoutePayload?

    func matches(_ alias: String, route: SharedHostRoute) -> Bool {
        id.utf8.elementsEqual(alias.utf8) && id.utf8.elementsEqual(route.host.name.utf8)
            && self.route == RemoteEditorRoutePayload(route: route)
    }
}
