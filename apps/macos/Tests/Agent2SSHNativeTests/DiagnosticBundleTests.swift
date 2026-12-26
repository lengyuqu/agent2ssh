import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct DiagnosticBundleTests {
    private func fixtureDirectory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "a2diag-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func runtime(available: Bool = true, revision: UUID = UUID()) -> DiagnosticBundle.Runtime {
        .init(appVersion: "0.6.0", appBuild: "12", os: ProcessInfo.processInfo.operatingSystemVersion,
              daemonVersion: "0.6.0", daemonPID: 4523, revision: revision, loopbackPort: 7882,
              healthVerified: available, streamOnline: true, hostCount: 2, pendingApprovals: 1,
              recovery: nil)
    }

    @Test func malformedDaemonAddressDoesNotSwitchTheDiagnosticProfile() async throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try "isolated diagnostic profile".write(to: root.appending(path: "app.log"),
                                                 atomically: true, encoding: .utf8)
        let log = DiagnosticsLog(environment: [
            "AGENT2SSH_CONFIG_DIR": root.path,
            "AGENT2SSH_DAEMON_ADDR": "invalid address",
        ])
        #expect(log.directory.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
        await log.loadLog()
        #expect(log.logTail == "isolated diagnostic profile")
    }

    @Test func bundleProjectsLogMetadataWithoutSensitiveOrUserSuppliedText() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        {"ts":"2026-12-26T09:11:09Z","level":"warn","component":"daemon","message":"sample-secret-command","fields":{"token":"sample-secret-token","authorization":"Bearer sample-private-bearer"}}
        {"ts":"2026-12-26T09:11:10Z","level":"sample-secret-level","component":"sample-secret-component","message":"sample-hidden-terminal"}
        """.write(to: root.appending(path: "app.log"), atomically: true, encoding: .utf8)
        try """
        sample-unsigned-terminal-output
        2026-12-26T09:11:13.740Z ERROR gateway sample-private-session
        """.write(to: root.appending(path: "daemon.log"), atomically: true, encoding: .utf8)
        try """
        {"ts":"2026-12-26T09:11:11Z","command":"sample-command-body","original_command":"sample-unredacted-command","duration_ms":25,"exit_code":0,"decision":"approved","risk_level":"high","action":"exec","outcome":"success","host":"sample-private-host","reason":"sample-private-reason"}
        """.write(to: root.appending(path: "audit.jsonl"), atomically: true, encoding: .utf8)
        try #"{"password":"sample-private-config"}"#.write(
            to: root.appending(path: "hosts.json"), atomically: true, encoding: .utf8)
        try "sample-private-token-file".write(
            to: root.appending(path: "daemon.token"), atomically: true, encoding: .utf8)

        let revision = UUID()
        let bundle = DiagnosticBundle.collect(directory: root, runtime: runtime(revision: revision))
        let bytes = try bundle.data()
        let serialized = String(decoding: bytes, as: UTF8.self)
        #expect(!serialized.contains("sample-"))
        #expect(!serialized.contains(root.path))
        #expect(!serialized.contains("daemon.token"))
        #expect(serialized.contains(revision.uuidString))
        #expect(serialized.contains("captured_at"))
        #expect(bundle.files.map(\.file) == DiagnosticBundle.File.allCases)

        let app = try #require(bundle.files.first { $0.file == .app })
        #expect(app.events.count == 2)
        #expect(app.events.first?.level == "warn")
        #expect(app.events.first?.component == "daemon")
        #expect(app.events.last?.component == nil)
        let daemon = try #require(bundle.files.first { $0.file == .daemon })
        #expect(daemon.events.first?.level == "error")
        #expect(daemon.unrecognizedLines == 1)
        let audit = try #require(bundle.files.first { $0.file == .audit })
        #expect(audit.events.first?.action == "exec")
        #expect(audit.events.first?.result == "success")
        #expect(audit.events.first?.exitCode == 0)
        #expect(audit.events.first?.durationMs == 25)
        let settings = try #require(bundle.files.first { $0.file == .hosts })
        #expect(settings.bytes != nil && settings.events.isEmpty)
    }

    @Test func offlineMissingUnreadableAndOversizedInputsAreExplicit() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let line = #"{"ts":"2026-12-26T09:11:09Z","level":"info","component":"daemon","message":"fixture"}"# + "\n"
        let oversized = String(repeating: "X", count: DiagnosticTail.maxBytes + 2000).appending("\n")
            + String(repeating: line, count: DiagnosticTail.maxLines + 10)
        try oversized.write(to: root.appending(path: "app.log"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: root.appending(path: "daemon.log"),
                                                withIntermediateDirectories: false)
        let other = root.appending(path: "external.txt")
        try line.write(to: other, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "audit.jsonl"), withDestinationURL: other)

        let bundle = DiagnosticBundle.collect(directory: root, runtime: runtime(available: false))
        #expect(!bundle.runtime.healthVerified && !bundle.runtime.streamOnline)
        #expect(bundle.runtime.daemonPID == nil && bundle.runtime.clientDaemonRevision == nil)
        #expect(bundle.runtime.hostCount == nil && bundle.runtime.pendingApprovals == nil)
        let log = try #require(bundle.files.first { $0.file == .app })
        #expect(log.bytes == oversized.utf8.count)
        #expect(log.truncated && log.events.count == DiagnosticTail.maxLines)
        #expect(bundle.files.first { $0.file == .daemon }?.status == .unavailable)
        #expect(bundle.files.first { $0.file == .audit }?.status == .unavailable)
        #expect(bundle.files.first { $0.file == .hosts }?.status == .missing)
    }

    @Test func cancelWritesNothingAndFailedExportRetainsTheSameSnapshotForRetry() async throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let controller = DiagnosticBundleController()
        await controller.capture(runtime: runtime(), directory: root)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        await controller.save(to: nil) { _, _ in Issue.record("Canceled save invoked the writer") }
        let requested = root.appending(path: "bundle.json")
        controller.cancel()
        await controller.save(to: requested) { _, _ in Issue.record("Canceled preview invoked the writer") }
        #expect(!FileManager.default.fileExists(atPath: requested.path))

        await controller.capture(runtime: runtime(), directory: root)
        let captured = try #require(controller.preview?.capturedAt)
        await controller.save(to: requested) { _, _ in throw CocoaError(.fileWriteNoPermission) }
        #expect(controller.failed)
        #expect(controller.preview?.capturedAt == captured)
        #expect(!FileManager.default.fileExists(atPath: requested.path))

        await controller.save(to: requested)
        #expect(!controller.failed)
        #expect(controller.preview == nil)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: requested)) as? [String: Any])
        #expect(json["schema_version"] as? Int == 1)
        #expect(json["captured_at"] as? String == APITime.string(captured))
    }
}
