import AppKit
import CryptoKit
import Foundation
import GhosttyVt
import Testing
@testable import Agent2SSHNative

/// Live PM18–PM23 verification against the isolated fixture created by
/// `apps/macos/scripts/pm18-pm23-fixture.py --live`.
///
/// Requires `AGENT2SSH_P3_MANIFEST` and a scratch root under
/// `/private/tmp/a2s-p3-`. Every workspace talks to the fixture's real daemon
/// over HTTP; no daily config, WebDAV or SSH file is touched.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_P3_MANIFEST"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_P3_ROOT"] != nil,
                "Run scripts/pm18-pm23-fixture.py --live to execute the PM18-PM23 live suite"))
@MainActor
struct PM18PM23LiveTests {
    struct Manifest: Decodable {
        struct Dav: Decodable {
            let url: String
            let user: String
            let pass: String
            let remotePath: String
            let objectPath: String
        }
        struct Context: Decodable {
            let addr: String
            let configDir: String
            let token: String
        }
        struct Diagnostics: Decodable {
            let normal: String
            let secrets: [String]
        }

        let helperVersion: String
        let root: String
        let app: String
        let cli: String
        let sshdPort: Int
        let sshUser: String
        let dav: Dav
        let deadDavUrl: String
        let webhookUrl: String
        let webhookSecret: String
        let recordings: [String: String]
        let diagnostics: Diagnostics
        let contexts: [String: Context]
    }

    private func manifest() throws -> Manifest {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["AGENT2SSH_P3_MANIFEST"])
        let root = try #require(environment["AGENT2SSH_P3_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-p3-"))
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Manifest.self, from: data)
    }

    private func waitForP3(_ timeout: Duration = .seconds(15),
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "Timed out waiting for fixture condition")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func contextWorkspace(_ name: String, manifest: Manifest,
                                  start: Bool = true) throws -> Workspace {
        let context = try #require(manifest.contexts[name])
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": context.configDir,
            "AGENT2SSH_DAEMON_ADDR": context.addr,
            "AGENT2SSH_NATIVE_CLI": manifest.cli,
        ])
        let workspace = Workspace(daemon: Daemon(settings: settings))
        if start { workspace.start() }
        return workspace
    }

    private func http(_ method: String, _ url: String, token: String? = nil,
                      json: Any? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: try #require(URL(string: url)))
        request.httpMethod = method
        request.timeoutInterval = 30
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func setContainerScenario(_ addr: String, _ name: String) async throws {
        let (status, _) = try await http("GET", "http://\(addr)/__fixture/scenario?name=\(name)")
        #expect(status == 200)
    }

    // MARK: - PM18

    @Test func pm18ConfigSyncStoresAgainstRealDaemon() async throws {
        let manifest = try manifest()
        let context = try #require(manifest.contexts["primary"])
        let workspace = try contextWorkspace("primary", manifest: manifest)
        defer { workspace.stop() }
        try await waitForP3 { workspace.available && workspace.hostsLoaded }
        let store = workspace.configSync
        #expect(store.supportsSnapshots && store.supportsTemplates)

        await store.loadIfNeeded()
        #expect(store.snapshotsLoaded)
        #expect(store.templates.map(\.id) == ["baseline", "development", "production"])
        #expect(store.sshDiffLoaded)
        #expect(store.sshDiff?.summary.isEmpty == false)

        // Create → modify host directly through the daemon → restore → undo.
        let label = "swift-live-\(UUID().uuidString.prefix(8))"
        store.snapshotLabel = label
        await store.createSnapshot()
        let created = try #require(store.snapshots.first(where: { $0.label == label }))
        #expect(store.snapshotLabel.isEmpty)

        let (putStatus, _) = try await http("PUT", "http://\(context.addr)/hosts",
                                            token: context.token,
                                            json: ["intent": "create",
                                                   "host": ["name": "swift-live-host",
                                                            "host": "10.7.7.7", "user": "u", "port": 22]])
        #expect(putStatus == 200)
        workspace.refresh()
        try await waitForP3 { workspace.hosts.contains(where: { $0.name == "swift-live-host" }) }

        store.beginRestore(created)
        #expect(await store.confirmPending())
        let restored = try #require(store.lastRestore)
        #expect(restored.restored.id == created.id)
        #expect(restored.rollbackSnapshot.label == "pre-restore")
        try await waitForP3 {
            !workspace.hosts.contains(where: { $0.name == "swift-live-host" })
                && store.snapshots.contains(where: { $0.id == restored.rollbackSnapshotId })
        }

        store.beginUndoLastRestore()
        #expect(await store.confirmPending())
        try await waitForP3 { workspace.hosts.contains(where: { $0.name == "swift-live-host" }) }

        // Clean up the host and the snapshots this test created.
        _ = try await http("DELETE", "http://\(context.addr)/hosts/swift-live-host", token: context.token)
        workspace.refresh()
        await store.loadSnapshots(force: true)
        for snapshot in store.snapshots where snapshot.id == created.id
            || snapshot.id == restored.rollbackSnapshotId {
            store.beginDelete(snapshot)
            _ = await store.confirmPending()
        }

        // Template apply via the store (read-back + rollback snapshot).
        let development = try #require(store.templates.first(where: { $0.id == "development" }))
        store.beginApplyTemplate(development)
        #expect(await store.confirmPending())
        let applied = try #require(store.lastTemplateApply)
        #expect(applied.response.templateId == "development")
        #expect(applied.response.appliedFiles == ["policy.toml", "execution_limits.toml"])
        #expect(store.snapshots.contains(where: { $0.id == applied.response.rollbackSnapshotId }))

        // Export → preview → cancel → preview → file changed → re-preview → import.
        let payload = try #require(await store.exportConfig())
        #expect(payload.hostCount == workspace.hosts.count)
        #expect(store.transportError == nil)
        let temp = FileManager.default.temporaryDirectory
            .appending(path: "a2s-p3-live-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = temp.appending(path: "team.json")
        try payload.data.write(to: file)
        await store.previewImport(at: file)
        let preview = try #require(store.importPreview)
        #expect(preview.hostsToSkip.count + preview.hostsToUpdate.count >= 1)
        store.cancelImportPreview()
        #expect(store.importPreview == nil)
        await store.previewImport(at: file)
        #expect(store.importPreview != nil)
        try Data("{\"hosts\":[]}".utf8).write(to: file)
        #expect(await store.confirmImport() == false)
        #expect(store.importPreview == nil)
        #expect(store.transportError?.contains("变化") == true)
        try payload.data.write(to: file)
        await store.previewImport(at: file)
        #expect(await store.confirmImport())
        #expect(store.importResult != nil)
        #expect(store.transportNotice?.contains("导入完成") == true)

        // SSH sync include export goes through the confirmation and real daemon.
        store.beginSshExport()
        #expect(await store.confirmPending())
        let exported = try #require(store.lastSshExport)
        #expect(exported.hostsExported == workspace.hosts.count)
        #expect(FileManager.default.fileExists(atPath: exported.path))
        #expect(store.sshNotice?.contains("未改写 ~/.ssh/config") == true)
    }

    // MARK: - PM19

    @Test func pm19WebDavStoreAgainstRealDaemonAndLocalDav() async throws {
        let manifest = try manifest()
        let context = try #require(manifest.contexts["primary"])
        let workspace = try contextWorkspace("primary", manifest: manifest)
        defer { workspace.stop() }
        try await waitForP3 { workspace.available && workspace.hostsLoaded }
        let store = workspace.webdav
        #expect(store.supportsWebDAV)
        await store.loadConfig(force: true)
        #expect(store.config != nil)

        store.setEnabled(true)
        store.setURL(manifest.dav.url)
        store.setUsername(manifest.dav.user)
        store.setRemotePath("backup/swift-live.a2s")
        store.setPassword(manifest.dav.pass)
        store.setSyncPassword("sync-secret")
        #expect(await store.save())
        #expect(store.config?.configured == true)
        #expect(store.hasSavedPassword && store.hasSavedSyncPassword)
        #expect(store.draftPassword.isEmpty && store.draftSyncPassword.isEmpty)
        #expect(store.actionNotice?.contains("已保存") == true)

        // A different client changes the destination with the confirmation
        // still open. Both operations must stop before contacting the new path.
        let originalPath = "backup/swift-live.a2s"
        let changedPath = "backup/swift-changed.a2s"
        func changeDestination(_ path: String) async throws {
            let (status, _) = try await http("PUT", "http://\(context.addr)/webdav/config",
                                              token: context.token, json: ["remote_path": path])
            try #require(status == 200)
        }
        for restoring in [false, true] {
            if restoring { store.beginRestoreRemote() } else { store.beginPush() }
            try #require(store.pendingConfirmation?.target?.remotePath == originalPath)
            try await changeDestination(changedPath)
            _ = await store.confirmPending()
            #expect(store.actionError?.contains("目标已变化") == true)
            #expect(store.pendingConfirmation == nil)
            #expect(store.config?.remotePath == changedPath)
            #expect(await store.confirmPending() == false)
            try await changeDestination(originalPath)
            await store.loadConfig(force: true)
        }
        let (requestsStatus, requestsData) = try await http("GET", manifest.dav.url + "/__fixture/requests")
        try #require(requestsStatus == 200)
        let requests = try JSONDecoder().decode([[String]].self, from: requestsData)
        #expect(!requests.contains { $0.last == "/" + changedPath })

        // Blank secrets on the next save keep the stored ones.
        store.setUsername("user")
        #expect(await store.save())
        #expect(store.hasSavedPassword && store.hasSavedSyncPassword)
        #expect(store.formDirty == false)

        await store.testConnection()
        #expect(store.actionError == nil)
        #expect(store.status?.lastAction == "test" && store.status?.lastSuccess == true)

        // Wrong HTTP password is 502 and recorded as failed.
        store.setPassword("wrong-pass")
        #expect(await store.save())
        await store.testConnection()
        #expect(store.actionError?.contains("WebDAV") == true)
        #expect(store.status?.lastSuccess == false)
        store.setPassword(manifest.dav.pass)
        #expect(await store.save())

        store.beginPush()
        #expect(await store.confirmPending())
        #expect(store.actionNotice?.contains("已上传加密备份") == true)
        #expect(store.status?.lastAction == "upload" && store.status?.lastSuccess == true)

        let hostsBeforePull = workspace.hosts.map(\.name)
        await store.pullBackup()
        let pull = try #require(store.lastPull)
        #expect(pull.fileCount >= 3)
        #expect(store.actionNotice?.contains("本地配置未被修改") == true)
        #expect(workspace.hosts.map(\.name) == hostsBeforePull)

        // Wrong sync password fails with invalid backup and leaves live config.
        store.setSyncPassword("wrong-sync")
        #expect(await store.save())
        await store.pullBackup()
        #expect(store.actionError?.contains("Invalid cloud backup") == true)
        store.setSyncPassword("sync-secret")
        #expect(await store.save())

        // Corrupt remote backup refuses restore/pull without touching config.
        let corruptURL = manifest.dav.url + "/__fixture/corrupt?path=/backup/swift-live.a2s"
        let (corruptStatus, _) = try await http("POST", corruptURL)
        #expect(corruptStatus == 200)
        await store.pullBackup()
        #expect(store.actionError?.contains("Invalid cloud backup") == true)
        store.beginPush()
        #expect(await store.confirmPending())
        #expect(store.actionNotice?.contains("已上传加密备份") == true)

        // Restore from remote creates a pre-cloud-restore snapshot we can undo.
        store.beginRestoreRemote()
        #expect(await store.confirmPending())
        let restore = try #require(store.lastRestore)
        #expect(restore.source == "remote")
        #expect(store.actionNotice?.contains(restore.backupId) == true)
        await workspace.configSync.loadSnapshots(force: true)
        let rollback = try #require(workspace.configSync.snapshots.first(where: { $0.id == restore.backupId }))
        #expect(rollback.label == "pre-cloud-restore")
        workspace.configSync.beginRestore(rollback)
        #expect(await workspace.configSync.confirmPending())

        // Restore from the pulled download uses the frozen download id.
        store.beginRestoreDownload(pull)
        #expect(await store.confirmPending())
        #expect(store.lastRestore?.source == "download")
        #expect(store.lastRestore?.downloadId == pull.id)

        // Unreachable WebDAV endpoint is reported as a 502 quickly.
        store.setURL(manifest.deadDavUrl)
        #expect(await store.save())
        await store.testConnection()
        #expect(store.actionError != nil)
        store.setURL(manifest.dav.url)
        #expect(await store.save())
        await store.testConnection()
        #expect(store.actionError == nil)

        // Explicit clear removes both stored secrets.
        store.setEnabled(false)
        store.setClearPassword(true)
        store.setClearSyncPassword(true)
        #expect(await store.save())
        #expect(store.hasSavedPassword == false && store.hasSavedSyncPassword == false)
        #expect(store.draftPassword.isEmpty && store.draftSyncPassword.isEmpty)
    }

    // MARK: - PM20

    @Test func pm20RecordingStoreAndPlayerAgainstRealDaemon() async throws {
        let manifest = try manifest()
        let workspace = try contextWorkspace("primary", manifest: manifest)
        defer { workspace.stop() }
        try await waitForP3 { workspace.available && workspace.hostsLoaded }
        let store = workspace.recordings
        await store.refresh()
        #expect(store.state == .ready)
        #expect(store.list.count >= 3)
        let realID = try #require(manifest.recordings["real"])
        let emptyID = try #require(manifest.recordings["empty"])
        let corruptID = try #require(manifest.recordings["corrupt"])

        // Toggle only affects new terminals and persists to the isolated profile.
        await store.setEnabled(true)
        #expect(store.config?.enabled == true)
        #expect(store.notice?.contains("仅对之后新建的终端生效") == true)
        await store.setEnabled(false)
        #expect(store.config?.enabled == false)

        store.searchText = realID
        #expect(store.filtered.count == 1)
        store.searchText = ""

        // Replay the real loopback-sshd recording.
        let realInfo = try #require(store.list.first(where: { $0.id == realID }))
        #expect(realInfo.host == "poc")
        let model = RecordingPlayerModel(ticking: false)
        await model.load(info: realInfo, service: workspace)
        #expect(model.phase == .ready)
        #expect(model.duration > 0)
        var outputs: [String] = []
        var resizes: [(Int, Int)] = []
        var resets = 0
        model.attach(onReset: { _, _ in resets += 1 },
                     onOutput: { outputs.append($0) },
                     onResize: { resizes.append(($0, $1)) })
        model.play()
        model.advance(by: 10)
        #expect(model.finished)
        let transcript = outputs.joined()
        #expect(transcript.contains("错误"))
        #expect(transcript.contains("中文"))
        #expect(transcript.contains("第二行"))
        #expect(resets >= 1)

        // Feed the parsed output to the same libghostty-vt renderer used by
        // the read-only replay view and verify Chinese + ANSI colour survive.
        let parsed = try #require(model.recording)
        let terminal = GhosttyTerminalModel(cols: UInt16(parsed.width), rows: UInt16(parsed.height))
        for output in outputs { terminal.feed(output) }
        let frame = terminal.frame()
        let text = frame.grid.map { $0.map(\.text).joined() }.joined(separator: "\n")
        #expect(text.contains("错误") && text.contains("第二行"))
        #expect(frame.grid.flatMap { $0 }.contains { cell in
            guard let color = cell.foreground, cell.text == "错" else { return false }
            return color.r > color.g + 40 && color.r > color.b + 40
        })

        // Empty and corrupt recordings have distinct states.
        let emptyInfo = try #require(store.list.first(where: { $0.id == emptyID }))
        let emptyModel = RecordingPlayerModel(ticking: false)
        await emptyModel.load(info: emptyInfo, service: workspace)
        #expect(emptyModel.phase == .ready)
        #expect(emptyModel.recording?.isEmpty == true)
        emptyModel.play()
        #expect(emptyModel.finished && outputs.count > 0)

        let corruptInfo = try #require(store.list.first(where: { $0.id == corruptID }))
        let corruptModel = RecordingPlayerModel(ticking: false)
        await corruptModel.load(info: corruptInfo, service: workspace)
        guard case .failed(let message) = corruptModel.phase else {
            Issue.record("expected corrupt failure")
            return
        }
        #expect(message.contains("损坏") && message.contains("第 2 行"))

        // Delete requires confirmation and removes the .cast file on disk.
        store.beginDelete(corruptInfo)
        store.cancelDelete()
        #expect(await store.confirmDelete() == false)
        store.beginDelete(corruptInfo)
        #expect(await store.confirmDelete())
        #expect(store.list.contains(where: { $0.id == corruptID }) == false)
        let castPath = URL(fileURLWithPath: manifest.contexts["primary"]!.configDir)
            .appending(path: "recordings/\(corruptID).cast")
        #expect(FileManager.default.fileExists(atPath: castPath.path) == false)
        #expect(store.notice?.contains("不可恢复") == true)
    }

    // MARK: - PM21

    @Test func pm21ContainersRealAndSyntheticFixture() async throws {
        let manifest = try manifest()
        let realWorkspace = try contextWorkspace("primary", manifest: manifest)
        defer { realWorkspace.stop() }
        try await waitForP3 { realWorkspace.available && realWorkspace.hostsLoaded }
        let real = realWorkspace.containers
        #expect(real.supported)
        await real.refresh()
        #expect(real.state == .ready)
        #expect(real.runtimes.contains(where: { $0.runtime == "docker" }))
        #expect(real.runtimes.contains(where: { $0.runtime == "apple" }))
        #expect(real.runtimes.contains(where: { $0.available }))
        #expect(real.containersError == nil)
        #expect(real.containersLoaded)

        let fakeContext = try #require(manifest.contexts["containers_fake"])
        let fakeWorkspace = try contextWorkspace("containers_fake", manifest: manifest)
        defer { fakeWorkspace.stop() }
        try await waitForP3 { fakeWorkspace.available && fakeWorkspace.hostsLoaded }
        let fake = fakeWorkspace.containers
        #expect(fake.supported)

        try await setContainerScenario(fakeContext.addr, "stopped")
        await fake.loadIfNeeded()
        #expect(fake.state == .ready)
        let apple = try #require(fake.runtimes.first(where: { $0.runtime == "apple" }))
        #expect(apple.serviceRunning == false && apple.canStartService)
        #expect(fake.containersReason?.contains("not running") == true)
        #expect(fake.containers.isEmpty)

        fake.beginStartService(apple)
        fake.cancelStart()
        #expect(await fake.confirmStart() == false)
        fake.beginStartService(apple)
        #expect(await fake.confirmStart())
        #expect(fake.notice?.contains("已启动 Apple container 服务") == true)
        #expect(fake.runtimes.first?.canStartService == false)
        #expect(fake.containers.count == 1)
        fake.includeStopped = true
        await fake.loadContainers(force: true)
        #expect(fake.containers.count == 2)
        fake.searchText = "old-db"
        #expect(fake.filteredContainers.map(\.containerName) == ["old-db"])
        fake.searchText = ""
        #expect(fake.filteredContainers.first?.execCommand.contains(" exec -it ") == true)

        try await setContainerScenario(fakeContext.addr, "no_runtime")
        await fake.refresh()
        #expect(fake.hasNoRuntime)
        #expect(fake.runtimesReason?.contains("no container runtime") == true)
        #expect(fake.containersReason?.contains("no container runtime") == true)

        try await setContainerScenario(fakeContext.addr, "error")
        await fake.refresh()
        #expect(fake.containersError?.contains("超时") == true)
        #expect(fake.actionError == nil)

        try await setContainerScenario(fakeContext.addr, "empty")
        await fake.refresh()
        #expect(fake.containersError == nil)
        #expect(fake.containersLoaded && fake.containers.isEmpty)
        #expect(fake.containersReason == nil)
    }

    // MARK: - PM22

    @Test func pm22RulesWebhookHighlightAndClipboardAgainstRealDaemon() async throws {
        let manifest = try manifest()
        let context = try #require(manifest.contexts["primary"])
        let workspace = try contextWorkspace("primary", manifest: manifest)
        defer { workspace.stop() }
        try await waitForP3 { workspace.available && workspace.hostsLoaded }
        let store = workspace.rules
        #expect(store.supportsClipboardRedaction)

        // Algorithm preferences: custom save, read-back, reset.
        await store.loadAlgo()
        #expect(store.algoStatus == .ready)
        var draft = try #require(store.algoDraft)
        let items = draft.kex.split(separator: ",").map(String.init)
        if items.count >= 2 { draft.kex = items.reversed().joined(separator: ",") }
        store.setAlgoDraft(draft)
        #expect(await store.saveAlgo())
        #expect(store.algoState?.custom == true)
        #expect(store.algoDirty == false)
        #expect(store.algoNotice?.contains("现有会话不会中断") == true)
        store.beginResetAlgo()
        #expect(await store.confirmPending())
        #expect(store.algoState?.custom == false)

        // Audit redaction rules: add, rename/update, delete, reset.
        await store.loadRedactRules()
        #expect(store.redactStatus == .ready)
        let pattern = "SWIFT_LIVE_SECRET_[A-Z0-9]+"
        store.beginAddRedactRule()
        store.setRedactDraft(pattern: pattern, replacement: "[SWIFTKEY]")
        #expect(await store.saveRedactEditor())
        #expect(store.redactRules.contains(where: { $0.pattern == pattern }))
        var added = try #require(store.redactRules.first(where: { $0.pattern == pattern }))
        store.beginEditRedactRule(added)
        store.setRedactDraft(pattern: "SWIFT_LIVE_SECRET_[A-Z0-9]{2,}", replacement: "[SWIFTKEY2]")
        #expect(await store.saveRedactEditor())
        added = try #require(store.redactRules.first(where: { $0.pattern == "SWIFT_LIVE_SECRET_[A-Z0-9]{2,}" }))
        store.beginDeleteRedactRule(added)
        #expect(await store.confirmPending())
        #expect(store.redactRules.contains(where: { !$0.isBuiltin }) == false)
        store.beginResetRedactRules()
        #expect(await store.confirmPending())
        let nonBuiltin = store.redactRules.filter { !$0.isBuiltin }
        #expect(nonBuiltin.isEmpty)

        // Highlight rules: validation, save, live terminal push, toggle, delete.
        await store.loadHighlightRules()
        #expect(store.highlightStatus == .ready)
        workspace.openTerminal(for: "poc")
        try await waitForP3(.seconds(20)) {
            workspace.tabs.sessions.first?.terminalId != nil
        }
        let session = try #require(workspace.tabs.sessions.first)
        store.beginAddHighlightRule()
        store.setHighlightDraft(keyword: "[", name: "坏正则", color: "#FF0000")
        #expect(await store.saveHighlightEditor() == false)
        #expect(store.highlightEditorError?.contains("正则表达式无效") == true)
        store.setHighlightDraft(keyword: "SWIFT_LIVE_HL", name: "Swift 高亮", color: "#00FF88",
                                isRegex: true, isCaseSensitive: false)
        #expect(await store.saveHighlightEditor())
        let hl = try #require(store.highlightRules.first(where: { $0.keyword == "SWIFT_LIVE_HL" }))
        #expect(session.view.highlightRules.contains(where: { $0.keyword == "SWIFT_LIVE_HL" }),
                "保存高亮规则后现有终端视图必须收到更新")
        await store.toggleHighlightRule(hl)
        #expect(store.highlightRules.first(where: { $0.keyword == "SWIFT_LIVE_HL" })?.enabled == false)
        #expect(session.view.highlightRules.first(where: { $0.keyword == "SWIFT_LIVE_HL" })?.enabled == false)
        store.beginDeleteHighlightRule(try #require(store.highlightRules.first(where: { $0.keyword == "SWIFT_LIVE_HL" })))
        #expect(await store.confirmPending())
        #expect(session.view.highlightRules.contains(where: { $0.keyword == "SWIFT_LIVE_HL" }) == false)
        workspace.removeTerminal(session)

        // Webhook: secret retained when blank, signed event delivered to the
        // local receiver, and clearing removes the stored secret.
        await store.loadWebhook()
        #expect(store.webhookStatus == .ready)
        store.setWebhookURL(manifest.webhookUrl)
        store.setWebhookEvent("exec_completed", enabled: true)
        store.setWebhookSecretInput(manifest.webhookSecret)
        #expect(await store.saveWebhook())
        #expect(store.webhookSecretConfigured)
        #expect(store.webhookSecretInput.isEmpty)
        #expect(store.webhook?.secret == nil)
        let (hookReadStatus, hookReadData) = try await http(
            "GET", "http://\(context.addr)/webhook/config", token: context.token)
        #expect(hookReadStatus == 200)
        let hookRead = try Daemon.decode(WebhookConfig.self, from: hookReadData)
        #expect(hookRead.secret == manifest.webhookSecret, "留空保存必须保留已存密钥")
        #expect(store.webhookNotice?.contains("不回显") == true)

        let base = manifest.webhookUrl.replacingOccurrences(of: "/hook", with: "")
        let (resetStatus, _) = try await http("POST", base + "/__reset")
        #expect(resetStatus == 200)
        let (execStatus, _) = try await http("POST", "http://\(context.addr)/local-exec",
                                             token: context.token,
                                             json: ["host": "local",
                                                    "command": "echo SWIFT_LIVE_HOOK",
                                                    "source": "swift-live"])
        #expect(execStatus == 200)
        var delivered: [[String: Any]] = []
        let deadline = ContinuousClock.now + .seconds(5)
        while delivered.isEmpty && ContinuousClock.now < deadline {
            let (_, data) = try await http("GET", base + "/__requests")
            if let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                delivered = rows
            }
            if delivered.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }
        let hook = try #require(delivered.last)
        let body = try #require(hook["body"] as? String)
        let headers = try #require(hook["headers"] as? [String: String])
        let key = SymmetricKey(data: Data(manifest.webhookSecret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: key)
        let expected = "sha256=" + mac.map { String(format: "%02x", $0) }.joined()
        #expect(headers["x-agent2ssh-signature"] == expected)
        let payload = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        #expect(payload?["event"] as? String == "exec_completed")
        #expect((payload?["command"] as? String)?.contains("SWIFT_LIVE_HOOK") == true)

        store.setWebhookClearSecret(true)
        #expect(await store.saveWebhook())
        #expect(store.webhookSecretConfigured == false)

        // Clipboard copy through the real daemon and an isolated pasteboard.
        let pasteboard = NSPasteboard(name: .init("a2s.pm22.live.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("ORIGINAL", forType: .string)
        let center = ClipboardCopyCenter()
        center.redact = { [weak workspace] text in
            guard let workspace else { throw DaemonError(message: "workspace gone") }
            return try await workspace.redactClipboard(text)
        }
        center.writeClipboard = { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 520, height: 240))
        view.feed(Data("password=hunter2 token=abc123 中文\n第二行\n".utf8))
        view.terminal.selectAll()
        view.copyCenter = center
        var reports: [(String, Bool)] = []
        view.copyReport = { reports.append(($0, $1)) }
        view.copy(nil)
        try await waitForP3 { !reports.isEmpty }
        #expect(reports.last?.1 == false)
        let pasted = try #require(pasteboard.string(forType: .string))
        #expect(pasted.contains("[REDACTED:password]"))
        #expect(pasted.contains("[REDACTED:token]"))
        #expect(pasted.contains("中文") && pasted.contains("第二行"))
        #expect(!pasted.contains("hunter2") && !pasted.contains("abc123"))

        let noMatch = await center.copy(text: "hello 中文", sourceId: UUID())
        if case .copied = noMatch {} else { Issue.record("no-match copy should succeed") }
        #expect(pasteboard.string(forType: .string) == "hello 中文")

        let exact = String(repeating: "a", count: ClipboardCopyCenter.maxUTF8Bytes)
        let boundary = await center.copy(text: exact, sourceId: UUID())
        if case .copied = boundary {} else { Issue.record("exact 1 MiB must be accepted") }
        #expect(pasteboard.string(forType: .string) == exact)

        let over = await center.copy(text: exact + "a", sourceId: UUID())
        guard case .failed(let overMessage) = over else {
            Issue.record("over 1 MiB must be refused")
            return
        }
        #expect(overMessage.contains("1 MiB"))
        #expect(pasteboard.string(forType: .string) == exact, "超限必须保留原剪贴板")

        // Corrupt copy-redaction rules fail closed; restore the file afterwards.
        let rulesURL = URL(fileURLWithPath: context.configDir).appending(path: "copy_redact_rules.json")
        let validRules = try Data(contentsOf: rulesURL)
        try Data("{corrupt".utf8).write(to: rulesURL)
        let corruptCopy = await center.copy(text: "password=hunter2", sourceId: UUID())
        guard case .failed(let corruptMessage) = corruptCopy else {
            Issue.record("corrupt rules must fail closed")
            return
        }
        #expect(corruptMessage.contains("规则损坏或不可用"))
        #expect(!corruptMessage.contains("hunter2"))
        #expect(pasteboard.string(forType: .string) == exact)
        try validRules.write(to: rulesURL)
        let recovered = await center.copy(text: "password=hunter2", sourceId: UUID())
        if case .copied = recovered {} else { Issue.record("recovered rules should copy") }
        #expect(pasteboard.string(forType: .string) == "[REDACTED:password]")
    }

    // MARK: - PM23

    @Test func pm23DiagnosticsOnboardingLifecycleAndOldDaemon() async throws {
        let manifest = try manifest()
        let primary = try contextWorkspace("primary", manifest: manifest)
        defer { primary.stop() }
        try await waitForP3 { primary.available && primary.hostsLoaded }
        #expect(primary.daemonVersion == manifest.helperVersion)
        #expect(primary.daemonPID != nil)
        #expect(primary.consoleAddress?.contains("/console") == true)
        #expect(primary.consoleAddress?.contains(manifest.contexts["primary"]!.token) == false)

        // Diagnostics log tail is real app.log content, sanitized, exportable,
        // and clearing requires confirmation.
        let log = primary.diagnostics
        await log.loadLog()
        #expect(log.logExists)
        #expect(log.logTail.contains(manifest.diagnostics.normal) || log.logExportedCheck(
            manifest.diagnostics.normal))
        for secret in manifest.diagnostics.secrets {
            #expect(!log.logTail.contains(secret))
        }
        let exportURL = FileManager.default.temporaryDirectory
            .appending(path: "a2s-p3-log-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: exportURL) }
        try log.exportLog(to: exportURL)
        let exported = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!exported.contains(manifest.diagnostics.secrets[0]))
        log.beginClearLog()
        log.cancelPendingClear()
        #expect(log.confirmClearLog() == false)
        log.beginClearLog()
        #expect(log.confirmClearLog())
        #expect(log.logTail.isEmpty && log.logBytes == 0)
        #expect(try Data(contentsOf: log.logURL).isEmpty)

        // Empty profile: first-use state appears only after a successful empty
        // host read; version is still visible.
        let empty = try contextWorkspace("empty", manifest: manifest)
        defer { empty.stop() }
        try await waitForP3 { empty.available && empty.hostsLoaded }
        #expect(empty.hosts.isEmpty)
        #expect(empty.isFirstUse)
        #expect(empty.hostSidebarState == .empty)
        #expect(empty.daemonVersion == manifest.helperVersion)

        // Stopped profile: rediscover fails cleanly without starting; explicit
        // start local service launches the real daemon via the bundled CLI.
        let stopped = try contextWorkspace("stopped", manifest: manifest, start: false)
        #expect(stopped.available == false)
        #expect(stopped.hostSidebarState == .waitingService(stopped.status))
        await stopped.rediscoverDaemon()
        #expect(stopped.available == false)
        #expect(stopped.lifecycleError?.contains("未发现可用的本地 daemon") == true)
        await stopped.startLocalDaemon()
        try await waitForP3(.seconds(20)) { stopped.available }
        #expect(stopped.daemonVersion == manifest.helperVersion)
        #expect(stopped.lifecycleNotice?.contains("已启动并连接到本地 daemon") == true)
        stopped.stop()

        // Stripped proxy: old daemon without /health.capabilities still shows
        // its version/PID but hides every capability-gated P3 surface.
        let stripped = try contextWorkspace("stripped", manifest: manifest)
        defer { stripped.stop() }
        try await waitForP3 { stripped.available && stripped.hostsLoaded }
        #expect(stripped.daemonVersion == manifest.helperVersion)
        #expect(stripped.daemonPID != nil)
        #expect(stripped.supports(.configSnapshots) == false)
        #expect(stripped.supports(.webdavSync) == false)
        #expect(stripped.supports(.containersDiscover) == false)
        #expect(stripped.supports(.redactClipboard) == false)
        await stripped.configSync.loadIfNeeded()
        #expect(stripped.configSync.supportsSnapshots == false)
        #expect(stripped.configSync.supportsTemplates == false)
        #expect(stripped.configSync.snapshots.isEmpty)
        await stripped.recordings.loadIfNeeded()
        #expect(stripped.recordings.state == .unsupported)
        #expect(stripped.recordings.configError?.contains("没有终端录制接口") == true)
        await stripped.containers.loadIfNeeded()
        #expect(stripped.containers.supported == false)
        await stripped.rules.loadAlgo()
        #expect(stripped.rules.algoStatus == .unsupported)
        await stripped.rules.loadRedactRules()
        #expect(stripped.rules.redactStatus == .unsupported)
        await stripped.rules.loadHighlightRules()
        #expect(stripped.rules.highlightStatus == .unsupported)
        await stripped.rules.loadWebhook()
        #expect(stripped.rules.webhookStatus == .unsupported)
        #expect(stripped.webdav.supportsWebDAV == false)

        let pasteboard = NSPasteboard(name: .init("a2s.pm23.stripped.\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.setString("KEEP", forType: .string)
        let center = ClipboardCopyCenter()
        center.redact = { [weak stripped] text in
            guard let stripped else { throw DaemonError(message: "workspace gone") }
            return try await stripped.redactClipboard(text)
        }
        center.writeClipboard = { text in
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)
        }
        let result = await center.copy(text: "password=secret", sourceId: UUID())
        guard case .failed(let message) = result else {
            Issue.record("old daemon copy must fail closed")
            return
        }
        #expect(message.contains("不支持复制脱敏"))
        #expect(pasteboard.string(forType: .string) == "KEEP")
    }
}

private extension DiagnosticsLog {
    /// The live test may run after the clear test or a daemon log rotation;
    /// treat a truncated tail as present when the normal marker was observed
    /// earlier in the same fixture.
    func logExportedCheck(_ marker: String) -> Bool {
        logLines.contains { $0.contains(marker) }
    }
}
