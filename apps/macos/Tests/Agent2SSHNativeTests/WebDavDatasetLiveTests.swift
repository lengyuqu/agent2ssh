import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct WebDavDatasetLiveTests {
    private struct Endpoint {
        let daemon: Daemon
        let service: DaemonWebDavDatasetAPI
        let context: HostContextAPI
        let revision: UUID
    }

    private func endpoint(_ name: String, _ env: [String: String]) async throws -> Endpoint {
        let directory = try #require(env["WDV16_" + name + "_DIR"])
        let address = try #require(env["WDV16_" + name + "_ADDR"])
        let helper = try #require(env["WDV16_CLI"])
        let daemon = Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": directory, "AGENT2SSH_DAEMON_ADDR": address, "AGENT2SSH_NATIVE_CLI": helper,
        ]))
        let health = try await daemon.prepare()
        let revision = try #require(health.revision)
        let instance = try #require(health.instanceId)
        let api = HostContextAPI(daemon: daemon, scope: .init(workspace: UUID(), revision: revision,
                                                            instance: instance, context: true, memory: true))
        return Endpoint(daemon: daemon, service: .init(daemon: daemon, revision: revision),
                        context: api, revision: revision)
    }

    private func store(_ endpoint: Endpoint, id: String, defaults: UserDefaults) async -> WebDavDatasetStore {
        let result = WebDavDatasetStore(defaults: defaults)
        result.bind(endpoint.service, revision: endpoint.revision, identity: id, isLocal: true, available: { true })
        await result.loadIfNeeded()
        return result
    }

    private func apply(_ action: WebDavDatasetAction, using store: WebDavDatasetStore) async throws {
        await store.prepare(action)
        let candidate = store.preview
        let preview = try #require(candidate, "\(store.error ?? "")")
        #expect(preview.plan.operation == action)
        await store.applyPreview(preview.id)
        try #require(store.receipt?.status == .completed, "\(store.error ?? "")")
    }

    @Test func externalChangesCoalesceIntoOneAutomaticPublication() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["WDV16_LIVE_PHASE"] == "automatic-changes" else { return }
        let suite = "wdv16.auto." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try await endpoint("A", env)
        let owner = WebDavStore(autoBackupDefaults: defaults)
        owner.bindDataset(a.service, revision: a.revision, identity: "auto-a", isLocal: true) { true }
        defer { owner.reset() }
        await owner.loadIfNeeded()
        let store = owner.dataset
        try await apply(.join, using: store)
        let bytes = try await a.daemon.eventBytes()
        defer { bytes.task.cancel() }
        var changes = 0
        let reader = Task { @MainActor in
            var parser = EventStreamParser()
            for try await byte in bytes {
                if let event = try parser.consume(byte), event.eventType == "webdav_local_changed" {
                    owner.noteLocalChange(event)
                    changes += 1
                }
            }
        }
        defer { reader.cancel() }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<300 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            try #require(condition(), "\(store.error ?? "timed out")")
        }
        await store.setAutomatic(true)
        try await waitFor { !store.working && store.receipt == nil }
        for (index, label) in ["first", "last"].enumerated() {
            let writer = Process()
            writer.executableURL = URL(fileURLWithPath: try #require(env["WDV16_CLI"]))
            writer.environment = [
                "AGENT2SSH_CONFIG_DIR": try #require(env["WDV16_A_DIR"]),
                "AGENT2SSH_DAEMON_ADDR": try #require(env["WDV16_A_ADDR"]),
                "AGENT2SSH_SECRETS_BACKEND": "encrypted", "AGENT2SSH_AUTO_UNLOCK": "0",
            ]
            writer.arguments = ["snippet", "save", "burst", "echo " + label]
            writer.standardOutput = FileHandle.nullDevice
            try writer.run()
            writer.waitUntilExit()
            try #require(writer.terminationStatus == 0)
            try await waitFor { changes == index + 1 }
            if index == 0 { try await Task.sleep(for: .milliseconds(800)) }
        }
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!store.working && store.receipt == nil)
        try await waitFor { store.receipt?.syncEffect == .uploaded && !store.working }
        #expect(changes == 2)
    }

    @Test func firstConfigurationCanSaveAndJoin() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["WDV16_LIVE_PHASE"] == "first-setup" else { return }
        let suite = "wdv16.first." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try await endpoint("A", env)
        let source = await store(a, id: "new-profile", defaults: defaults)
        try #require(source.config == nil && source.error == nil && source.showsConfigurationForm)
        source.edit(\.enabled, true)
        source.edit(\.url, try #require(env["WDV16_URL"]))
        source.edit(\.syncPassword, UUID().uuidString)
        try #require(source.canSave)
        source.discardDraft()
        #expect(!source.dirty && source.draft.url.isEmpty && source.draft.syncPassword == nil)
        source.edit(\.enabled, true)
        source.edit(\.url, try #require(env["WDV16_URL"]))
        source.edit(\.syncPassword, UUID().uuidString)
        await source.save()
        try #require(source.config?.syncPasswordConfigured == true)
        #expect(source.draft.syncPassword == nil)
        try await apply(.join, using: source)
        #expect(source.joined && !source.autoEnabled)
    }

    @Test func twoIndependentProfilesRoundTripThroughNativeClient() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["WDV16_LIVE_PHASE"] == "exchange" else { return }
        let suite = "wdv16.live." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try await endpoint("A", env)
        let b = try await endpoint("B", env)
        let source = await store(a, id: "profile-a", defaults: defaults)
        var peer = await store(b, id: "profile-b", defaults: defaults)
        let aConfig = try #require(source.config)
        let bConfig = try #require(peer.config)
        #expect(aConfig.expectedTarget.serviceInstanceId != bConfig.expectedTarget.serviceInstanceId)
        #expect(aConfig.syncPasswordConfigured && bConfig.syncPasswordConfigured)

        // The app's write-only update retained the stored passphrase.
        source.edit(\.url, aConfig.expectedTarget.url + " ")
        await source.save()
        #expect(!source.dirty)
        #expect(source.config?.expectedTarget.url == aConfig.expectedTarget.url)
        #expect(source.config?.syncPasswordConfigured == true)
        let originalHosts = try await a.daemon.get([Agent2SSHNative.Host].self, "/hosts", revision: a.revision)
        try await apply(.join, using: source)
        #expect(source.receipt?.syncEffect == .uploaded)

        await source.loadLocalHistory()
        #expect(source.localHistory?.limit == 20)
        let point = try #require(source.localHistory?.backups.first)
        #expect(point.connections == originalHosts.count)
        await source.previewLocal(point, replace: false)
        #expect(source.preview?.plan.operation == .restoreMerge)
        #expect(source.preview?.plan.changes.published == 0)
        source.cancelConfirmations()
        await source.loadLocalHistory(limit: 7)
        #expect(source.localHistory?.limit == 7)

        await peer.prepare(.join)
        let cancelled = try #require(peer.preview?.id)
        peer.cancelConfirmations()
        await peer.applyPreview(cancelled)
        #expect(peer.receipt == nil)
        let before = try await b.daemon.get([Agent2SSHNative.Host].self, "/hosts", revision: b.revision)
        #expect(before.map(\.name) == ["wdv16-unique"])

        try await apply(.join, using: peer)
        let operation = try #require(peer.receipt?.operationId)
        #expect(peer.joined)
        let profile = try await b.context.info("portable")
        #expect(profile.profile?.sudo == .available)
        #expect(profile.memory?.count == 1)
        let nativeHosts = try await b.daemon.get([Agent2SSHNative.Host].self, "/hosts", revision: b.revision)
        #expect(nativeHosts.contains(where: { $0.name == "wdv16-unique" }))
        #expect(nativeHosts.contains(where: { $0.name == "portable" && $0.aiAllowed != true }))

        // A new store models client relaunch, loading consent only for its profile.
        peer = await store(b, id: "profile-b", defaults: defaults)
        #expect(peer.primaryAction == .sync)
        await peer.lookup(operation)
        #expect(peer.receipt?.operationId == operation)
        #expect(peer.receipt?.local == "applied")
        await peer.setAutomatic(true)
        await peer.runAutomatic()
        #expect(peer.receipt == nil)

        await source.setAutomatic(true)
        await source.runAutomatic()
        let aHosts = try await a.daemon.get([Agent2SSHNative.Host].self, "/hosts", revision: a.revision)
        #expect(aHosts.contains(where: { $0.name == "wdv16-unique" }))

        // The new memory remains local on A until a historical backup is restored.
        let context = HostContextModel(host: "portable", api: a.context)
        await context.load(.memory)
        context.newEntry()
        context.draft?.content = .init(title: "History-only", body: "Synthetic history point")
        await context.writeMemory(.create)
        try #require(context.changeCount == 1)
        try await apply(.createBackup, using: source)
        let backup = try #require(source.receipt?.remote.backupId)

        await peer.loadBackups()
        #expect(peer.backups?.map(\.id) == [backup])
        await peer.getBackup(id: backup)
        #expect(peer.download != nil)
        #expect(try await b.context.info("portable").memory?.count == 1)
        let peerEditor = HostContextModel(host: "portable", api: b.context)
        await peerEditor.load(.memory)
        let transported = try #require(peerEditor.found?.first?.entryId)
        await peerEditor.open(transported)
        peerEditor.draft?.content.body = "Local unsaved draft"
        try await apply(.restoreMerge, using: peer)
        await peerEditor.refreshAfterSync(.memory)
        #expect(peerEditor.draft?.content.body == "Local unsaved draft")
        #expect(peerEditor.dirty)
        #expect(try await b.context.info("portable").memory?.count == 2)
        peer.prepareUndo()
        let confirm = try #require(peer.undoConfirmation)
        #expect(confirm.id == peer.receipt?.operationId)
        await peer.confirmUndo(confirm)
        #expect(peer.pending == nil)
        #expect(try await b.context.info("portable").memory?.count == 1)

        let localEditor = HostContextModel(host: "portable", api: b.context)
        await localEditor.load(.memory)
        localEditor.newEntry()
        localEditor.draft?.content = .init(title: "Peer-only", body: "Synthetic after the backup")
        await localEditor.writeMemory(.create)
        try #require(localEditor.changeCount == 1)
        await peer.prepare(.restoreReplaceScope, replacementScope: [.memory])
        let offered = peer.preview
        let replacement = try #require(offered, "\(peer.error ?? "")")
        #expect(replacement.plan.scope == [.memory])
        let deletion = try #require(replacement.plan.conflicts.first(where: { $0.object.kind == .memory }))
        let useBackup = try #require(deletion.decisions.first(where: { $0.type == .useRemote }))
        peer.choose(useBackup, for: deletion, planId: replacement.id)
        await peer.applyPreview(replacement.id)
        #expect(peer.receipt?.status == .completed)
        let updated = try await b.context.info("portable")
        let restored = try await b.context.search("portable", binding: updated.binding, query: "", archived: false, cursor: nil)
        #expect(updated.profile?.sudo == .available)
        #expect(restored.entries.contains(where: { $0.title == "History-only" }))
        #expect(!restored.entries.contains(where: { $0.title == "Peer-only" }))
        peer.prepareUndo()
        await peer.confirmUndo(try #require(peer.undoConfirmation))
        let undone = try await b.context.search("portable", binding: updated.binding, query: "", archived: false, cursor: nil)
        #expect(!undone.entries.contains(where: { $0.title == "History-only" }))
        #expect(undone.entries.contains(where: { $0.title == "Peer-only" }))

        await peer.loadLocalHistory()
        let localPoint = try #require(peer.localHistory?.backups.first(where: { $0.scope == [.memory] }))
        let extra = HostContextModel(host: "portable", api: b.context)
        await extra.load(.memory)
        extra.newEntry()
        extra.draft?.content = .init(title: "After snapshot", body: "Only on this device")
        await extra.writeMemory(.create)
        try #require(extra.changeCount == 1)
        await peer.previewLocal(localPoint, replace: true)
        let localPlan = try #require(peer.preview?.plan)
        for item in localPlan.conflicts {
            if let choice = item.decisions.first(where: { $0.type == .useRemote }) {
                peer.choose(choice, for: item, planId: localPlan.id)
            }
        }
        await peer.applyPreview(localPlan.id)
        #expect(peer.receipt?.local == "applied")
        #expect(!peer.automaticRequested)
        let fromLocal = try await b.context.search("portable", binding: updated.binding, query: "", archived: false, cursor: nil)
        #expect(fromLocal.entries.contains(where: { $0.title == "Peer-only" }))
        #expect(!fromLocal.entries.contains(where: { $0.title == "After snapshot" }))
    }

    @Test func peerRotationResolvesOnlyTheOriginalUploadAndRequiresPreview() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["WDV16_LIVE_PHASE"] == "peer-rotation" else { return }
        let suite = "wdv16.rotation." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try await endpoint("A", env)
        let b = try await endpoint("B", env)
        let source = await store(a, id: "a", defaults: defaults)
        await source.prepare(.join)
        let preview = try #require(source.preview?.id)
        await source.applyPreview(preview)
        let original = try #require(source.pending?.id)
        #expect(source.receipt?.status == .outcomeUnknown)

        struct Rotation: Encodable, Sendable {
            let expectedTarget: WebDavDatasetTarget
            let operationId: UUID
            let newSyncPassword: String
        }
        struct Result: Decodable, Sendable { let status: String }
        let password = UUID().uuidString
        let config = try await b.service.datasetConfig()
        let reply = try await b.daemon.webDavDatasetSend(
            Result.self, "rotate", method: "POST",
            body: Rotation(expectedTarget: config.expectedTarget, operationId: UUID(), newSyncPassword: password),
            revision: b.revision, timeout: 90)
        try #require(reply.status == "completed")

        let rebound = await store(a, id: "a", defaults: defaults)
        #expect(rebound.pending?.id == original)
        rebound.edit(\.syncPassword, password)
        try #require(rebound.canSave)
        await rebound.save()
        #expect(rebound.receipt?.operationId == original)
        #expect(rebound.receipt?.remote.status == "verified_head")
        #expect(rebound.pending == nil)
        #expect(!rebound.autoEnabled)
        try await apply(.join, using: rebound)
        #expect(rebound.joined)
        #expect(try await a.service.datasetStatus().state == "in_sync")
    }

    @Test func restartedDaemonReportsItsLockWithoutWriting() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["WDV16_LIVE_PHASE"] == "locked" else { return }
        let endpoint = try await endpoint("B", env)
        let status = try await endpoint.service.datasetStatus()
        #expect(status.state == "locked")
        let config = try await endpoint.service.datasetConfig()
        do {
            _ = try await endpoint.service.datasetPlan(.init(operation: .join, expectedTarget: config.expectedTarget,
                                                            scope: WebDavDatasetKind.scope(credentials: true)))
            Issue.record("A locked daemon returned a plan")
        } catch let failure as DaemonError {
            #expect(failure.status == 423 && failure.code == "locked")
        }
    }
}
