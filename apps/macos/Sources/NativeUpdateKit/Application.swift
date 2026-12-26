import Foundation
import Security
import Darwin

public enum Application {
    public static let name = "Agent2SSH Native.app"
    public static let executable = "Contents/MacOS/Agent2SSHNative"
    public static let installer = "Contents/Helpers/NativeInstaller"
    public static let binaries = [executable, installer, "Contents/Helpers/agent2ssh",
                                  "Contents/Helpers/agent2ssh-daemon", "Contents/Helpers/agent2ssh-mcp"]

    private static func team(_ url: URL, requiresDeveloperID: Bool,
                             requiresNotarization: Bool = false) throws -> String? {
        var requirement: SecRequirement?
        if requiresDeveloperID {
            // Apple TN3127: Developer ID CA extension and Developer ID Application leaf,
            // distinct from an Apple Development certificate or Developer ID Installer.
            var expression = """
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists
            and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
            """
            if requiresNotarization { expression += " and notarized" }
            guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
                  requirement != nil else { throw UpdateFailure.invalid }
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode),
                                         requirement) == errSecSuccess else { throw UpdateFailure.invalid }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                           &info) == errSecSuccess else { throw UpdateFailure.invalid }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    public static func validate(_ app: URL, expected: Release, feed: Feed,
                                requireNotarization: Bool = true) throws -> String? {
        let resources = app.appending(path: "Contents/Resources")
        let bundle = resources.appending(path: "Agent2SSHNative_Agent2SSHNative.bundle")
        let files = FileManager.default
        guard try Release(app) == expected, try Feed(app, release: expected) == feed,
              files.fileExists(atPath: resources.appending(path: "icon.icns").path),
              files.fileExists(atPath: resources.appending(path: "LICENSE-Ghostty.txt").path),
              ["Contents/Resources", "", "Contents/Resources/Resources", "Resources"].contains(where: { root in
                  ["en", "zh-Hans"].allSatisfy { language in
                      files.fileExists(atPath: bundle.appending(path: root)
                          .appending(path: "\(language).lproj/Localizable.strings").path)
                  }
              }) else { throw UpdateFailure.invalid }
        let identity = try team(app, requiresDeveloperID: !expected.isFixture,
                                requiresNotarization: requireNotarization)
        guard expected.isFixture || identity != nil else { throw UpdateFailure.invalid }
        for path in binaries {
            let binary = app.appending(path: path)
            let handle = try FileHandle(forReadingFrom: binary)
            defer { try? handle.close() }
            // MH_MAGIC_64, CPU_TYPE_ARM64, little endian. The release gate ships one slice.
            guard files.isExecutableFile(atPath: binary.path),
                  try handle.read(upToCount: 8) == Data([0xcf, 0xfa, 0xed, 0xfe, 12, 0, 0, 1]),
                  try team(binary, requiresDeveloperID: !expected.isFixture) == identity else { throw UpdateFailure.invalid }
        }
        return identity
    }

    public static func destination(_ app: URL) throws {
        let parent = app.deletingLastPathComponent()
        let volume = try parent.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: app.path)
        guard app.pathExtension == "app", attributes[.type] as? FileAttributeType == .typeDirectory,
              volume.volumeIsReadOnly == false,
              FileManager.default.isWritableFile(atPath: parent.path),
              FileManager.default.isWritableFile(atPath: app.path) else { throw UpdateFailure.destination }
    }

    public static func exchange(_ current: URL, _ replacement: URL) throws {
        guard renameatx_np(AT_FDCWD, current.path, AT_FDCWD, replacement.path,
                           UInt32(RENAME_SWAP)) == 0 else { throw UpdateFailure.destination }
    }

    public static func unpack(_ zip: URL, into directory: URL) throws -> URL {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        task.arguments = ["-x", "-k", zip.path, directory.path]
        try task.run()
        task.waitUntilExit()
        let app = directory.appending(path: name)
        guard task.terminationStatus == 0,
              try FileManager.default.contentsOfDirectory(atPath: directory.path) == [name],
              try FileManager.default.attributesOfItem(atPath: app.path)[.type] as? FileAttributeType
                == .typeDirectory else { throw UpdateFailure.invalid }
        return app
    }
}
