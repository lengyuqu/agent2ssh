import CryptoKit
import Darwin
import Foundation
import NativeUpdateKit

private func signingKey(_ path: String) throws -> Curve25519.Signing.PrivateKey {
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw UpdateFailure.invalid }
    defer { close(descriptor) }
    var details = stat()
    guard fstat(descriptor, &details) == 0, details.st_mode & S_IFMT == S_IFREG,
          details.st_size == 32, details.st_uid == geteuid(), details.st_mode & 0o077 == 0,
          let bytes = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).read(upToCount: 33),
          bytes.count == 32 else { throw UpdateFailure.invalid }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: bytes)
}

private func validate(_ app: URL, requireNotarization: Bool) throws -> (Release, Feed, String?) {
    let release = try Release(app)
    let feed = try Feed(app, release: release)
    let team = try Application.validate(app, expected: release, feed: feed,
                                        requireNotarization: requireNotarization)
    if requireNotarization && !release.isFixture {
        for (path, arguments) in [
            ("/usr/bin/xcrun", ["stapler", "validate", app.path]),
            ("/usr/bin/syspolicy_check", ["distribution", app.path])
        ] {
            let command = Process()
            command.executableURL = URL(fileURLWithPath: path)
            command.arguments = arguments
            try command.run()
            command.waitUntilExit()
            guard command.terminationReason == .exit, command.terminationStatus == 0 else {
                throw UpdateFailure.invalid
            }
        }
    }
    return (release, feed, team)
}

private func withArchive(_ path: String, operation: (URL, URL) throws -> Void) throws {
    let archive = URL(fileURLWithPath: path)
    let files = FileManager.default
    let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false,
                              attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: directory) }
    let app = try Application.unpack(archive, into: directory)
    try operation(archive, app)
}

private func main(_ args: [String]) throws {
    switch args.dropFirst().first {
    case "restore" where args.count == 4:
        // Use only with both GUIs closed. Validate both sides before reversing the exchange.
        let app = URL(fileURLWithPath: args[2])
        let previous = URL(fileURLWithPath: args[3])
        let (installed, feed, team) = try validate(app, requireNotarization: true)
        let (backup, previousFeed, backupTeam) = try validate(previous, requireNotarization: true)
        guard try installed.newer(than: backup), feed == previousFeed, team == backupTeam else {
            throw UpdateFailure.invalid
        }
        try Application.destination(app)
        try Application.exchange(app, previous)
        print("Restored \(backup.version) (\(backup.build))")
    case "key" where args.count == 3:
        let key = Curve25519.Signing.PrivateKey()
        let descriptor = open(args[2], O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard descriptor >= 0 else { throw UpdateFailure.destination }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: key.rawRepresentation)
        try handle.synchronize()
        try handle.close()
        print(key.publicKey.rawRepresentation.base64EncodedString())
    case "match-key" where args.count == 4:
        guard let expected = Data(base64Encoded: args[3]),
              try signingKey(args[2]).publicKey.rawRepresentation == expected else { throw UpdateFailure.invalid }
    case "validate" where args.count == 3:
        _ = try validate(URL(fileURLWithPath: args[2]), requireNotarization: true)
    case "validate-signed" where args.count == 4:
        let (release, _, team) = try validate(URL(fileURLWithPath: args[2]), requireNotarization: false)
        guard !release.isFixture, team == args[3] else { throw UpdateFailure.invalid }
    case "sign" where args.count == 6:
        try withArchive(args[2]) { archive, app in
            let (release, feed, _) = try validate(app, requireNotarization: true)
            let key = try signingKey(args[3])
            let notes = try String(contentsOfFile: args[4], encoding: .utf8)
            let manifest = try Manifest(release: release, notes: notes, archive: archive)
            guard key.publicKey.rawRepresentation == feed.key, archive.lastPathComponent == manifest.filename
            else { throw UpdateFailure.invalid }
            try manifest.sign(key).write(to: URL(fileURLWithPath: args[5]), options: .atomic)
            print("\(release.bundleID) \(release.version) (\(release.build)) \(manifest.size) \(manifest.sha256)")
        }
    case "verify" where args.count == 4:
        try withArchive(args[2]) { archive, app in
            let (release, feed, _) = try validate(app, requireNotarization: true)
            let data = try Data(contentsOf: URL(fileURLWithPath: args[3]))
            let manifest = try Manifest.verify(data, key: feed.key)
            guard release == manifest.release, archive.lastPathComponent == manifest.filename else {
                throw UpdateFailure.invalid
            }
            try manifest.verify(archive)
            print("Verified \(release.version) (\(release.build)) \(manifest.sha256)")
        }
    default:
        print("""
        NativeUpdateFeed key <new-private-file> | match-key <private-file> <public-key>
        NativeUpdateFeed validate <app> | validate-signed <app> <team>
        NativeUpdateFeed sign <zip> <private-file> <notes-file> <output-json> | verify <zip> <json>
        NativeUpdateFeed restore <app> <backup>
        """)
        exit(2)
    }
}

do {
    try main(CommandLine.arguments)
} catch {
    let reason = (error as? UpdateFailure).map { String(describing: $0) } ?? "I/O failed"
    FileHandle.standardError.write(Data("NativeUpdateFeed: \(reason)\n".utf8))
    exit(1)
}
