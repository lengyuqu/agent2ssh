import Foundation

// The API redacts password and passphrase. The read model never accepts them.
struct Host: Codable, Identifiable, Equatable, Sendable {
    var name: String
    var host: String
    var user: String?
    var port: Int?
    var keyPath: String?
    var jumpHost: String?
    var proxyId: String?
    var riskOverride: String?
    var tags: [String]?
    var group: String?
    var env: String?
    var role: String?
    var owner: String?
    var initCommand: String?
    var aiAllowed: Bool?

    var id: String { name }

    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || ([name, address, env, role, owner, group].compactMap { $0 } + (tags ?? [])).contains {
            $0.localizedCaseInsensitiveContains(query)
        }
    }

    var address: String {
        let address = host.contains(":") ? "[\(host)]" : host
        return (user.map { "\($0)@" } ?? "") + "\(address):\(port ?? 22)"
    }

    /// Aliases the daemon's router already owns. `DELETE /hosts/<name>` never
    /// reaches a host handler for these — it is answered by the route that owns
    /// the path, so the client must not address them at all.
    ///
    /// `import-netcatty` was the one this guard used to miss: `/hosts/import`
    /// and `/hosts/import-netcatty` are separate POST routes, and a DELETE to
    /// either answers 405. Listing only `import` left the second one looking
    /// deletable, which is why the earlier acceptance run passed: its probe
    /// tested `import` alone.
    static let reservedAliases: Set<String> = ["import", "import-netcatty"]

    var canDeleteOverHTTP: Bool { !Self.reservedAliases.contains(name) && canUsePath }
    var canUsePath: Bool { name != "." && name != ".." }

    func changesConnection(from original: Host) -> Bool {
        name != original.name || host != original.host || port != original.port || user != original.user
            || keyPath != original.keyPath || jumpHost != original.jumpHost || proxyId != original.proxyId
    }
}

struct HostGroup: Codable, Identifiable, Sendable {
    var id: String
    var name: String
    var color: String
    var sortOrder: Int
}

struct HostProxy: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var protocolName: String
    var host: String
    var port: Int
    var username: String?

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username
        case protocolName = "protocol"
    }
}

struct ProxyWrite: Encodable, Sendable {
    let profile: HostProxy
    let password: String?

    private enum CodingKeys: String, CodingKey { case password }

    func encode(to encoder: any Encoder) throws {
        try profile.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(password, forKey: .password)
    }
}

struct HostWrite: Encodable, Sendable {
    enum Intent: String, Encodable, Sendable { case create, update }

    var intent: Intent { expected == nil ? .create : .update }
    var originalName: String? { expected?.name }
    let expected: Host?
    let host: Fields

    init(original: Host?, profile: Host, password: String?, passphrase: String?) {
        expected = original
        host = Fields(profile: profile, password: password, passphrase: passphrase)
    }

    enum CodingKeys: String, CodingKey { case intent, originalName, expected, host }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(intent, forKey: .intent)
        try values.encodeIfPresent(originalName, forKey: .originalName)
        try values.encodeIfPresent(expected, forKey: .expected)
        try values.encode(host, forKey: .host)
    }

    struct Fields: Encodable, Sendable {
        let profile: Host
        let password: String?
        let passphrase: String?

        enum CodingKeys: String, CodingKey { case password, passphrase }

        func encode(to encoder: any Encoder) throws {
            try profile.encode(to: encoder)
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encodeIfPresent(password, forKey: .password)
            try values.encodeIfPresent(passphrase, forKey: .passphrase)
        }
    }
}

struct ConfirmedHostRemoval: Encodable, Sendable {
    let expected: Host
    let expectedInstance: String
}

struct HostImport: Encodable, Sendable {
    let path: String
}

struct HostFingerprint: Decodable, Equatable, Sendable {
    let host: String
    let address: String
    let hostKeyAlgorithm: String
    let fingerprintSha256: String
    let trusted: Bool
    let expectedHostKeyAlgorithm: String?
    let expectedFingerprintSha256: String?
}

struct HostTrust: Encodable, Sendable {
    let fingerprint: HostFingerprint

    enum CodingKeys: String, CodingKey {
        case address, hostKeyAlgorithm, fingerprintSha256, expectedFingerprintSha256
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(fingerprint.address, forKey: .address)
        try fields.encode(fingerprint.hostKeyAlgorithm, forKey: .hostKeyAlgorithm)
        try fields.encode(fingerprint.fingerprintSha256, forKey: .fingerprintSha256)
        try fields.encode(fingerprint.expectedFingerprintSha256, forKey: .expectedFingerprintSha256)
    }
}
