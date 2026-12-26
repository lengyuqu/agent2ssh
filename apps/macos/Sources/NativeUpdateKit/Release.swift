import CryptoKit
import Foundation

public enum UpdateFailure: Error, Sendable {
    case unconfigured, incompatible, invalid, network, destination, installer
}

public struct Release: Codable, Equatable, Sendable {
    public let bundleID: String
    public let version: String
    public let build: Int
    public let channel: String
    public let minimum: String
    public let platform: String
    public let architecture: String

    public init(_ app: URL) throws {
        let plist = app.appending(path: "Contents/Info.plist")
        let values = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
        guard let info = values as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String,
              let version = info["CFBundleShortVersionString"] as? String,
              let number = info["CFBundleVersion"] as? String,
              let build = Int(number), String(build) == number,
              let channel = info["NativeUpdateChannel"] as? String,
              let minimum = info["LSMinimumSystemVersion"] as? String,
              info["CFBundleExecutable"] as? String == "Agent2SSHNative",
              info["CFBundlePackageType"] as? String == "APPL" else { throw UpdateFailure.invalid }
        self.init(bundleID: id, version: version, build: build, channel: channel, minimum: minimum)
        try validate()
    }

    package init(bundleID: String, version: String, build: Int, channel: String = "stable",
                 minimum: String = "14.0", architecture: String = "arm64") {
        self.bundleID = bundleID
        self.version = version
        self.build = build
        self.channel = channel
        self.minimum = minimum
        self.architecture = architecture
        platform = "macOS"
    }

    private func components(_ value: String, count: Int) throws -> [Int] {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == count else { throw UpdateFailure.incompatible }
        return try parts.map {
            guard let n = Int($0), n >= 0, String(n) == $0 else { throw UpdateFailure.incompatible }
            return n
        }
    }

    public func validate() throws {
        guard platform == "macOS", architecture == "arm64", build > 0, channel == "stable",
              bundleID == "org.agent2ssh.native-poc" || isFixture else { throw UpdateFailure.incompatible }
        _ = try components(version, count: 3)
        let os = try components(minimum, count: 2)
        guard os[0] >= 14, ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: os[0], minorVersion: os[1], patchVersion: 0)
        ) else { throw UpdateFailure.incompatible }
    }

    package var isFixture: Bool { bundleID.hasPrefix("org.agent2ssh.native-poc.fixture.") }

    public func newer(than installed: Release) throws -> Bool {
        try validate()
        guard bundleID == installed.bundleID, channel == installed.channel,
              !((try components(version, count: 3)).lexicographicallyPrecedes(
                  try components(installed.version, count: 3))) else { throw UpdateFailure.incompatible }
        return build > installed.build
    }
}

public struct Feed: Equatable, Sendable {
    public let url: URL
    public let key: Data

    public init(_ app: URL, release: Release) throws {
        let plist = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        guard let source = info?["NativeUpdateFeed"] as? String,
              let publicKey = info?["NativeUpdatePublicKey"] as? String else {
            throw UpdateFailure.unconfigured
        }
        try self.init(source: source, publicKey: publicKey, release: release)
    }

    public init(source: String, publicKey: String, release: Release) throws {
        guard let key = Data(base64Encoded: publicKey), key.count == 32, key.contains(where: { $0 != 0 }),
              let parts = URLComponents(string: source), let url = parts.url, let host = url.host?.lowercased(),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              url.lastPathComponent == "native-update.json"
        else { throw UpdateFailure.unconfigured }
        if release.isFixture {
            guard url.scheme == "http", host == "127.0.0.1", url.port != nil else {
                throw UpdateFailure.unconfigured
            }
        } else {
            let reserved = ["example.com", "example.org", "example.net", "example", "invalid", "localhost", "local", "test"]
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard url.scheme == "https", labels.count >= 2,
                  labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-"
                      && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 } }),
                  labels.last?.utf8.contains(where: { (97...122).contains($0) }) == true,
                  !reserved.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
                  !host.contains("placeholder"), !host.contains("your-domain")
            else { throw UpdateFailure.unconfigured }
        }
        self.url = url
        self.key = key
    }

    public func archiveURL(_ manifest: Manifest) -> URL {
        url.deletingLastPathComponent().appending(path: manifest.filename)
    }
}

public struct Manifest: Codable, Sendable {
    public let release: Release
    public let notes: String
    public let size: Int64
    public let sha256: String
    public var filename: String { "Agent2SSH-Native-arm64-\(release.build).zip" }

    public init(release: Release, notes: String, archive: URL) throws {
        self.release = release
        self.notes = notes
        size = try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? Int64 ?? 0
        sha256 = try Self.digest(archive)
        try validate()
    }

    private static func digest(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func validate() throws {
        guard size > 0, size <= 512 * 1024 * 1024, sha256.utf8.count == 64,
              !notes.isEmpty, notes.utf8.count <= 32_768 else { throw UpdateFailure.invalid }
    }

    public func verify(_ file: URL) throws {
        guard try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64 == size,
              try Self.digest(file) == sha256 else { throw UpdateFailure.invalid }
    }

    private struct Envelope: Codable {
        let payload: Data
        let signature: Data
    }

    public func sign(_ key: Curve25519.Signing.PrivateKey) throws -> Data {
        let bytes = try JSONEncoder().encode(self)
        return try JSONEncoder().encode(Envelope(payload: bytes, signature: key.signature(for: bytes)))
    }

    public static func verify(_ bytes: Data, key: Data) throws -> Manifest {
        let decoder = JSONDecoder()
        guard bytes.count <= 256 * 1024,
              let envelope = try? decoder.decode(Envelope.self, from: bytes),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              publicKey.isValidSignature(envelope.signature, for: envelope.payload),
              let manifest = try? decoder.decode(Manifest.self, from: envelope.payload)
        else { throw UpdateFailure.invalid }
        try manifest.validate()
        return manifest
    }
}
