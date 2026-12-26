import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct NativeRecoveryTests {
    private func fixtureDirectory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "a2rec-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func recoveredStreamClearsOnlyTheNetworkFailureAndRetainsUnknownWrites() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace()
        workspace.recovery.begin(directory: root)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        workspace.recovery.capture(.eventStreamDisconnected, status: 503, at: when)
        workspace.recovery.capture(.eventStreamDisconnected, status: 502)
        #expect(workspace.recovery.current[.eventStreamDisconnected]?.date == when)
        workspace.recovery.capture(.writeOutcomeUnknown, status: 0)
        let connected = try Daemon.decode(DaemonEvent.self, from: Data(
            #"{"event_type":"stream_connected","id":"fixture-event"}"#.utf8))
        workspace.accept(connected)

        #expect(workspace.eventStreamOnline)
        #expect(workspace.recovery.current[.eventStreamDisconnected] == nil)
        let pending = try #require(workspace.recovery.latest)
        #expect(pending.kind == .writeOutcomeUnknown)
        #expect(pending.httpStatus == nil)
        #expect(!pending.summary().contains(root.path))
        workspace.recovery.dismiss(pending)
        #expect(workspace.recovery.latest == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "native-recovery.json").path))
    }

    @Test func subsequentStartupRecoversAnUnresolvedHintAndNormalExitRemovesIt() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "native-recovery.json")
        let first = NativeRecovery()
        first.begin(directory: root)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        first.capture(.serviceUnavailable, status: 503, at: Date(timeIntervalSince1970: 1_700_000_100))
        let outstanding = try #require(first.latest)

        let fresh = NativeRecovery()
        fresh.begin(directory: root)
        #expect(fresh.previous[.serviceUnavailable] == outstanding)
        #expect(fresh.current.isEmpty)
        #expect(fresh.latest?.summary().contains("HTTP 503") == true)
        fresh.finish()
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        let afterNormalExit = NativeRecovery()
        afterNormalExit.begin(directory: root)
        #expect(afterNormalExit.latest == nil)
    }

    @Test func aMarkerWriteFailureDoesNotDiscardTheInMemoryDiagnosis() throws {
        let root = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appending(path: "file-not-directory")
        try Data("marker collision".utf8).write(to: blocked)
        let recovery = NativeRecovery()
        recovery.begin(directory: blocked)
        recovery.capture(.snapshotReadFailed, status: 500)
        #expect(recovery.latest?.kind == .snapshotReadFailed)
        #expect(recovery.storageUnavailable)
        #expect(try String(contentsOf: blocked, encoding: .utf8) == "marker collision")
    }
}
