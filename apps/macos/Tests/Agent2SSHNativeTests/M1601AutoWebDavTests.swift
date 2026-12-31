import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
private final class M1601Clock {
    private struct Alarm {
        let delay: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var alarms: [UUID: Alarm] = [:]
    private(set) var scheduled: [Duration] = []

    func sleep(_ delay: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                scheduled.append(delay)
                alarms[id] = Alarm(delay: delay, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in
                self.alarms.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
            }
        }
    }

    func has(_ delay: Duration) -> Bool {
        alarms.values.contains { $0.delay == delay }
    }

    func fire(_ delay: Duration) {
        for id in alarms.keys.filter({ alarms[$0]?.delay == delay }) {
            alarms.removeValue(forKey: id)?.continuation.resume()
        }
    }
}

@MainActor
private final class M1601WebDav: WebDavService {
    var url = "https://dav.example"
    var account = "backup-account"
    var path = "backup/config.enc"
    var error: (any Error)?
    var uploadSuccess: Bool? = true
    var mayRun = true
    var holdNextUpload = false
    var uploadContinuation: CheckedContinuation<Void, Never>?
    private(set) var syncCount = 0
    private(set) var pushes: [DesktopWebDavTarget] = []

    func config() async throws -> DesktopWebDavConfigView {
        DesktopWebDavConfigView(enabled: true, configured: true, url: url, username: account, remotePath: path,
                                passwordConfigured: true, syncPasswordConfigured: true, status: status())
    }

    func update(_ request: DesktopWebDavUpdateRequest) async throws -> DesktopWebDavConfigView {
        if let path = request.remotePath { self.path = path }
        return try await config()
    }

    func test() async throws -> DesktopWebDavStatus { status() }

    func syncContext(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        syncCount += 1
        return try await push(expected: expected)
    }

    func push(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        pushes.append(expected)
        if holdNextUpload {
            holdNextUpload = false
            await withCheckedContinuation { uploadContinuation = $0 }
            uploadContinuation = nil
        }
        if let error { throw error }
        return status(success: uploadSuccess)
    }

    func pull() async throws -> DesktopWebDavPullResult {
        throw CancellationError()
    }

    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult {
        throw CancellationError()
    }

    private func status(success: Bool? = nil) -> DesktopWebDavStatus {
        .init(configured: true, enabled: true, lastAction: nil, lastSuccess: success,
              lastMessage: nil, lastSyncAt: nil, lastUploadedBytes: nil, lastRemotePath: nil,
              portableDigest: nil, syncState: "unknown", syncSummary: "")
    }
}

@MainActor
private struct M1601Fixture {
    static let capabilities: Set<String> = ["webdav.sync", "webdav.expected_target"]
    let clock = M1601Clock()
    let webdav = M1601WebDav()
    let store: WebDavStore
    let defaults: UserDefaults
    let suite: String
    let revision = UUID()

    init() throws {
        suite = "agent2ssh.m1601.\(UUID())"
        defaults = try #require(UserDefaults(suiteName: suite))
        store = WebDavStore(autoBackupDefaults: defaults, sleep: clock.sleep)
    }

    func bind(directory: String? = "/tmp/m1601-profile", capabilities: Set<String> = Self.capabilities) async {
        store.bind(webdav, revision: revision, capabilities: capabilities, autoBackupDirectory: directory,
                   canUseLocalBinding: { [weak webdav] in webdav?.mayRun == true })
        await store.loadIfNeeded()
    }

    func cleanUp() {
        webdav.uploadContinuation?.resume()
        webdav.uploadContinuation = nil
        store.reset()
        defaults.removePersistentDomain(forName: suite)
    }

    func enable() async throws {
        store.setAutoBackupEnabled(true)
        try #require(store.pendingConfirmation?.kind == .enableAutoBackup)
        let confirmed = await store.confirmPending()
        try #require(confirmed)
    }

    func debounce() async throws {
        try await Self.waitFor { clock.has(.seconds(2)) }
        clock.fire(.seconds(2))
    }

    static func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition())
    }
}

@Suite @MainActor
struct M1601AutoWebDavTests {
    @Test func consentIsIndependentAndScopedToTheLocalConfigurationDirectory() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        #expect(!f.store.autoBackupEnabled)
        f.store.noteAutoBackupChange()
        #expect(f.webdav.pushes.isEmpty)
        f.store.setAutoBackupEnabled(true)
        let plan = try #require(f.store.pendingConfirmation)
        #expect(plan.message.contains(f.webdav.url))
        #expect(plan.message.contains(f.webdav.account))
        #expect(plan.message.contains(f.webdav.path))
        #expect(!f.store.autoBackupEnabled)
        f.store.cancelConfirmation()
        try await f.enable()
        #expect(f.store.autoBackupEnabled)
        #expect(f.webdav.pushes.isEmpty)
        let value = try #require(f.defaults.persistentDomain(forName: f.suite))
        let record = try #require(value.values.first as? Data)
        let text = String(decoding: record, as: UTF8.self)
        for raw in [f.webdav.url, f.webdav.account, f.webdav.path, "/tmp/m1601-profile"] {
            #expect(!text.contains(raw))
        }

        await f.bind(directory: "/tmp/m1601-profile-other")
        #expect(!f.store.autoBackupEnabled)
        await f.bind(directory: "/tmp/m1601-profile")
        #expect(f.store.autoBackupEnabled)
        await f.bind(directory: nil)
        #expect(!f.store.hasLocalAutoBackup)
        #expect(!f.store.autoBackupEnabled)
        await f.bind()
        f.store.setAutoBackupEnabled(false)
        f.store.reset()
        await f.bind()
        #expect(!f.store.autoBackupEnabled)
    }

    @Test func checkRemoteOnEnableAndRebindOnlyWithConsent() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        let capabilities = M1601Fixture.capabilities.union(["webdav.host_context.v1"])
        await f.bind(capabilities: capabilities)
        #expect(f.webdav.syncCount == 0)
        try await f.enable()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.syncCount == 1 && f.store.busy == nil }
        f.store.reset()
        await f.bind(capabilities: capabilities)
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.syncCount == 2 && f.store.busy == nil }
        f.store.noteAutoBackupChange()
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.syncCount == 3 && f.store.busy == nil }
        let target = try #require(f.webdav.pushes.last)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        for sync in [true, nil] {
            let body = DesktopWebDavTargetRequest(expectedTarget: target, syncContext: sync)
            let object = try #require(JSONSerialization.jsonObject(with: encoder.encode(body)) as? [String: Any])
            #expect(object["sync_context"] as? Bool == sync)
            #expect(object["expected_target"] != nil)
        }
    }

    @Test func changesCoalesceAndAnIntervalUsesTheSameNonReentrantPath() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        try await f.enable()
        try await M1601Fixture.waitFor { f.clock.has(.seconds(600)) }

        f.webdav.holdNextUpload = true
        f.store.noteAutoBackupChange()
        f.store.noteAutoBackupChange()
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.uploadContinuation != nil }
        #expect(f.webdav.pushes.count == 1)
        let saved = try await f.webdav.config()
        #expect(f.webdav.pushes.first == DesktopWebDavTarget(saved))
        #expect(f.store.autoBackupState == .running)
        #expect(!f.store.beginPush())

        f.clock.fire(.seconds(600))
        try await M1601Fixture.waitFor { f.clock.scheduled.filter { $0 == .seconds(600) }.count == 2 }
        #expect(f.webdav.pushes.count == 1)
        f.webdav.uploadContinuation?.resume()
        f.webdav.uploadContinuation = nil
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.pushes.count == 2 && f.store.busy == nil }
    }

    @Test func dirtyDraftManualConfirmationAndUnpresentedBindingBlockAutomation() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        try await f.enable()
        f.store.setRemotePath("unsaved")
        f.store.noteAutoBackupChange()
        #expect(f.store.autoBackupState == .draft)
        #expect(!f.store.beginPush())
        #expect(f.webdav.pushes.isEmpty)

        f.store.setRemotePath(f.webdav.path)
        #expect(await f.store.save())
        #expect(f.store.beginPush())
        try await f.debounce()
        #expect(f.webdav.pushes.isEmpty)
        f.store.cancelConfirmation()
        f.webdav.mayRun = false
        f.store.noteAutoBackupChange()
        #expect(f.webdav.pushes.isEmpty)
        f.webdav.mayRun = true
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.pushes.count == 1 }
    }

    @Test func changedTargetsAndOldDaemonsCannotWriteAutomatically() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind(capabilities: ["webdav.sync"])
        #expect(!f.store.canToggleAutoBackup)
        #expect(f.store.autoBackupState == .unsupported)
        f.store.noteAutoBackupChange()
        #expect(f.webdav.pushes.isEmpty)
        await f.bind()
        try await f.enable()
        f.webdav.path = "changed-after-confirmation"
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.store.autoBackupState == .targetChanged }
        #expect(f.webdav.pushes.isEmpty)
        #expect(!f.store.autoBackupEnabled)

        try await f.enable()
        // Daemon detects a change after the client's read but before its PUT.
        f.webdav.error = DaemonError(message: "target changed", status: 412)
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.store.autoBackupState == .targetChanged }
        #expect(f.webdav.pushes.count == 1)
        #expect(!f.store.autoBackupEnabled)
    }

    @Test func missingUpstreamPutReceiptRequiresReview() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        try await f.enable()
        f.webdav.error = DaemonError(message: "WebDAV upload failed: error sending request",
                                     status: 502, kind: .response, code: "webdav_remote_error")
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.store.autoBackupState == .outcomeUnknown }
        f.store.noteAutoBackupChange()
        #expect(!f.store.autoBackupEnabled)
        #expect(f.webdav.pushes.count == 1)
    }

    @Test func failuresAreVisibleAndAnUnknownOutcomeSurvivesRebinding() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        try await f.enable()
        f.webdav.uploadSuccess = false
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.store.autoBackupState == .failed }
        #expect(f.store.autoBackupEnabled)

        f.webdav.error = DaemonError(message: "lost response", kind: .resultUnknown)
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.store.autoBackupState == .outcomeUnknown }
        f.store.reset()
        await f.bind()
        #expect(f.store.autoBackupState == .outcomeUnknown)
        #expect(!f.store.canToggleAutoBackup)
        f.store.noteAutoBackupChange()
        #expect(f.webdav.pushes.count == 2)

        await f.store.reviewAutoBackup()
        #expect(f.store.canToggleAutoBackup)
        try await f.enable()
        #expect(f.store.autoBackupEnabled)
        #expect(f.webdav.pushes.count == 2)
    }

    @Test func disappearingDuringAnUploadRequiresReviewEvenIfTheOldReplyArrives() async throws {
        let f = try M1601Fixture()
        defer { f.cleanUp() }
        await f.bind()
        try await f.enable()
        f.webdav.holdNextUpload = true
        f.store.noteAutoBackupChange()
        try await f.debounce()
        try await M1601Fixture.waitFor { f.webdav.uploadContinuation != nil }
        f.store.reset()
        await f.bind()
        #expect(f.store.autoBackupState == .outcomeUnknown)
        f.webdav.uploadContinuation?.resume()
        f.webdav.uploadContinuation = nil
        #expect(!f.store.autoBackupEnabled)
        #expect(f.webdav.pushes.count == 1)
    }
}
