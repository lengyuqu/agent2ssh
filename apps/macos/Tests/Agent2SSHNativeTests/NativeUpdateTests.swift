import CryptoKit
import Foundation
import Testing
@testable import Agent2SSHNative
@testable import NativeUpdateKit

@MainActor
struct NativeUpdateTests {
    private let id = "org.agent2ssh.native-poc"
    private var current: Release { Release(bundleID: id, version: "0.6.0", build: 9) }

    @Test func numericBuildAndStableVersion() throws {
        #expect(try Release(bundleID: id, version: "0.6.0", build: 10).newer(than: current))
        #expect(try Release(bundleID: id, version: "0.10.0", build: 11).newer(than: current))
        #expect(try !current.newer(than: current))
        #expect(try !Release(bundleID: id, version: "0.6.0", build: 8).newer(than: current))
    }

    @Test func incompatibleReleases() {
        let candidates = [
            Release(bundleID: id, version: "0.5.9", build: 10),
            Release(bundleID: id, version: "0.7.0-beta.1", build: 10),
            Release(bundleID: id, version: "0.7.0", build: 10, channel: "beta"),
            Release(bundleID: id, version: "0.7.0", build: 10, minimum: "999.0"),
            Release(bundleID: id, version: "0.7.0", build: 10, architecture: "x86_64"),
            Release(bundleID: id + ".fixture.test", version: "0.7.0", build: 10),
            Release(bundleID: id, version: "0.7.0", build: 0)
        ]
        for candidate in candidates {
            #expect(throws: UpdateFailure.incompatible) { try candidate.newer(than: current) }
        }
    }

    @Test func signedMetadataAndArchive() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("archive".utf8).write(to: file)
        let key = Curve25519.Signing.PrivateKey()
        let manifest = try Manifest(release: current, notes: "Release notes", archive: file)
        let signed = try manifest.sign(key)
        let verified = try Manifest.verify(signed, key: key.publicKey.rawRepresentation)
        try verified.verify(file)
        #expect(verified.notes == "Release notes")
        #expect(throws: UpdateFailure.invalid) {
            try Manifest.verify(signed, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        }
        try Data("corrupt".utf8).write(to: file)
        #expect(throws: UpdateFailure.invalid) { try verified.verify(file) }
        try Data("archive+".utf8).write(to: file)
        #expect(throws: UpdateFailure.invalid) { try verified.verify(file) }
    }

    @Test func configurationAndStartupPreference() async throws {
        let app = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var values = ["CFBundleIdentifier": id, "CFBundleVersion": "9",
                      "CFBundleShortVersionString": "0.6.0", "CFBundlePackageType": "APPL",
                      "CFBundleExecutable": "Agent2SSHNative", "NativeUpdateChannel": "stable",
                      "LSMinimumSystemVersion": "14.0"]
        let plist = contents.appending(path: "Info.plist")
        for source in ["", "https://example.com/native-update.json", "http://127.0.0.1:1/native-update.json"] {
            values["NativeUpdateFeed"] = source
            values["NativeUpdatePublicKey"] = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: plist)
            #expect(throws: UpdateFailure.unconfigured) { try Feed(app, release: current) }
        }
        let first = NativeUpdater(app: app, defaults: defaults)
        first.start()
        #expect(first.state == .idle)
        first.automatic = true
        let next = NativeUpdater(app: app, defaults: defaults)
        next.start()
        next.start()
        next.check()
        #expect(next.state == .checking)
        await next.work?.value
        #expect(next.state == .failed(.unconfigured))
        next.check()
        next.cancel()
        await next.work?.value
        #expect(next.state == .cancelled)
    }

    @Test func exchangeFailureKeepsOldApp() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appending(path: "old.app")
        let new = folder.appending(path: "new.app")
        try Data("old".utf8).write(to: old)
        #expect(throws: UpdateFailure.destination) { try Application.exchange(old, new) }
        #expect(try Data(contentsOf: old) == Data("old".utf8))
        try Data("new".utf8).write(to: new)
        try Application.exchange(old, new)
        #expect(try Data(contentsOf: old) == Data("new".utf8))
        try Application.exchange(old, new)
        #expect(try Data(contentsOf: old) == Data("old".utf8))
    }

    @Test func writablePrivateTemporaryDirectory() throws {
        let parent = URL(fileURLWithPath: "/private/tmp")
            .appending(path: UUID().uuidString)
        let app = parent.appending(path: "Fixture.app")
        let symlink = parent.appending(path: "Alias.app")
        let files = FileManager.default
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        try Application.destination(app)
        try files.createSymbolicLink(at: symlink, withDestinationURL: app)
        #expect(throws: UpdateFailure.destination) { try Application.destination(symlink) }
    }
}
