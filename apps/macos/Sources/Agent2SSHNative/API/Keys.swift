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
    let hostReferences: [HostReference]?

    struct HostReference: Decodable, Sendable {
        let alias: String
        let keyPath: String
    }

    init(name: String, privatePath: String, publicPath: String, publicKey: String, keyType: String,
         createdAt: String?, hostReferences: [HostReference]? = nil) {
        self.name = name
        self.privatePath = privatePath
        self.publicPath = publicPath
        self.publicKey = publicKey
        self.keyType = keyType
        self.createdAt = createdAt
        self.hostReferences = hostReferences
    }

    var id: String { name }
    var algorithmLabel: String { KeyAlgorithm(rawValue: keyType)?.label ?? (keyType == "unknown" ? L("未知算法") : keyType) }

    func sameInventoryEntry(as other: ManagedKey) -> Bool {
        name.utf8.elementsEqual(other.name.utf8) && privatePath.utf8.elementsEqual(other.privatePath.utf8)
            && publicKey == other.publicKey && createdAt == other.createdAt
    }

    func references(_ host: Host, remote: Bool) -> Bool {
        guard let path = host.keyPath, !path.isEmpty else { return false }
        if let hostReferences {
            return hostReferences.contains {
                $0.alias.utf8.elementsEqual(host.name.utf8) && $0.keyPath.utf8.elementsEqual(path.utf8)
            }
        }
        return matchesConfiguredPath(path, remote: remote)
    }

    func referenceAliases(in hosts: [Host], remote: Bool) -> [String] {
        hostReferences?.map(\.alias) ?? hosts.filter { references($0, remote: remote) }.map(\.name)
    }

    func matchesDraftPath(_ path: String?, original: Host?, remote: Bool) -> Bool {
        guard let path, !path.isEmpty else { return false }
        if matchesConfiguredPath(path, remote: remote) { return true }
        guard let original, original.keyPath?.utf8.elementsEqual(path.utf8) == true else { return false }
        return references(original, remote: remote)
    }

    func matchesConfiguredPath(_ path: String?, remote: Bool) -> Bool {
        guard let path, !path.isEmpty else { return false }
        return remote ? path.utf8.elementsEqual(privatePath.utf8) : matches(path: path)
    }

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

/// A key inventory and its actions belong to one presentation of one service.
struct ManagedKeyServiceContext: Equatable {
    let instance: UUID
    let revision: UUID

    @MainActor init?(_ workspace: Workspace) {
        guard workspace.isPresentedService, workspace.canManageKeys, let revision = workspace.hostRevision
        else { return nil }
        self.instance = workspace.instanceToken
        self.revision = revision
    }

    @MainActor func matches(_ workspace: Workspace) -> Bool {
        Self(workspace) == self
    }
}

struct RememberPassphrase: Encodable, Sendable {
    let passphrase: String
}
