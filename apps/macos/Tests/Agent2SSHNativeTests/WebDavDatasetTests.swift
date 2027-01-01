import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
final class DatasetFixture: WebDavDatasetService {
    let instance = UUID()
    let datasetID = UUID()
    let conflictID = UUID()
    let choice = WebDavDatasetChoice(type: .useRemote, target: nil)
    var path = "dataset-v2/test/head.a2ssh-v2"
    var work = true
    var deletions = 0
    var needsCredentials = 1
    var showConflict = false
    var applyStatus: WebDavDatasetReceipt.Status = .completed
    var dropApply = false
    var requested: [WebDavDatasetPlanRequest] = []
    var updates: [WebDavDatasetUpdate] = []
    var sent: [WebDavDatasetApply] = []
    var undos: [WebDavDatasetUndoRequest] = []
    var onReadConfig: (() async -> Void)?
    var failConfig: DaemonError?
    var failPlan: DaemonError?
    var failUndo = false

    var target: WebDavDatasetTarget {
        .init(serviceId: "local", serviceInstanceId: instance, url: "https://dav.example/test",
              username: "testing", remotePath: path, enabled: true)
    }

    private var none: WebDavDatasetPending { .init(conflicts: 0, needsCredentials: 0, needsConfirmation: 0) }

    func datasetConfig() async throws -> WebDavDatasetConfig {
        await onReadConfig?()
        if let failConfig { throw failConfig }
        return .init(expectedTarget: target, passwordConfigured: true, syncPasswordConfigured: true)
    }

    func datasetUpdate(_ request: WebDavDatasetUpdate) async throws -> WebDavDatasetConfig {
        updates.append(request)
        path = request.remotePath
        return try await datasetConfig()
    }

    func datasetStatus() async throws -> WebDavDatasetStatus {
        .init(state: "in_sync", expectedTarget: target, datasetId: datasetID, verifiedCommitId: nil,
              syncEffect: .unchanged, remaining: none, error: nil)
    }

    func datasetPlan(_ request: WebDavDatasetPlanRequest) async throws -> WebDavDatasetPlan {
        if let failPlan { throw failPlan }
        requested.append(request)
        let conflicts: [WebDavDatasetConflict] = showConflict ? [
            .init(conflictId: conflictID, object: .init(kind: .credential, id: UUID()), label: "synthetic",
                  reason: "credential_changed", decisions: [choice], dependencies: [])
        ] : []
        return .init(planId: UUID(), operation: request.operation, expectedTarget: target, datasetId: datasetID,
                     scope: request.scope, createdAt: "", expiresAt: "",
                     changes: .init(received: work ? 1 : 0, published: 0, merged: 0, unchanged: 1,
                                    conflicts: conflicts.count, needsCredentials: needsCredentials, needsConfirmation: 0, deletions: deletions),
                     conflicts: conflicts)
    }

    func datasetApply(_ request: WebDavDatasetApply) async throws -> WebDavDatasetReceipt {
        sent.append(request)
        if dropApply { throw DaemonError(message: "synthetic network drop", kind: .resultUnknown) }
        return reply(request)
    }

    private func reply(_ request: WebDavDatasetApply) -> WebDavDatasetReceipt {
        .init(operationId: request.operationId, planId: request.planId, status: applyStatus,
              syncEffect: .received, remote: .init(status: "not_required", commitId: nil, backupId: nil),
              local: "applied", remaining: none, error: nil)
    }

    func datasetOperation(_ id: UUID) async throws -> WebDavDatasetReceipt {
        guard let request = sent.first(where: { $0.operationId == id }) else {
            throw DaemonError(message: "operation not found", status: 404, kind: .response, code: "operation_not_found")
        }
        return reply(request)
    }

    let localID = UUID()
    func datasetLocalHistory(_ update: WebDavLocalRetention?) async throws -> WebDavLocalHistory {
        .init(limit: update?.limit ?? 20, backups: [
            .init(downloadId: localID, createdAt: "", scope: [.connection, .credential], objects: 2, connections: 1)
        ])
    }

    func datasetBackups() async throws -> WebDavDatasetBackupList { .init(backups: []) }

    func datasetDownload(_ request: WebDavDatasetDownloadRequest) async throws -> WebDavDatasetDownload {
        .init(downloadId: UUID(), datasetId: datasetID, objects: 2, needsCredentials: 1)
    }

    func datasetUndo(_ request: WebDavDatasetUndoRequest) async throws -> WebDavDatasetUndo {
        undos.append(request)
        if failUndo { throw DaemonError(message: "synthetic network drop", kind: .resultUnknown) }
        return .init(operationId: request.operationId, undone: true)
    }
}

@MainActor
struct WebDavDatasetTests {
    private func isolated(_ run: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "wdv16.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await run(defaults)
    }

    private func bind(_ fixture: DatasetFixture, _ store: WebDavDatasetStore, identity: String = "test-profile") async {
        store.bind(fixture, revision: UUID(), identity: identity, isLocal: true, available: { true })
        await store.loadIfNeeded()
    }

    @Test func palettePreviewSurvivesOverlappingSettingsLoad() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            store.bind(service, revision: UUID(), identity: "palette", isLocal: true) { true }
            store.requestPalettePreview()
            let request = try #require(store.palettePreviewID)
            service.onReadConfig = { [weak store] in await store?.openPalettePreview(request) }
            await store.loadIfNeeded()
            service.onReadConfig = nil
            #expect(service.requested.isEmpty)
            await store.openPalettePreview(request)
            #expect(store.preview?.plan.operation == .join)
            store.cancelConfirmations()
            await store.openPalettePreview(request)
            #expect(service.requested.count == 1 && service.sent.isEmpty)
        }
    }

    @Test func onlyMissingLocalConfigurationAllowsInitialSetup() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            service.failConfig = DaemonError(message: "offline", status: 502, kind: .response, code: "unreachable")
            await bind(service, store)
            #expect(!store.showsConfigurationForm && store.error != nil)
            service.failConfig = DaemonError(message: "missing", status: 412, kind: .response, code: "unsupported")
            await store.reload()
            #expect(store.showsConfigurationForm && !store.canAct)
            store.edit(\.url, "https://dav.example")
            #expect(store.canSave)
            store.bind(service, revision: UUID(), identity: "remote", isLocal: false) { true }
            await store.loadIfNeeded()
            #expect(store.unconfigured && !store.showsConfigurationForm && !store.canSave)
        }
    }

    @Test func localHistoryRequiresPreviewAndHonorsCredentialSelection() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            await store.loadLocalHistory()
            #expect(store.localHistory?.limit == 20)
            await store.loadLocalHistory(limit: 5)
            #expect(store.localHistory?.limit == 5)
            let entry = try #require(store.localHistory?.backups.first)
            store.setIncludeCredentials(false)
            await store.previewLocal(entry, replace: true)
            #expect(service.requested.last?.downloadId == service.localID)
            #expect(store.preview?.plan.scope == [.connection])
            #expect(service.sent.isEmpty)
            store.cancelConfirmations()
            await store.previewLocal(entry, replace: false)
            #expect(store.preview?.plan.operation == .restoreMerge)
            await store.applyPreview(try #require(store.preview?.id))
            #expect(service.sent.count == 1)
            #expect(store.localHistory == nil)
        }
    }

    @Test func initialJoinUsesReviewedScopeAndDoesNotApplyCancelledPreview() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            #expect(store.primaryAction == .join)
            #expect(store.includeCredentials)
            #expect(!store.autoEnabled)
            service.showConflict = true
            await store.prepare(.join)
            let first = try #require(store.preview?.plan)
            #expect(first.scope.contains(.credential))
            let conflict = try #require(first.conflicts.first)
            store.choose(service.choice, for: conflict, planId: first.id)
            store.cancelConfirmations()
            await store.applyPreview(first.id)
            #expect(service.sent.isEmpty)
            await store.prepare(.join)
            let second = try #require(store.preview?.plan)
            #expect(store.preview?.choices.isEmpty == true)
            let currentConflict = try #require(second.conflicts.first)
            store.choose(service.choice, for: currentConflict, planId: second.id)
            service.applyStatus = .partial
            await store.applyPreview(second.id)
            #expect(service.sent.first?.decisions.first?.choice == service.choice)
            #expect(store.receipt?.status == .partial)
            #expect(store.primaryAction == .sync)
            #expect(!store.autoEnabled)
        }
    }

    @Test func automaticSkipsEmptyPlanAndDoesNotPassConflictDecisions() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            await store.setAutomatic(true)
            #expect(store.autoEnabled)
            service.work = false
            await store.runAutomatic()
            #expect(service.sent.count == 1)
            #expect(service.requested.last?.operation == .sync)
            service.work = true
            service.showConflict = true
            await store.runAutomatic()
            #expect(service.sent.count == 2)
            #expect(service.sent.last?.decisions.isEmpty == true)
            store.edit(\.remotePath, "unsaved")
            await store.runAutomatic()
            #expect(service.sent.count == 2)
            await store.reload()
            #expect(store.draft.remotePath == "unsaved")
            store.discardDraft()
            service.path = "dataset-v2/elsewhere/head.a2ssh-v2"
            await store.runAutomatic()
            #expect(service.sent.count == 2)
            #expect(store.needsTargetReview)
            #expect(!store.autoEnabled)
            #expect(store.primaryAction == .join)
        }
    }

    @Test func automaticDeletionWaitsForManualPreviewAndConfirmation() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            await store.setAutomatic(true)
            service.deletions = 1
            await store.runAutomatic()
            #expect(service.sent.count == 1)
            #expect(store.automaticRequested)
            #expect(!store.autoEnabled)
            #expect(store.automaticNeedsDeletionReview)
            await store.prepare(.sync)
            await store.applyPreview(try #require(store.preview?.id))
            #expect(service.sent.count == 2)
            #expect(store.autoEnabled)
            #expect(!store.automaticNeedsDeletionReview)
        }
    }

    @Test func replacingASelectedScopeBindsTheDownloadChoicesAndUndoToThePlan() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            await store.prepare(.restoreReplaceScope, replacementScope: [.memory])
            #expect(service.requested.isEmpty)
            await store.getBackup(id: UUID())
            await store.prepare(.restoreReplaceScope)
            #expect(service.requested.isEmpty)
            await store.prepare(.restoreMerge)
            #expect(service.requested.last?.scope.contains(.credential) == true)
            store.cancelConfirmations()
            service.showConflict = true
            await store.prepare(.restoreReplaceScope, replacementScope: [.memory])
            let plan = try #require(store.preview?.plan)
            #expect(service.requested.last?.downloadId == store.download?.downloadId)
            #expect(service.requested.last?.scope == [.memory])
            let conflict = try #require(plan.conflicts.first)
            store.choose(service.choice, for: conflict, planId: plan.id)
            await store.applyPreview(plan.id)
            #expect(service.sent.last?.confirmedScope == [.memory])
            #expect(service.sent.last?.decisions.first?.choice == service.choice)
            store.prepareUndo()
            #expect(store.undoConfirmation?.id == service.sent.last?.operationId)
        }
    }

    @Test func startupChangeDebounceAndIntervalShareOneV2Scheduler() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let clock = M1601Clock()
            let owner = WebDavStore(autoBackupDefaults: defaults, sleep: clock.sleep)
            let store = owner.dataset
            owner.bindDataset(service, revision: UUID(), identity: "scheduler-profile", isLocal: true) { true }
            await store.loadIfNeeded()
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            #expect(clock.scheduled.isEmpty)
            service.work = false
            await store.setAutomatic(true)
            try await waitUntil { clock.has(.seconds(2)) && clock.has(.seconds(600)) }
            clock.fire(.seconds(2))
            try await waitUntil { service.requested.count == 2 && !store.working }
            #expect(service.sent.count == 1)
            #expect(clock.scheduled.filter { $0 == .seconds(600) }.count == 1)

            func change(_ kinds: [String]) throws -> DaemonEvent {
                try Daemon.decode(DaemonEvent.self, from: JSONSerialization.data(withJSONObject: [
                    "id": UUID().uuidString, "event_type": "webdav_local_changed", "data": ["kinds": kinds],
                ]))
            }
            owner.noteLocalChange(try change(["behavior_setting"]))
            await Task.yield()
            #expect(!clock.has(.seconds(2)))
            owner.noteLocalChange(try change(["snippet"]))
            try await waitUntil { clock.has(.seconds(2)) }
            let prior = clock.scheduled.count
            owner.noteLocalChange(try change(["profile", "memory"]))
            owner.noteLocalChange(try change(["snippet"]))
            try await waitUntil { clock.scheduled.count > prior && clock.has(.seconds(2)) }
            let timers = clock.scheduled.count
            clock.fire(.seconds(600))
            try await waitUntil { clock.has(.seconds(600)) }
            #expect(clock.scheduled.count == timers + 1)
            #expect(clock.has(.seconds(2)))
            #expect(service.requested.count == 2)
            clock.fire(.seconds(2))
            try await waitUntil { service.requested.count == 3 && !store.working }
            #expect(service.sent.count == 1)

            clock.fire(.seconds(600))
            try await waitUntil { clock.has(.seconds(2)) && clock.has(.seconds(600)) }
            clock.fire(.seconds(2))
            try await waitUntil { service.requested.count == 4 && !store.working }
            #expect(service.sent.count == 1)
            owner.reset()
        }
    }

    @Test func pendingLocalEditSurvivesAnUnavailableServiceAndNextPoll() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let clock = M1601Clock()
            let owner = WebDavStore(autoBackupDefaults: defaults, sleep: clock.sleep)
            let store = owner.dataset
            let workspace = RemoteWorkflowStore(management: nil)
            owner.bindDataset(service, revision: UUID(), identity: "busy-local", isLocal: true) {
                workspace.active == nil
            }
            defer { owner.reset() }
            await owner.loadIfNeeded()
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            service.work = false
            await store.setAutomatic(true)
            try await waitUntil { clock.has(.seconds(2)) && clock.has(.seconds(600)) }
            clock.fire(.seconds(2))
            try await waitUntil { service.requested.count == 2 && !store.working }

            owner.noteAutoBackupChange()
            try await waitUntil { clock.has(.seconds(2)) }
            workspace.seedActiveForTest(Workspace())
            clock.fire(.seconds(2))
            clock.fire(.seconds(600))
            try await waitUntil { clock.has(.seconds(600)) }
            #expect(service.requested.count == 2)
            workspace.seedActiveForTest(nil)
            clock.fire(.seconds(600))
            try await waitUntil { service.requested.count == 3 && !store.working }
            #expect(!clock.has(.seconds(2)))

            // Editing a draft blocks publication but the two seconds still elapse.
            store.edit(\.url, "https://example.invalid")
            owner.noteAutoBackupChange()
            try await waitUntil { clock.has(.seconds(2)) }
            clock.fire(.seconds(2))
            await Task.yield()
            #expect(service.requested.count == 3)
            store.discardDraft()
            try await waitUntil { service.requested.count == 4 && !store.working }
            #expect(!clock.has(.seconds(2)))
        }
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition())
    }

    @Test func verifiedPassphraseUpdateRequiresNewJoinAndAutomaticPermission() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            store.setIncludeCredentials(false)
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            await store.setAutomatic(true)
            #expect(store.autoEnabled)
            store.edit(\.syncPassword, "synthetic replacement")
            await store.save()
            #expect(service.updates.last?.syncPassword == "synthetic replacement")
            #expect(store.primaryAction == .join)
            #expect(store.includeCredentials)
            #expect(!store.autoEnabled)
            #expect(store.draft.syncPassword == nil)
        }
    }

    @Test func pendingPublishAllowsOnlyPassphraseRejoinAndLooksUpOriginalID() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            await store.setAutomatic(true)
            service.applyStatus = .outcomeUnknown
            await store.prepare(.sync)
            await store.applyPreview(try #require(store.preview?.id))
            let original = try #require(store.pending?.id)
            store.edit(\.syncPassword, "synthetic replacement")
            store.edit(\.remotePath, "dataset-v2/other/head.a2ssh-v2")
            #expect(!store.canSave)
            store.edit(\.remotePath, service.path)
            store.edit(\.password, "other HTTP password")
            #expect(!store.canSave)
            store.edit(\.password, nil)
            #expect(store.canSave)
            service.applyStatus = .blocked
            await store.save()
            #expect(service.updates.count == 1)
            #expect(store.receipt?.operationId == original)
            #expect(store.pending == nil)
            #expect(!store.automaticRequested)
            #expect(store.primaryAction == .join)
            #expect(store.canPreviewSync)
            #expect(service.sent.count == 2)
        }
    }

    @Test func lostApplyReplySurvivesRebindAndOnlyLooksUpTheOriginalOperation() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            service.dropApply = true
            await store.prepare(.join)
            await store.applyPreview(try #require(store.preview?.id))
            let id = try #require(store.pending?.id)
            let other = WebDavDatasetStore(defaults: defaults)
            await bind(service, other, identity: "other-profile")
            #expect(other.pending == nil)
            let restarted = WebDavDatasetStore(defaults: defaults)
            var refreshes = 0
            restarted.onLocalChange = { refreshes += 1 }
            await bind(service, restarted)
            #expect(restarted.receipt?.operationId == id)
            #expect(restarted.pending == nil)
            #expect(service.sent.count == 1)
            #expect(restarted.joined)
            #expect(refreshes == 1)
        }
    }

    @Test func lockDoesNotSubmitAndUndoReusesItsOperationID() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            service.failPlan = DaemonError(message: "locked", status: 423, kind: .response, code: "locked")
            await store.prepare(.join)
            #expect(store.error != nil)
            #expect(store.preview == nil)
            #expect(service.sent.isEmpty)
            service.failPlan = nil
            await store.getBackup(id: UUID())
            #expect(store.download?.needsCredentials == 1)
            await store.prepare(.restoreMerge)
            #expect(service.requested.last?.downloadId == store.download?.downloadId)
            await store.applyPreview(try #require(store.preview?.id))
            store.prepareUndo()
            service.failUndo = true
            await store.confirmUndo(try #require(store.undoConfirmation))
            let id = try #require(store.pending?.id)
            service.failUndo = false
            await store.retryUndo()
            #expect(store.pending == nil)
            #expect(service.undos.map(\.operationId) == [id, id])
            #expect(id == service.sent.last?.operationId)
        }
    }

    @Test func syncNowAutoAppliesSafeChangesAndOpensPreviewWhenNeeded() async throws {
        try await isolated { defaults in
            let service = DatasetFixture()
            let store = WebDavDatasetStore(defaults: defaults)
            await bind(service, store)
            service.needsCredentials = 0

            // Initial join always previews instead of auto-applying.
            await store.syncNow()
            #expect(store.preview?.plan.operation == .join)
            #expect(service.sent.isEmpty)
            await store.applyPreview(try #require(store.preview?.id))
            #expect(store.joined)
            #expect(service.sent.count == 1)

            // No-op incremental sync reports up to date without opening preview or applying.
            service.work = false
            await store.syncNow()
            #expect(store.preview == nil)
            #expect(service.sent.count == 1)
            #expect(store.notice == L("已是最新，无待同步变更。"))

            // Safe incremental sync applies directly without opening preview.
            service.work = true
            await store.syncNow()
            #expect(store.preview == nil)
            #expect(service.sent.count == 2)

            // Deletion opens preview instead of applying silently.
            service.deletions = 1
            await store.syncNow()
            #expect(store.preview?.plan.operation == .sync)
            #expect(service.sent.count == 2)
            store.cancelConfirmations()

            // Conflict opens preview and surfaces pending conflict count in auto-sync state.
            service.deletions = 0
            service.work = false
            service.showConflict = true
            await store.syncNow()
            #expect(store.preview?.plan.operation == .sync)
            #expect(service.sent.count == 2)
            store.cancelConfirmations()
            await store.setAutomatic(true)
            await store.runAutomatic()
            #expect(store.automaticPendingConflicts == 1)
        }
    }
}
