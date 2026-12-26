import CryptoKit
import Foundation
import NativeUpdateKit

// Offline release tool. Only NativeInstaller is copied into the app.
let args = CommandLine.arguments
let files = FileManager.default
switch args.dropFirst().first {
case "restore" where args.count == 4:
    // Use only with both GUIs closed. The archived copy is the other side
    // of the original exchange, so a second exchange is reversible.
    let app = URL(fileURLWithPath: args[2])
    let previous = URL(fileURLWithPath: args[3])
    let installed = try Release(app)
    let backup = try Release(previous)
    let feed = try Feed(app, release: installed)
    guard try installed.newer(than: backup),
          try Application.validate(app, expected: installed, feed: feed)
            == Application.validate(previous, expected: backup, feed: feed)
    else { throw UpdateFailure.invalid }
    try Application.destination(app)
    try Application.exchange(app, previous)
    print("Restored \(backup.version) (\(backup.build))")
case "key" where args.count == 3:
    let key = Curve25519.Signing.PrivateKey()
    let path = args[2]
    let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
    guard fd >= 0 else { throw UpdateFailure.destination }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: key.rawRepresentation)
    try handle.close()
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "validate" where args.count == 3:
    let app = URL(fileURLWithPath: args[2])
    let release = try Release(app)
    let feed = try Feed(app, release: release)
    _ = try Application.validate(app, expected: release, feed: feed)
case "sign" where args.count == 6:
    let archive = URL(fileURLWithPath: args[2])
    let directory = files.temporaryDirectory.appending(path: UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false,
                              attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: directory) }
    let app = try Application.unpack(archive, into: directory)
    let release = try Release(app)
    let feed = try Feed(app, release: release)
    _ = try Application.validate(app, expected: release, feed: feed)
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: URL(fileURLWithPath: args[3])))
    let notes = try String(contentsOfFile: args[4], encoding: .utf8)
    let manifest = try Manifest(release: release, notes: notes, archive: archive)
    guard key.publicKey.rawRepresentation == feed.key, archive.lastPathComponent == manifest.filename
    else { throw UpdateFailure.invalid }
    try manifest.sign(key).write(to: URL(fileURLWithPath: args[5]), options: .atomic)
    print("\(release.bundleID) \(release.version) (\(release.build)) \(manifest.size) \(manifest.sha256)")
default:
    print("NativeUpdateFeed key <new-private-file> | validate <app> | sign <zip> <private-file> <notes-file> <output-json> | restore <app> <backup>")
    exit(2)
}
