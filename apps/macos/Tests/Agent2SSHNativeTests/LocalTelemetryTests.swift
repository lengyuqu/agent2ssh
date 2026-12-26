import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct LocalTelemetryTests {
    private func profile() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "a2m4tele-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func optInPersistsAndOptOutStopsAllFurtherNativeRecords() throws {
        let directory = try profile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalTelemetryStore(directory: directory)
        #expect(!store.enabled())
        try store.record(.runStarted)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        try store.setEnabled(true)
        let reopened = LocalTelemetryStore(directory: directory)
        #expect(reopened.enabled())
        try reopened.record(.runStarted)
        try reopened.record(.recoverable, issue: .eventStreamDisconnected)
        #expect(reopened.statistics().counts.map(\.count) == [1, 1])
        let before = try Data(contentsOf: store.log)
        try reopened.setEnabled(false)
        try store.record(.normalExit)
        #expect(try Data(contentsOf: store.log) == before)
        #expect(!reopened.enabled())
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "telemetry.toml").path))
    }

    @Test func explicitNativeChoiceLeavesTheLegacyTauriSettingAndUnknownFieldsIntact() throws {
        let directory = try profile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = directory.appending(path: "telemetry.toml")
        let old = Data("enabled = true # from Tauri\nunknown = 17\n[kept]\nname = 'fixture'\n".utf8)
        try old.write(to: legacy)
        let store = LocalTelemetryStore(directory: directory)
        #expect(store.enabled())
        try store.setEnabled(false)
        #expect(!store.enabled())
        #expect(try Data(contentsOf: legacy) == old)
        try store.record(.runStarted)
        #expect(!FileManager.default.fileExists(atPath: store.log.path))
        try store.setEnabled(true)
        #expect(try Data(contentsOf: legacy) == old)
        #expect(store.enabled())
    }

    @Test func rotationIsBoundedAndHistoricRawDetailsAreNeverExported() throws {
        let directory = try profile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalTelemetryStore(directory: directory, byteLimit: 192)
        try store.setEnabled(true)
        for _ in 0..<12 { try store.record(.runStarted) }
        let size = try Data(contentsOf: store.log).count
        #expect(size <= 192)
        #expect(store.statistics().counts.first?.count ?? 0 < 12)

        try Data("""
        {"ts":"2026-12-26T09:11:09Z","kind":"crash","data":{"component":"daemon","message":"sensitive-fixture-plaintext"}}
        broken
        """.utf8).write(to: store.log)
        let stats = store.statistics()
        #expect(stats.unrecognized == 1)
        #expect(stats.counts.first?.kind == .rustPanic)
        #expect(!String(decoding: try JSONEncoder().encode(stats), as: UTF8.self).contains("sensitive-fixture"))
        try store.clear()
        #expect(store.enabled())
        #expect(store.statistics().bytes == 0)
    }

    @Test func invalidSettingsFailClosedAndClearFailureIsVisible() async throws {
        let directory = try profile()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = LocalTelemetryStore(directory: directory)
        try Data("enabled = definitely\n".utf8).write(to: directory.appending(path: "native-telemetry.toml"))
        #expect(!store.enabled())
        try FileManager.default.createDirectory(at: store.log, withIntermediateDirectories: false)
        let model = LocalTelemetry()
        model.bind(directory: directory)
        await model.clear()
        #expect(model.error != nil)
        #expect(model.summary?.unavailable == true)
        #expect(FileManager.default.fileExists(atPath: store.log.path))
    }
}
