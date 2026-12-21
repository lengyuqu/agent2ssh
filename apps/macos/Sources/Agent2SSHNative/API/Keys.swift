import Foundation

enum KeyAlgorithm: String, CaseIterable, Codable, Sendable {
    case ed25519, rsa

    var label: String { self == .ed25519 ? "Ed25519" : "RSA" }

    struct Default: Decodable, Sendable {
        let algorithm: KeyAlgorithm
    }
}

struct ManagedKey: Decodable, Identifiable, Sendable {
    let name: String
    let privatePath: String
    let publicPath: String
    let publicKey: String
    let keyType: String
    let createdAt: String?

    var id: String { name }
    var algorithmLabel: String { KeyAlgorithm(rawValue: keyType)?.label ?? (keyType == "unknown" ? L("未知算法") : keyType) }

    func matches(path: String?) -> Bool {
        guard let path else { return false }
        let expanded: String
        if path.hasPrefix("~/"), let home = ProcessInfo.processInfo.environment["HOME"] {
            expanded = home + String(path.dropFirst())
        } else {
            expanded = NSString(string: path).expandingTildeInPath
        }
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            == URL(fileURLWithPath: privatePath).resolvingSymlinksInPath()
    }

    struct Generate: Encodable, Sendable {
        let name: String
        let comment: String?
        let algorithm: KeyAlgorithm?
    }

    struct Import: Encodable, Sendable {
        let sourcePath: String
        let name: String
    }

    enum Write: Sendable {
        case generate(Generate)
        case copy(Import)

        var name: String {
            switch self {
            case let .generate(value): value.name
            case let .copy(value): value.name
            }
        }
    }
}

struct RememberPassphrase: Encodable, Sendable {
    let passphrase: String
}
