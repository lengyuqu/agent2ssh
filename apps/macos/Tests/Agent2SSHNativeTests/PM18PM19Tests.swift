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

private func davStatus(lastAction: String? = nil, lastSuccess: Bool? = nil,
                       lastMessage: String? = nil, bytes: Int? = nil) -> DesktopWebDavStatus {
    DesktopWebDavStatus(configured: true, enabled: true, lastAction: lastAction,
                        lastSuccess: lastSuccess, lastMessage: lastMessage,
                        lastSyncAt: lastAction == nil ? nil : "2026-12-21T12:00:00Z",
                        lastUploadedBytes: bytes, lastRemotePath: "agent2ssh/sync.json",
                        portableDigest: nil, syncState: "in_sync", syncSummary: "in sync")
}

private func davConfig(enabled: Bool = true, url: String = "https://dav.example/remote",
                       username: String? = "alice", remotePath: String = "agent2ssh/sync.json",
                       passwordConfigured: Bool = true, syncPasswordConfigured: Bool = true,
                       status: DesktopWebDavStatus? = nil) -> DesktopWebDavConfigView {
    DesktopWebDavConfigView(enabled: enabled, configured: !url.isEmpty && !remotePath.isEmpty,
                            url: url, username: username, remotePath: remotePath,
                            passwordConfigured: passwordConfigured,
                            syncPasswordConfigured: syncPasswordConfigured,
                            status: status ?? davStatus())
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

@MainActor
private final class FakeWebDavService: WebDavService {
    var current: DesktopWebDavConfigView
    var status: DesktopWebDavStatus
    var errors: [String: any Error] = [:]
    var replyGate: TestReplyGate?
    var calls: [String] = []
    var updateRequests: [DesktopWebDavUpdateRequest] = []
    var pushTargets: [DesktopWebDavTarget] = []
    var pushStatus = davStatus(lastAction: "upload", lastSuccess: true, bytes: 4096)
    var restoreIds: [String?] = []
    var pullResult = DesktopWebDavPullResult(id: "download-1", path: "/tmp/profile/webdav-downloads/download-1.backup",
                                             bytes: 2048, fileCount: 3, remotePath: "agent2ssh/sync.json")
    var restoreResult = DesktopWebDavRestoreResult(backupId: "sync-pre-cloud", fileCount: 3,
                                                   source: "remote", downloadId: nil,
                                                   remotePath: "agent2ssh/sync.json")

    init(config: DesktopWebDavConfigView = davConfig(), status: DesktopWebDavStatus = davStatus()) {
        self.current = config
        self.status = status
    }

    private func record(_ name: String) async throws {
        calls.append(name)
        await replyGate?.pause()
        if let error = errors[name] { throw error }
    }

    func config() async throws -> DesktopWebDavConfigView {
        try await record("config")
        return DesktopWebDavConfigView(enabled: current.enabled, configured: current.configured,
                                       url: current.url, username: current.username,
                                       remotePath: current.remotePath,
                                       passwordConfigured: current.passwordConfigured,
                                       syncPasswordConfigured: current.syncPasswordConfigured,
                                       status: status)
    }

    func update(_ request: DesktopWebDavUpdateRequest) async throws -> DesktopWebDavConfigView {
        updateRequests.append(request)
        try await record("update")
        let nextEnabled = request.enabled ?? current.enabled
        let nextURL = request.url ?? current.url
        let nextRemotePath = request.remotePath ?? current.remotePath
        let nextUsername: String? = request.username ?? current.username
        var passwordConfigured = current.passwordConfigured
        if request.clearPassword == true { passwordConfigured = false }
        if request.password != nil { passwordConfigured = true }
        var syncConfigured = current.syncPasswordConfigured
        if request.clearSyncPassword == true { syncConfigured = false }
        if request.syncPassword != nil { syncConfigured = true }
        current = DesktopWebDavConfigView(enabled: nextEnabled,
                                          configured: !nextURL.isEmpty && !nextRemotePath.isEmpty,
                                          url: nextURL, username: nextUsername,
                                          remotePath: nextRemotePath,
                                          passwordConfigured: passwordConfigured,
                                          syncPasswordConfigured: syncConfigured,
                                          status: status)
        return current
    }

    func test() async throws -> DesktopWebDavStatus {
        try await record("test")
        status = davStatus(lastAction: "test", lastSuccess: true, lastMessage: "ok")
        return status
    }

    func push(expected: DesktopWebDavTarget) async throws -> DesktopWebDavStatus {
        pushTargets.append(expected)
        try await record("push")
        status = pushStatus
        return status
    }

    func pull() async throws -> DesktopWebDavPullResult {
        try await record("pull")
        return pullResult
    }

    func restore(downloadId: String?, expected: DesktopWebDavTarget?) async throws -> DesktopWebDavRestoreResult {
        restoreIds.append(downloadId)
        try await record("restore")
        let source = downloadId == nil ? "remote" : "download"
        let result = DesktopWebDavRestoreResult(backupId: restoreResult.backupId,
                                                fileCount: restoreResult.fileCount,
                                                source: source, downloadId: downloadId,
                                                remotePath: restoreResult.remotePath)
        status = davStatus(lastAction: "restore", lastSuccess: true, lastMessage: "restored",
                           bytes: nil)
        return result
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
}

@Suite @MainActor
struct M14WebDavPaletteTests {
    private let capabilities: Set<String> = ["webdav.sync", "webdav.expected_target"]
    private let commandID = "tool:webdav-sync"

    private func workspace(_ service: FakeWebDavService,
                           capabilities: Set<String>? = nil) async -> Workspace {
        let workspace = Workspace()
        let supported = capabilities ?? self.capabilities
        workspace.seedForTest(capabilities: supported)
        workspace.webdav.bind(service, revision: workspace.hostRevision, capabilities: supported)
        await workspace.webdav.loadIfNeeded()
        return workspace
    }

    @Test func findsTheCommandAndRequiresTheExistingUploadConfirmation() async throws {
        let service = FakeWebDavService()
        let workspace = await workspace(service)
        let commands = PaletteModel.commands(for: workspace)
        for query in ["Sync now", "wEbDaV", "立即同步"] {
            #expect(PaletteSearch.filter(commands, query: query).contains { $0.id == commandID && $0.isEnabled })
        }
        #expect(!RemotePaletteModel.commands(for: workspace, query: "WebDAV").contains { $0.id == commandID })
        let command = try #require(commands.first { $0.id == commandID })
        guard case let .webDavSync(request) = command.destination else {
            throw ValidationError("Expected a WebDAV confirmation destination")
        }
        #expect(request.prepare(in: workspace))
        #expect(workspace.settingsSection == .configSync)
        let plan = try #require(workspace.webdav.pendingConfirmation)
        #expect(plan.message.contains("https://dav.example/remote"))
        #expect(plan.message.contains("alice"))
        #expect(plan.message.contains("agent2ssh/sync.json"))
        #expect(!request.prepare(in: workspace))
        #expect(workspace.webdav.pendingConfirmation?.id == plan.id)
        workspace.webdav.cancelConfirmation(id: plan.id)
        #expect(service.pushTargets.isEmpty && service.updateRequests.isEmpty)
        #expect(request.prepare(in: workspace))
        let next = try #require(workspace.webdav.pendingConfirmation)
        #expect(await workspace.webdav.confirmPending(id: plan.id) == false)
        #expect(await workspace.webdav.confirmPending(id: next.id))
        #expect(service.pushTargets == [DesktopWebDavTarget(service.current)])
        #expect(workspace.webdav.actionNotice != nil)
    }

    @Test func checksDirtyDisabledUnavailableAndStaleWorkspaces() async throws {
        let service = FakeWebDavService()
        let workspace = await workspace(service)
        let request = WebDavPaletteRequest(workspace)
        workspace.webdav.setRemotePath("edited/backup.json")
        #expect(!request.prepare(in: workspace))
        #expect(workspace.webdav.draftRemotePath == "edited/backup.json" && workspace.webdav.formDirty)
        #expect(workspace.webdav.pendingConfirmation == nil && service.updateRequests.isEmpty)

        let unavailable = await self.workspace(FakeWebDavService(), capabilities: ["webdav.sync"])
        #expect(!WebDavPaletteRequest(unavailable).prepare(in: unavailable))
        let unbound = await self.workspace(FakeWebDavService(), capabilities: [])
        #expect(!WebDavPaletteRequest(unbound).prepare(in: unbound))
        let disabled = await self.workspace(FakeWebDavService(config: davConfig(enabled: false)))
        #expect(!WebDavPaletteRequest(disabled).prepare(in: disabled))
        let other = await self.workspace(FakeWebDavService())
        #expect(!request.prepare(in: other))
        let stale = WebDavPaletteRequest(other)
        other.seedForTest(capabilities: capabilities)
        #expect(!stale.prepare(in: other))
    }

    @Test func savingAndChangingTheTargetBlockTheCapturedAction() async throws {
        let service = FakeWebDavService()
        let workspace = await workspace(service)
        let request = WebDavPaletteRequest(workspace)
        let gate = TestReplyGate()
        defer { gate.release() }
        service.replyGate = gate
        let save = Task { await workspace.webdav.save() }
        try await gate.waitForRequest()
        #expect(workspace.webdav.busy == .saving)
        #expect(!request.prepare(in: workspace))
        #expect(workspace.webdav.pendingConfirmation == nil)
        gate.release()
        #expect(await save.value)

        service.current = davConfig(remotePath: "external/backup.json")
        await workspace.webdav.loadConfig()
        #expect(!request.prepare(in: workspace))
        #expect(service.pushTargets.isEmpty)
        #expect(WebDavPaletteRequest(workspace).prepare(in: workspace))
        #expect(workspace.webdav.pendingConfirmation?.message.contains("external/backup.json") == true)
    }

    @Test func failedUploadStatusDoesNotShowSuccess() async throws {
        let service = FakeWebDavService()
        service.pushStatus = davStatus(lastAction: "upload", lastSuccess: false, lastMessage: "fixture error")
        let workspace = await workspace(service)
        #expect(WebDavPaletteRequest(workspace).prepare(in: workspace))
        #expect(await workspace.webdav.confirmPending())
        #expect(service.pushTargets.count == 1)
        #expect(workspace.webdav.actionNotice == nil)
        #expect(workspace.webdav.actionError == "fixture error")
        #expect(workspace.webdav.status?.lastSuccess == false)
    }
}

// MARK: - PM19 WebDavStore

@Suite @MainActor struct PM19WebDavStoreTests {
    private func boundStore(_ service: FakeWebDavService,
                            capabilities: Set<String> = ["webdav.sync", "webdav.expected_target"],
                            revision: UUID = UUID()) -> WebDavStore {
        let store = WebDavStore()
        store.bind(service, revision: revision, capabilities: capabilities)
        return store
    }

    @Test func oldDaemonWithoutCapabilityHidesWebDAV() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service, capabilities: [])
        #expect(store.supportsWebDAV == false)
        await store.loadIfNeeded()
        #expect(service.calls.isEmpty)
    }

    @Test func loadPopulatesDraftButNeverEchoesSecrets() async throws {
        let service = FakeWebDavService(config: davConfig(passwordConfigured: true,
                                                         syncPasswordConfigured: true))
        let store = boundStore(service)
        await store.loadConfig()
        #expect(service.calls == ["config"])
        #expect(store.draftURL == "https://dav.example/remote")
        #expect(store.draftUsername == "alice")
        #expect(store.draftPassword == "", "已保存密码不得回显")
        #expect(store.draftSyncPassword == "", "已保存加密口令不得回显")
        #expect(store.hasSavedPassword)
        #expect(store.hasSavedSyncPassword)
        #expect(store.formDirty == false)
    }

    @Test func refreshDoesNotDiscardUnsavedEdits() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        store.setURL("https://other.example/dav")
        store.setUsername("bob")
        store.setRemotePath("backup/a2s.json")
        store.setPassword("typed-secret")
        store.setSyncPassword("typed-sync")
        #expect(store.formDirty)
        await store.loadConfig(force: true)
        #expect(store.draftURL == "https://other.example/dav")
        #expect(store.draftUsername == "bob")
        #expect(store.draftRemotePath == "backup/a2s.json")
        #expect(store.draftPassword == "typed-secret")
        #expect(store.draftSyncPassword == "typed-sync")
        #expect(store.formDirty, "刷新不能清除未保存标记")
    }

    @Test func saveRetainReplaceClearSemantics() async throws {
        let service = FakeWebDavService(config: davConfig(passwordConfigured: true,
                                                         syncPasswordConfigured: true))
        let store = boundStore(service)
        await store.loadConfig()

        // Blank secrets are omitted so the daemon keeps them.
        store.setUsername("alice2")
        #expect(await store.save())
        let retained = try #require(service.updateRequests.last)
        #expect(retained.password == nil)
        #expect(retained.syncPassword == nil)
        #expect(retained.clearPassword == nil)
        #expect(retained.clearSyncPassword == nil)
        #expect(retained.username == "alice2")
        #expect(store.hasSavedPassword, "留空保留：密码仍应已配置")
        #expect(store.formDirty == false)
        #expect(store.draftPassword == "")

        // Replacement.
        store.setPassword("new-secret")
        store.setSyncPassword("new-sync")
        #expect(await store.save())
        let replaced = try #require(service.updateRequests.last)
        #expect(replaced.password == "new-secret")
        #expect(replaced.syncPassword == "new-sync")
        #expect(store.draftPassword == "", "保存成功后不回显/保留明文输入")
        #expect(store.draftSyncPassword == "")

        // Clearing the sync passphrase while enabled is refused before any
        // request (the daemon would reject `enabled: true` without it).
        store.setClearSyncPassword(true)
        #expect(await store.save() == false)
        #expect(store.actionError?.contains("已启用同步时不能清除") == true)
        #expect(service.updateRequests.count == 2)

        // Explicit clear (with sync disabled, as the contract requires).
        store.setEnabled(false)
        store.setClearPassword(true)
        #expect(await store.save())
        let cleared = try #require(service.updateRequests.last)
        #expect(cleared.enabled == false)
        #expect(cleared.password == nil)
        #expect(cleared.clearPassword == true)
        #expect(cleared.clearSyncPassword == true)
        #expect(cleared.syncPassword == nil)
    }

    @Test func validationRefusalsSendNoRequest() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        store.setURL("ftp://dav.example/x")
        #expect(await store.save() == false)
        #expect(store.actionError?.contains("http/https") == true)

        store.setURL("https://dav.example/x?token=1")
        #expect(await store.save() == false)
        #expect(service.updateRequests.isEmpty)

        store.setURL("https://dav.example/x")
        store.setPassword("a")
        store.setClearPassword(true)
        #expect(await store.save() == false)
        #expect(store.actionError?.contains("同时") == true)
        #expect(service.updateRequests.isEmpty)
    }

    @Test func lockedVaultConflictKeepsDraftAndConfig() async throws {
        let service = FakeWebDavService()
        service.errors["update"] = DaemonError(message: "credential store is locked", status: 409, kind: .response)
        let store = boundStore(service)
        await store.loadConfig()
        store.setURL("https://changed.example/dav")
        store.setPassword("secret")
        #expect(await store.save() == false)
        #expect(store.actionError?.contains("凭据库已锁定") == true)
        #expect(store.config?.url == "https://dav.example/remote", "409 必须整体不保存")
        #expect(store.draftURL == "https://changed.example/dav", "未保存编辑必须保留")
        #expect(store.formDirty)
        #expect(service.updateRequests.count == 1)
    }

    @Test func lostSaveReplyDoesNotResend() async throws {
        let service = FakeWebDavService()
        service.errors["update"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = boundStore(service)
        await store.loadConfig()
        store.setPassword("secret")
        #expect(await store.save() == false)
        #expect(service.updateRequests.count == 1, "回复丢失不得自动重发")
        #expect(store.actionNotice?.contains("待确认") == true)
        #expect(store.formDirty, "结果未知时保留草稿供用户核对")
    }

    @Test func incompleteTargetDoesNotRecordAFailedConnectionAttempt() async {
        for config in [davConfig(enabled: false, url: ""), davConfig(remotePath: "")] {
            let service = FakeWebDavService(config: config)
            let store = boundStore(service)
            await store.loadConfig()
            await store.testConnection()
            #expect(service.calls == ["config"])
            #expect(store.actionError == L("WebDAV 配置不完整，请先保存 URL 与远端路径。"))
            #expect(store.busy == nil)
        }
    }

    @Test func testConnectionRefusedWhileDirty() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        store.setURL("https://changed.example/dav")
        await store.testConnection()
        #expect(service.calls.filter { $0 == "test" }.isEmpty)
        #expect(store.actionError?.contains("先保存") == true)
    }

    @Test func oldServiceCannotAcceptUnboundRemoteWrites() async {
        let service = FakeWebDavService()
        let store = boundStore(service, capabilities: ["webdav.sync"])
        await store.loadConfig()
        store.beginPush()
        #expect(store.pendingConfirmation == nil)
        store.beginRestoreRemote()
        #expect(store.pendingConfirmation == nil)
        #expect(await store.confirmPending() == false)
        #expect(!service.calls.contains("push") && !service.calls.contains("restore"))
    }

    @Test func refreshedTargetInvalidatesAnOpenConfirmation() async {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        store.beginPush()
        #expect(store.pendingConfirmation?.message.contains("alice") == true)
        service.current = davConfig(username: "changed")
        await store.loadConfig()
        #expect(await store.confirmPending() == false)
        #expect(!service.calls.contains("push"))
    }

    @Test func pushRequiresFrozenConfirmationAndIsSingleFlight() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        store.beginPush()
        #expect(store.pendingConfirmation?.kind == .push)
        #expect(service.calls.filter { $0 == "push" }.isEmpty)
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)
        #expect(service.calls.filter { $0 == "push" }.isEmpty, "取消上传零请求")

        let gate = TestReplyGate()
        defer { gate.release() }
        service.replyGate = gate
        store.beginPush()
        let run = Task { await store.confirmPending() }
        try await gate.waitForRequest()
        #expect(store.busy == .pushing)
        store.beginPush()
        #expect(store.pendingConfirmation == nil, "写进行中不得开始新的确认")
        #expect(await store.confirmPending() == false)
        gate.release()
        let confirmed = await run.value
        #expect(confirmed)
        #expect(store.busy == nil)
        #expect(service.calls.filter { $0 == "push" }.count == 1)
        #expect(store.status?.lastAction == "upload")
        #expect(store.actionNotice?.contains("已上传加密备份") == true)
    }

    @Test func pullNeverRestoresAndRestoreUsesFrozenDownloadId() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        var configChanges = 0
        store.onConfigChanged = { configChanges += 1 }
        await store.loadConfig()
        await store.pullBackup()
        #expect(service.calls.filter { $0 == "pull" }.count == 1)
        #expect(service.calls.filter { $0 == "restore" }.isEmpty, "下载不能覆盖本地配置")
        #expect(service.calls.filter { $0 == "update" }.isEmpty)
        #expect(store.lastPull?.id == "download-1")
        #expect(store.downloads.map(\.id) == ["download-1"])
        #expect(store.actionNotice?.contains("本地配置未被修改") == true)
        #expect(store.config?.url == "https://dav.example/remote", "下载不得改动配置")

        let download = try #require(store.lastPull)
        store.beginRestoreDownload(download)
        #expect(store.pendingConfirmation?.kind == .restoreDownload(download))
        #expect(await store.confirmPending())
        #expect(service.restoreIds == ["download-1"])
        #expect(store.lastRestore?.source == "download")
        #expect(store.lastRestore?.backupId == "sync-pre-cloud")
        #expect(configChanges == 1, "恢复后必须重新读取配置")
        #expect(store.actionNotice?.contains("sync-pre-cloud") == true)

        // Remote restore sends no download id.
        store.beginRestoreRemote()
        #expect(await store.confirmPending())
        #expect(service.restoreIds == ["download-1", nil])
        #expect(store.lastRestore?.source == "remote")
    }

    @Test func restoreCancelSendsNothingAndInstanceChangeResets() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        await store.pullBackup()
        store.beginRestoreRemote()
        store.cancelConfirmation()
        #expect(await store.confirmPending() == false)
        #expect(service.restoreIds.isEmpty)

        store.beginRestoreRemote()
        #expect(store.pendingConfirmation != nil)
        store.setURL("https://typed.example/dav")
        let newService = FakeWebDavService()
        store.bind(newService, revision: UUID(), capabilities: ["webdav.sync"])
        #expect(store.pendingConfirmation == nil)
        #expect(store.config == nil)
        #expect(store.draftURL == "", "实例变化后旧实例的草稿不得沿用")
        #expect(store.downloads.isEmpty)
        #expect(await store.confirmPending() == false)
        #expect(newService.calls.isEmpty)
    }

    @Test func busySaveBlocksSecondPress() async throws {
        let service = FakeWebDavService()
        let store = boundStore(service)
        await store.loadConfig()
        let gate = TestReplyGate()
        defer { gate.release() }
        service.replyGate = gate
        store.setURL("https://a.example/dav")
        let first = Task { await store.save() }
        try await gate.waitForRequest()
        #expect(service.calls.filter { $0 == "update" }.count == 1)
        #expect(store.busy == .saving)
        #expect(await store.save() == false)
        gate.release()
        #expect(await first.value)
        #expect(service.updateRequests.count == 1)
    }

    @Test func daemonDecodesDesktopWebDavModels() throws {
        let view = try Daemon.decode(DesktopWebDavConfigView.self, from: Data("""
        {"enabled":false,"configured":false,"url":"","username":null,
         "remote_path":"agent2ssh/agent2ssh-sync.json","password_configured":false,
         "sync_password_configured":false,
         "status":{"configured":false,"enabled":false,"last_action":null,"last_success":null,
           "last_message":null,"last_sync_at":null,"last_uploaded_bytes":null,
           "last_remote_path":"agent2ssh/agent2ssh-sync.json","portable_digest":null,
           "sync_state":"unknown","sync_summary":"not configured"}}
        """.utf8))
        #expect(view.remotePath == "agent2ssh/agent2ssh-sync.json")
        #expect(view.username == nil)
        #expect(view.status.lastAction == nil)
        #expect(view.status.resultTitle == "尚无结果")
        #expect(view.status.timeDisplay == "—")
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
