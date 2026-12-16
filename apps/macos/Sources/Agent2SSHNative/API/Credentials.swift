import Foundation

struct CredentialStatus: Decodable, Sendable {
    let initialized: Bool
    let unlocked: Bool
    let migrationWarning: String?

    var label: String {
        if unlocked { return "凭据库已解锁" }
        return initialized ? "凭据库已锁定" : "尚未设置主密码"
    }

    var intent: UnlockIntent? {
        unlocked ? nil : (initialized ? .unlock : .initialize)
    }
}

enum UnlockIntent: String, Encodable, Identifiable, Sendable {
    case initialize, unlock
    var id: String { rawValue }
    var title: String { self == .initialize ? "设置主密码" : "解锁凭据库" }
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
