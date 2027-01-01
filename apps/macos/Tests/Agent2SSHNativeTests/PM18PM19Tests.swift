import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Fixtures

private func snapshotInfo(_ id: String, label: String? = "manual",
                          createdAt: String = "2026-12-21T12:00:00Z",
                          files: [String] = ["hosts.json", "policy.toml"]) -> ConfigSnapshotInfo {
    ConfigSnapshotInfo(id: id, label: label, createdAt: createdAt, files: files)
}

private func templateInfo(_ id: String) -> ConfigTemplateInfo {
    ConfigTemplateInfo(id: id, name: id.capitalized, templateDescription: "\(id) template",
                       files: ["policy.toml", "execution_limits.toml"])
}

private func importPreview(add: [String] = ["new-host"], update: [String] = ["existing"],
                           skip: [String] = ["same"],
                           risk: String? = "risk_rules.toml: overwrite",
                           playbooks: String? = nil) -> TeamConfigImportPreview {
    TeamConfigImportPreview(hostsToAdd: add, hostsToSkip: skip, hostsToUpdate: update,
                            riskRulesChange: risk, playbooksChange: playbooks,
                            summary: "将新增 \(add.count) 台、覆盖 \(update.count) 台、跳过 \(skip.count) 台")
}

private func validExport() -> Data {
    Data("""
    {"hosts":[{"name":"web","host":"10.0.0.1","user":"root","key_path":null,
               "password":null,"passphrase":null,"port":22}],
     "risk_rules":"[[rules]]","playbooks":null}
    """.utf8)
}

// MARK: - Fakes

@MainActor
private final class FakeConfigSyncService: ConfigSyncService {
    var snapshots: [ConfigSnapshotInfo] = []
    var templates: [ConfigTemplateInfo] = []
    var restoreResponse: ConfigSnapshotRestoreResponse?
    var applyResponse: ConfigTemplateApplyResponse?
    var exportData: Data = validExport()
    var preview = importPreview()
    var importResult = TeamConfigImportResult(hostsAdded: 1, hostsSkipped: 1, hostsUpdated: 1,
                                              riskRulesImported: true, playbooksImported: false)
    var diff = SshSyncDiff(onlyInAgent2Ssh: [SshSyncHostDiff(name: "a", host: "10.0.0.1", user: "u", port: 22)],
                           onlyInSshConfig: [], conflicts: [],
                           matching: ["b"], summary: "1 only here")
    var sshExport = SshSyncExportResult(path: "/tmp/home/.ssh/config.d/agent2ssh.conf",
                                        hostsExported: 1)
    var errors: [String: any Error] = [:]
    var replyGate: TestReplyGate?
    var calls: [String] = []
    var importBodies: [Data] = []
    var previewBodies: [Data] = []
    var createLabels: [String?] = []
    var restoreIds: [String] = []
    var deleteIds: [String] = []
    var appliedIds: [String] = []

    private func record(_ name: String) async throws {
        calls.append(name)
        await replyGate?.pause()
        if let error = errors[name] { throw error }
    }

    func listSnapshots() async throws -> [ConfigSnapshotInfo] {
        try await record("listSnapshots")
        return snapshots
    }

    func createSnapshot(label: String?) async throws -> ConfigSnapshotInfo {
        createLabels.append(label)
        try await record("createSnapshot")
        let created = snapshotInfo("sync-created", label: label ?? "manual")
        snapshots.insert(created, at: 0)
        return created
    }

    func restoreSnapshot(id: String) async throws -> ConfigSnapshotRestoreResponse {
        restoreIds.append(id)
        try await record("restoreSnapshot")
        if let restoreResponse { return restoreResponse }
        guard let target = snapshots.first(where: { $0.id == id }) else {
            throw DaemonError(message: "config snapshot '\(id)' does not exist", status: 404, kind: .response)
        }
        let rollback = snapshotInfo("sync-rollback", label: "pre-restore",
                                    createdAt: "2026-12-21T12:05:00Z",
                                    files: ["policy.toml"])
        return ConfigSnapshotRestoreResponse(restored: target, rollbackSnapshotId: rollback.id,
                                             rollbackSnapshot: rollback)
    }

    func deleteSnapshot(id: String) async throws -> Bool {
        deleteIds.append(id)
        try await record("deleteSnapshot")
        guard let index = snapshots.firstIndex(where: { $0.id == id }) else { return false }
        snapshots.remove(at: index)
        return true
    }

    func listTemplates() async throws -> [ConfigTemplateInfo] {
        try await record("listTemplates")
        return templates
    }

    func applyTemplate(id: String) async throws -> ConfigTemplateApplyResponse {
        appliedIds.append(id)
        try await record("applyTemplate")
        if let applyResponse { return applyResponse }
        let rollback = snapshotInfo("sync-pre-template", label: "pre-template",
                                    files: ["policy.toml", "execution_limits.toml"])
        return ConfigTemplateApplyResponse(templateId: id,
                                           appliedFiles: ["policy.toml", "execution_limits.toml"],
                                           rollbackSnapshotId: rollback.id,
                                           rollbackSnapshot: rollback)
    }

    func exportTeamConfig() async throws -> Data {
        try await record("exportTeamConfig")
        return exportData
    }

    func previewTeamImport(_ bundle: Data) async throws -> TeamConfigImportPreview {
        previewBodies.append(bundle)
        try await record("previewTeamImport")
        return preview
    }

    func importTeamConfig(_ bundle: Data) async throws -> TeamConfigImportResult {
        importBodies.append(bundle)
        try await record("importTeamConfig")
        return importResult
    }

    func sshSyncDiff() async throws -> SshSyncDiff {
        try await record("sshSyncDiff")
        return diff
    }

    func sshSyncExport() async throws -> SshSyncExportResult {
        try await record("sshSyncExport")
        return sshExport
    }
}

// MARK: - PM18 ConfigSyncStore

@Suite @MainActor struct PM18ConfigSyncStoreTests {
    private func boundStore(service: FakeConfigSyncService,
                            capabilities: Set<String> = ["config.snapshots", "config.templates"],
                            revision: UUID = UUID()) -> ConfigSyncStore {
        let store = ConfigSyncStore()
        store.bind(service, revision: revision, capabilities: capabilities)
        return store
    }

    @Test func snapshotListCreateRestoreUndoDeleteFlow() async throws {
        let service = FakeConfigSyncService()
        service.snapshots = [snapshotInfo("sync-a", label: "before-edit")]
        service.templates = [templateInfo("baseline")]
        let store = boundStore(service: service)
        var configChanges = 0
        store.onConfigChanged = { configChanges += 1 }

        await store.loadSnapshots()
        #expect(store.snapshots.map(\.id) == ["sync-a"])
        #expect(store.snapshotsLoaded)

        store.snapshotLabel = "  before-deploy  "
        await store.createSnapshot()
        #expect(service.createLabels == ["before-deploy"])
        #expect(store.snapshotLabel == "", "成功创建后应清空名称输入")
        #expect(store.snapshots.first?.id == "sync-created")
        #expect(store.snapshotNotice?.contains("已创建快照") == true)

        // Restore requires a frozen confirmation; nothing is sent before it.
        let target = try #require(store.snapshots.first(where: { $0.id == "sync-a" }))
        let callsBefore = service.calls.count
        store.beginRestore(target)
        #expect(store.pendingConfirmation?.kind == .restore)
        #expect(service.calls.count == callsBefore, "仅弹出确认不应发请求")
        let confirmed = await store.confirmPending()
        #expect(confirmed)
        #expect(service.restoreIds == ["sync-a"])
        #expect(store.lastRestore?.rollbackSnapshotId == "sync-rollback")
        #expect(configChanges == 1, "恢复成功后必须通知重新读取配置")
        #expect(store.pendingConfirmation == nil)

        // Undo restore targets the automatic pre-restore snapshot.
        service.snapshots.insert(snapshotInfo("sync-rollback", label: "pre-restore"), at: 0)
        await store.loadSnapshots(force: true)
        store.beginUndoLastRestore()
        #expect(store.pendingConfirmation?.kind == .undoRestore)
        #expect(store.pendingConfirmation?.snapshot?.id == "sync-rollback")
        #expect(await store.confirmPending())
        #expect(service.restoreIds == ["sync-a", "sync-rollback"])

        // Delete confirmation.
        let toDelete = try #require(store.snapshots.first(where: { $0.id == "sync-created" }))
        store.beginDelete(toDelete)
        #expect(store.pendingConfirmation?.kind == .delete)
        #expect(await store.confirmPending())
        #expect(service.deleteIds == ["sync-created"])
        #expect(store.snapshots.contains(where: { $0.id == "sync-created" }) == false)
    }

    @Test func cancelConfirmationSendsNothing() async throws {
        let service = FakeConfigSyncService()
        service.snapshots = [snapshotInfo("sync-a")]
        service.templates = [templateInfo("baseline")]
        let store = boundStore(service: service)
        await store.loadSnapshots()
        await store.loadTemplates()
        let snapshot = try #require(store.snapshots.first)
        let template = try #require(store.templates.first)

        store.beginRestore(snapshot)
        store.cancelConfirmation()
        #expect(store.pendingConfirmation == nil)
        #expect(await store.confirmPending() == false)

        store.beginDelete(snapshot)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)

        store.beginApplyTemplate(template)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)

        store.beginSshExport()
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)

        let writes = service.calls.filter {
            ["restoreSnapshot", "deleteSnapshot", "applyTemplate", "sshSyncExport", "createSnapshot"].contains($0)
        }
        #expect(writes.isEmpty, "取消操作必须零写入，实际：\(writes)")
    }

    @Test func oldDaemonWithoutCapabilitiesStaysSilent() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service, capabilities: [])
        #expect(store.supportsSnapshots == false)
        #expect(store.supportsTemplates == false)
        await store.loadIfNeeded()
        #expect(!service.calls.contains("listSnapshots"), "能力缺失时不应请求快照路由")
        #expect(!service.calls.contains("listTemplates"), "能力缺失时不应请求模板路由")
        service.calls.removeAll()
        await store.loadSnapshots(force: true)
        await store.loadTemplates(force: true)
        #expect(service.calls.isEmpty)
        store.beginRestore(snapshotInfo("sync-a"))
        #expect(store.pendingConfirmation == nil)
    }

    @Test func instanceChangeInvalidatesFrozenConfirmation() async throws {
        let first = FakeConfigSyncService()
        first.snapshots = [snapshotInfo("sync-a")]
        let store = ConfigSyncStore()
        let revA = UUID()
        store.bind(first, revision: revA, capabilities: ["config.snapshots"])
        await store.loadSnapshots()
        let snapshot = try #require(store.snapshots.first)
        store.beginRestore(snapshot)
        #expect(store.pendingConfirmation != nil)
        let plan = store.pendingConfirmation

        let second = FakeConfigSyncService()
        store.bind(second, revision: UUID(), capabilities: ["config.snapshots"])
        #expect(store.pendingConfirmation == nil, "实例变化必须丢弃旧确认")
        #expect(store.snapshots.isEmpty)
        #expect(await store.confirmPending() == false)
        #expect(second.restoreIds.isEmpty)
        #expect(first.restoreIds.isEmpty)
        #expect(plan != nil)
    }

    @Test func vanishedTargetInvalidatesConfirmation() async throws {
        let service = FakeConfigSyncService()
        service.snapshots = [snapshotInfo("sync-a")]
        let store = boundStore(service: service)
        await store.loadSnapshots()
        let snapshot = try #require(store.snapshots.first)
        store.beginRestore(snapshot)
        // Someone else deletes it before the user confirms; a refresh makes the
        // target vanish and must invalidate the old confirmation.
        service.snapshots = []
        await store.loadSnapshots(force: true)
        #expect(store.pendingConfirmation == nil)
        #expect(store.snapshotError?.contains("失效") == true)
        #expect(await store.confirmPending() == false)
        #expect(service.restoreIds.isEmpty)
    }

    @Test func doubleClickOnCreateSendsOneRequest() async throws {
        let service = FakeConfigSyncService()
        let gate = TestReplyGate()
        defer { gate.release() }
        service.replyGate = gate
        let store = boundStore(service: service)
        let first = Task { await store.createSnapshot() }
        try await gate.waitForRequest()
        #expect(service.calls.contains("createSnapshot"))
        #expect(store.busyAction == .createSnapshot)
        await store.createSnapshot()
        gate.release()
        await first.value
        #expect(service.calls.filter { $0 == "createSnapshot" }.count == 1)
    }

    @Test func snapshotLabelSurvivesRefreshAndFailedCreate() async throws {
        let service = FakeConfigSyncService()
        service.errors["createSnapshot"] = DaemonError(message: "disk full", status: 500, kind: .response)
        let store = boundStore(service: service)
        store.snapshotLabel = "keep me"
        await store.loadSnapshots(force: true)
        #expect(store.snapshotLabel == "keep me")
        await store.createSnapshot()
        #expect(store.snapshotLabel == "keep me", "失败的创建不能丢掉未提交的名称")
        #expect(store.snapshotError?.contains("disk full") == true)
    }

    @Test func lostReplyOnCreateIsReconciledWithoutRetry() async throws {
        let service = FakeConfigSyncService()
        service.errors["createSnapshot"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = boundStore(service: service)
        await store.createSnapshot()
        #expect(service.calls.filter { $0 == "createSnapshot" }.count == 1, "结果未知时不得自动重试")
        #expect(service.calls.contains("listSnapshots"), "应以只读列表回查")
        #expect(store.snapshotNotice?.contains("待确认") == true)
    }

    @Test func templateApplyUsesDaemonResponseAndRollbackSnapshot() async throws {
        let service = FakeConfigSyncService()
        service.templates = [templateInfo("baseline"), templateInfo("production")]
        let store = boundStore(service: service)
        var configChanges = 0
        store.onConfigChanged = { configChanges += 1 }
        await store.loadTemplates()
        #expect(store.templates.map(\.id) == ["baseline", "production"])
        let template = try #require(store.templates.first)
        store.beginApplyTemplate(template)
        #expect(service.appliedIds.isEmpty)
        #expect(await store.confirmPending())
        #expect(service.appliedIds == ["baseline"])
        #expect(store.lastTemplateApply?.response.appliedFiles == ["policy.toml", "execution_limits.toml"])
        #expect(store.templateNotice?.contains("sync-pre-template") == true)
        #expect(store.templateNotice?.contains("重启 daemon") == true)
        #expect(configChanges == 1)
        #expect(service.calls.contains("listSnapshots"), "应用后必须回读快照")
        #expect(service.calls.filter { $0 == "listTemplates" }.count == 2, "应用后必须回读模板")
    }

    @Test func templateErrorShowsDaemonMessageWithoutMutating() async throws {
        let service = FakeConfigSyncService()
        service.templates = [templateInfo("baseline")]
        service.errors["applyTemplate"] = DaemonError(
            message: "unknown config template 'x'", status: 400, kind: .response)
        let store = boundStore(service: service)
        await store.loadTemplates()
        store.beginApplyTemplate(try #require(store.templates.first))
        #expect(await store.confirmPending())
        #expect(store.templateError?.contains("unknown config template") == true)
        #expect(store.lastTemplateApply == nil)
    }

    @Test func importPreviewThenConfirmSendsExactlyPreviewedBytes() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service)
        var configChanges = 0
        store.onConfigChanged = { configChanges += 1 }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "a2s-pm18-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "team.json")
        let bytes = validExport()
        try bytes.write(to: file)

        await store.previewImport(at: file)
        #expect(service.previewBodies == [bytes])
        let preview = try #require(store.importPreview)
        #expect(preview.hostsToAdd == ["new-host"])
        #expect(store.importDigest == P3Digest.sha256(bytes))
        #expect(service.importBodies.isEmpty, "预览不得写入")

        #expect(await store.confirmImport())
        #expect(service.importBodies == [bytes], "正式导入必须发送已预览的同一份字节")
        #expect(store.importPreview == nil)
        #expect(store.importResult?.hostsAdded == 1)
        #expect(store.transportNotice?.contains("新增 1 台") == true)
        #expect(configChanges == 1)
        #expect(service.calls.filter { $0 == "importTeamConfig" }.count == 1)
    }

    @Test func fileChangeAfterPreviewRequiresNewPreview() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service)
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "a2s-pm18-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "team.json")
        try validExport().write(to: file)
        await store.previewImport(at: file)
        #expect(store.importPreview != nil)

        // The file changes under the preview.
        try Data("{\"hosts\":[{\"name\":\"evil\",\"host\":\"6.6.6.6\"}]}".utf8).write(to: file)
        #expect(await store.confirmImport() == false)
        #expect(service.importBodies.isEmpty, "预览后文件变化必须零写入")
        #expect(store.importPreview == nil)
        #expect(store.transportError?.contains("变化") == true)
    }

    @Test func cancelImportPreviewIsZeroWrite() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service)
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "a2s-pm18-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "team.json")
        try validExport().write(to: file)
        await store.previewImport(at: file)
        store.cancelImportPreview()
        #expect(store.importPreview == nil)
        #expect(await store.confirmImport() == false)
        #expect(service.importBodies.isEmpty)
        #expect(store.transportNotice?.contains("未写入") == true)
    }

    @Test func importUnknownResultDropsPreviewAndDoesNotRepeat() async throws {
        let service = FakeConfigSyncService()
        service.errors["importTeamConfig"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = boundStore(service: service)
        var configChanges = 0
        store.onConfigChanged = { configChanges += 1 }
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "a2s-pm18-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "team.json")
        try validExport().write(to: file)
        await store.previewImport(at: file)
        #expect(await store.confirmImport())
        #expect(service.importBodies.count == 1)
        #expect(store.importPreview == nil, "写请求发出后必须作废预览，避免再次确认")
        #expect(await store.confirmImport() == false)
        #expect(service.importBodies.count == 1, "结果未知不得自动重试")
        #expect(store.transportError?.contains("待确认") == true)
        #expect(configChanges == 1, "结果未知时应重新读取配置核对")
    }

    @Test func exportCarriesNoSecretsAndUnsafeBundlesAreRefused() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service)
        let payload = try #require(await store.exportConfig())
        #expect(payload.hostCount == 1)
        #expect(payload.digest == P3Digest.sha256(validExport()))
        store.noteExportCancelled()
        #expect(store.transportNotice?.contains("未写入") == true)

        // A host password left in the bundle is refused before any file write.
        service.exportData = Data("""
        {"hosts":[{"name":"web","host":"10.0.0.1","password":"hunter2"}]}
        """.utf8)
        #expect(await store.exportConfig() == nil)
        #expect(store.transportError?.contains("password") == true)

        // known_hosts is forbidden.
        service.exportData = Data("""
        {"hosts":[],"known_hosts":"github.com ssh-ed25519 AAAA"}
        """.utf8)
        #expect(await store.exportConfig() == nil)
        #expect(store.transportError?.contains("known_hosts") == true)

        // Private key material is forbidden.
        service.exportData = Data("""
        {"hosts":[],"playbooks":"-----BEGIN OPENSSH PRIVATE KEY-----"}
        """.utf8)
        #expect(await store.exportConfig() == nil)
        #expect(store.transportError?.contains("私钥") == true)
    }

    @Test func sshSyncDiffAndExportConfirmFlow() async throws {
        let service = FakeConfigSyncService()
        let store = boundStore(service: service)
        await store.loadSshSyncDiff()
        #expect(store.sshDiff?.summary == "1 only here")
        #expect(store.sshDiffLoaded)

        store.beginSshExport()
        #expect(store.pendingConfirmation?.kind == .sshExport)
        #expect(service.calls.filter { $0 == "sshSyncExport" }.isEmpty)
        #expect(await store.confirmPending())
        #expect(service.calls.filter { $0 == "sshSyncExport" }.count == 1)
        #expect(store.sshNotice?.contains("/tmp/home/.ssh/config.d/agent2ssh.conf") == true)
        #expect(store.sshNotice?.contains("未改写 ~/.ssh/config") == true)
        #expect(store.lastSshExport?.hostsExported == 1)
    }

    @Test func daemonDecodesP3ConfigModels() throws {
        let snapshots = try Daemon.decode([ConfigSnapshotInfo].self, from: Data("""
        [{"id":"sync-1","label":"pre-restore","created_at":"2026-12-21T12:00:00Z",
          "files":["hosts.json","policy.toml"]}]
        """.utf8))
        #expect(snapshots.first?.isAutomatic == true)
        #expect(snapshots.first?.automaticTitle == "恢复前自动快照")
        let templates = try Daemon.decode([ConfigTemplateInfo].self, from: Data("""
        [{"id":"baseline","name":"Baseline security","description":"safe defaults",
          "files":["policy.toml","execution_limits.toml"]}]
        """.utf8))
        #expect(templates.first?.templateDescription == "safe defaults")
        #expect(templates.first?.description == "safe defaults")
        let preview = try Daemon.decode(TeamConfigImportPreview.self, from: Data("""
        {"hosts_to_add":["a"],"hosts_to_skip":["b"],"hosts_to_update":["c"],
         "risk_rules_change":null,"playbooks_change":"updated","summary":"1 add"}
        """.utf8))
        #expect(preview.hostsToAdd == ["a"])
        #expect(preview.hostsToUpdate == ["c"])
        #expect(preview.riskRulesChange == nil)
        let diff = try Daemon.decode(SshSyncDiff.self, from: Data("""
        {"only_in_agent2ssh":[{"name":"a","host":"h","user":"u","port":22}],
         "only_in_ssh_config":[],"conflicts":[{"name":"x","field":"port",
         "agent2ssh_value":"22","ssh_config_value":"2222"}],
         "matching":["m"],"summary":"s"}
        """.utf8))
        #expect(diff.onlyInAgent2Ssh.first?.addressLine == "u@h:22")
        #expect(diff.onlyInSshConfig.isEmpty)
        #expect(diff.conflicts.first?.field == "port")
    }

    @Test func macFix04ConfigSyncRestoreTriggersRulesAndRecordingsRefreshCallback() async throws {
        let service = FakeConfigSyncService()
        service.snapshots = [snapshotInfo("snap-1")]
        let store = ConfigSyncStore()
        var callbacks = 0
        store.onConfigChanged = { callbacks += 1 }
        store.bind(service, revision: UUID(), capabilities: ["config.snapshots"])
        await store.loadSnapshots()
        store.beginRestore(snapshotInfo("snap-1"))
        #expect(await store.confirmPending())
        #expect(callbacks == 1, "快照恢复后必须触发 onConfigChanged")
    }
}
