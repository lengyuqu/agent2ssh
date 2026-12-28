import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct WorkRecoveryTests {
    @Test func isolationEncryptionAndBounds() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let otherProfile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: otherProfile) }

        let clock = Date(timeIntervalSince1970: 1234)
        let first = WorkRecovery(now: { clock })
        first.configure(profile: profile)
        let snapshot = SingleWorkDraft(command: "m606-private-marker-中文", targetHint: "server",
                                       timeout: "50", maxOutputMiB: "3")
        first.checkpoint(.single(snapshot), kind: .single)
        #expect(first.flush())

        let localDisk = disk(for: profile)
        let original = try #require(try localDisk.scan().records.first)
        #expect(original.updatedAt == clock)
        #expect(original.payload == .single(snapshot))
        let directory = profile.appending(path: "native-work-recovery-local")
        let file = directory.appending(path: original.id.uuidString + ".draft-v1")
        #expect(try Data(contentsOf: file).range(of: Data(snapshot.command.utf8)) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        let remote = WorkRecovery()
        remote.configure(profile: profile, remoteKey: "test-peer")
        remote.checkpoint(.single(snapshot), kind: .single)
        #expect(remote.flush())
        #expect(try localDisk.scan().records == [original])
        #expect(try disk(for: otherProfile).scan().records.isEmpty)

        var big = snapshot
        big.command = String(repeating: "X", count: 1_100_000)
        first.checkpoint(.single(big), kind: .single)
        #expect(!first.flush())
        #expect(first.activeKinds == [.single])
        #expect(first.retainedExitPayloads.isEmpty)
        #expect(try localDisk.scan().records == [original])
        try Data([0]).write(to: file)
        #expect(try localDisk.scan().unreadable == 1)
        #expect(try localDisk.scan().records.isEmpty)
    }

    @Test func restoredExecutionRequiresTargetsAndOmitsInputAndAuthority() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let first = Workspace()
        first.configureWorkRecovery(profile: profile)
        first.seedForTest(hosts: [.init(name: "host", host: "127.0.0.1")])
        let model = ExecutionModel(workspace: first)
        model.attachWorkRecovery(first.workRecovery)
        model.setSingleCommand("printf probe")
        model.stdinText = "m606-never-persist-stdin"
        model.reasonText = "m606-never-persist-approval"
        model.setForce(true)
        model.setBatchCommand("printf batch")
        model.setBatchSelection(["host"])
        #expect(first.workRecovery.flush())

        let second = Workspace()
        second.seedForTest(hosts: [.init(name: "host", host: "127.0.0.2")])
        second.configureWorkRecovery(profile: profile)
        let records = try await waitForRecords(second.workRecovery, count: 2)
        for record in records { #expect(second.restoreWorkDraft(record, showWindows: false)) }
        let restored = try #require(second.execution.model)
        #expect(restored.singleCommand == "printf probe" && restored.batchCommand == "printf batch")
        #expect(restored.stdinText.isEmpty && restored.reasonText.isEmpty && !restored.force)
        #expect(restored.singleTarget == .unselected && restored.batchSelection.isEmpty)
        #expect(restored.singleWorkSnapshot?.targetHint == "host")
        #expect(restored.batchWorkSnapshot?.targetHints == ["host"])
        #expect(!restored.runSingle() && !restored.runBatch())
        #expect(second.workRecovery.prepareExit(keep: false))
        #expect(try disk(for: profile).scan().records.isEmpty)
    }

    @Test func terminalRestoreRebuildsOfflineTreeAndChecksFrozenRoute() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let source = Workspace()
        source.configureWorkRecovery(profile: profile)
        let host = Agent2SSHNative.Host(name: "target", host: "127.0.0.1", port: 29999)
        source.seedForTest(hosts: [host])
        let route = try #require(source.sharedHostRoute(host.name))
        let digest = FileDraftRecord.routeSHA256(route)
        let first = source.tabs.insert(host)
        source.tabs.viewport = .init(width: 1000, height: 800)
        let second = try #require(source.tabs.split(host, direction: .right))
        let tab = try #require(source.tabs.currentTab)
        tab.nickname = "双格"
        if case .split(let split) = tab.layout { split.fraction = 0.62 }
        source.tabs.selectLayout(.stacked, in: tab)
        if case .split(let split) = tab.displayLayout { split.fraction = 0.35 }
        first.recoveryRouteDigest = digest
        second.recoveryRouteDigest = digest
        let saved = try #require(source.tabs.workDraft())

        #expect(source.workRecovery.flush())

        let restored = Workspace()
        restored.seedForTest(hosts: [host], capabilities: ["terminal.bound_route"])
        restored.configureWorkRecovery(profile: profile)
        let records = try await waitForRecords(restored.workRecovery, count: 1)
        let record = try #require(records.first)
        #expect(record.payload == .terminal(saved))
        #expect(restored.tabs.sessions.isEmpty)
        #expect(restored.restoreWorkDraft(record, showWindows: false))
        #expect(restored.tabs.workDraft() == saved)
        #expect(restored.tabs.live.isEmpty)
        #expect(restored.tabs.sessions.allSatisfy { $0.isClosed && $0.terminalId == nil && $0.commandHistory.isEmpty })
        let pane = try #require(restored.tabs.current)
        #expect(pane.address == L("离线"))
        #expect(restored.canReconnectRestoredPane(pane))
        restored.seedForTest(hosts: [host])
        #expect(!restored.canReconnectRestoredPane(pane)) // older daemon
        restored.seedForTest(hosts: [.init(name: "target", host: "127.0.0.1", port: 29998)], capabilities: ["terminal.bound_route"])
        #expect(!restored.canReconnectRestoredPane(pane))
    }

    @Test func closeInventoryCountsRetainablePayloadsAndLeavesParkedCopiesOut() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let workspace = Workspace()
        workspace.configureWorkRecovery(profile: profile)
        let host = Host(name: "layout-target", host: "127.0.0.1")
        let pane = workspace.tabs.insert(host)
        workspace.tabs.viewport = .init(width: 1000, height: 800)
        _ = try #require(workspace.tabs.split(host, direction: .right))
        _ = workspace.tabs.insert(host)

        let single = SingleWorkDraft(command: "printf single", targetHint: "layout-target",
                                     timeout: "30", maxOutputMiB: "2")
        let batch = BatchWorkDraft(command: "printf batch", targetHints: ["layout-target"],
                                   timeout: "30", concurrency: "2", maxFailures: "1",
                                   batchSize: "2", pause: "0")
        let snippet = SnippetWorkDraft(name: "parked", command: "printf parked", detail: "",
                                       favorite: nil, parameters: nil)
        workspace.workRecovery.checkpoint(.single(single), kind: .single)
        workspace.workRecovery.checkpoint(.batch(batch), kind: .batch)
        workspace.workRecovery.checkpoint(.snippet(snippet), kind: .snippet)
        workspace.workRecovery.park(.snippet)

        let origin = profile.appending(path: "editor.txt")
        try Data("original".utf8).write(to: origin)
        let listing = try LocalFiles.list(profile.path)
        let entry = try #require(listing.entries.first { $0.name == "editor.txt" })
        let editor = try #require(workspace.remoteEditors.openLocalEditor(
            session: pane, directory: listing.path, entry: entry))
        await editor.waitForLoadForTest()
        editor.updateText("pending changes")
        #expect(workspace.workRecovery.flush())

        let withoutStore = TerminalClosePrompt.summarize(workspace)
        #expect(withoutStore.editorDirtyDrafts == 1)
        #expect(withoutStore.retention.fileDrafts == 0)

        workspace.remoteEditors.configureRecovery(directory: profile)
        let summary = TerminalClosePrompt.summarize(workspace)
        #expect(summary.retention.layouts == 1)
        #expect(summary.retention.tabs == 2)
        #expect(summary.retention.panes == 3)
        #expect(summary.retention.executionDrafts == 2)
        #expect(summary.retention.fileDrafts == 1)
        #expect(summary.retention.snippetDrafts == 0)
        #expect(try disk(for: profile).scan().records.contains { $0.payload.kind == .snippet })
        let detail = TerminalClosePrompt.message(for: summary, quitting: true).detail
        #expect(detail.contains(L("终端布局：\(1) 套（\(2) 个标签页，\(3) 个窗格）")))
        #expect(detail.contains(L("执行命令草稿：\(2) 份")))
        #expect(detail.contains(L("未保存的文件草稿：\(1) 份")))
        #expect(detail.contains(L("保留的草稿和布局不包含运行中的进程。")))

        #expect(TerminalClosePrompt.apply(.keep, to: workspace))
        #expect(try disk(for: profile).scan().records.count == 4)
        #expect(try FileDraftRecoveryDisk(profile: profile).scan().records.count == 1)
        #expect(try Data(contentsOf: origin) == Data("original".utf8))

        #expect(TerminalClosePrompt.apply(.discard, to: workspace))
        #expect(try disk(for: profile).scan().records.map(\.payload.kind) == [.snippet])
        #expect(try FileDraftRecoveryDisk(profile: profile).scan().records.isEmpty)
    }

    @Test func unappliedInvalidYAMLAndSuccessfulDiscardAcrossStores() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let writer = WorkRecovery()
        writer.configure(profile: profile)
        let store = PlaybookStore()
        store.attachWorkRecovery(writer)
        #expect(store.createNew())
        store.editorMode = .yaml
        store.setYAMLText("name: [bad\n")
        #expect(!store.applyYAML())
        #expect(writer.flush())
        let reader = WorkRecovery()
        reader.configure(profile: profile)
        let record = try #require(try await waitForRecords(reader, count: 1).first)
        guard case .playbook(let snapshot) = record.payload else {
            Issue.record("Expected a playbook")
            return
        }
        let recovered = PlaybookStore()
        recovered.attachWorkRecovery(reader)
        #expect(reader.activate(record))
        recovered.restoreWorkDraft(snapshot)
        #expect(recovered.hasUnappliedYAMLChanges)
        #expect(recovered.yamlText == "name: [bad\n" && recovered.yamlError != nil)
        #expect(recovered.runPlan == nil && recovered.runHost == nil && recovered.dryRun == nil)
        recovered.discardDraft()
        #expect(try disk(for: profile).scan().records.isEmpty)
    }


    @Test func approvalPolicyRecoveryPreservesOrderAndUnappliedFieldsWithoutReplayingSave() async throws {
        let profile = try makeProfile()
        defer { try? FileManager.default.removeItem(at: profile) }
        let original = ApprovalPolicySnapshot(source: "policy.toml", revision: "v1", rules: [
            ApprovalPolicyRule(origin: 0, policy: ApprovalPolicy(name: "first")),
            ApprovalPolicyRule(origin: 1, policy: ApprovalPolicy(name: "second")),
        ])
        var current = original
        let target = ApprovalPolicyTarget(generation: UUID(), directory: profile.path, editorSupported: true)
        let client = ApprovalPolicyClient(target: target, isCurrent: { true }, read: { current }, write: { _ in
            Issue.record("Recovery must not write to the approval policy file.")
            return current
        }, preview: { _ in throw CocoaError(.featureUnsupported) })

        let writer = Workspace()
        writer.configureWorkRecovery(profile: profile)
        let store = writer.approvalPolicies
        await store.reload(client)
        store.moveSelected(1)
        store.makePlan(target)
        #expect(store.pending != nil)
        let edited = try #require(store.rows.last)
        var editor = ApprovalPolicyEditorDraft(rule: edited.rule, rowID: edited.id, source: original.source)
        editor.rule.policy.name = "unapplied-synthetic"
        editor.ttlText = "invalid lifetime"
        store.editor = editor
        #expect(writer.workRecovery.prepareExit(keep: true))

        let firstRead = try #require(try disk(for: profile).scan().records.first)
        let envelope = profile.appending(path: "native-work-recovery-local")
            .appending(path: firstRead.id.uuidString + ".draft-v1")
        let sealed = try Data(contentsOf: envelope)
        #expect(sealed.range(of: Data("unapplied-synthetic".utf8)) == nil)
        #expect(sealed.range(of: Data("invalid lifetime".utf8)) == nil)

        let reader = Workspace()
        reader.configureWorkRecovery(profile: profile)
        let record = try #require(try await waitForRecords(reader.workRecovery, count: 1).first)
        #expect(reader.restoreWorkDraft(record, showWindows: false))
        let restored = reader.approvalPolicies
        #expect(restored.rules.map(\.origin) == [1, 0])
        #expect(restored.editor == editor)
        #expect(restored.pending == nil && !restored.canSave(target))
        #expect(reader.settingsSection == .review && restored.tab == .policies)
        let summary = TerminalClosePrompt.summarize(reader)
        #expect(summary.approvalPolicyDraft && summary.workDrafts == 1)
        #expect(summary.retention.approvalPolicyDrafts == 1)
        await restored.reload(client)
        #expect(restored.canSave(target))
        #expect(restored.pending == nil)
        current = ApprovalPolicySnapshot(source: "policy.json", revision: "v2", rules: original.rules)
        await restored.reload(client)
        #expect(restored.status == .conflict && restored.external == current)
        #expect(restored.editor == editor && !restored.canSave(target))
        #expect(reader.workRecovery.prepareExit(keep: false))
        #expect(try disk(for: profile).scan().records.isEmpty)
    }

    private func makeProfile() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "m606-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }
}

@MainActor
private func waitForRecords(_ recovery: WorkRecovery, count: Int) async throws -> [WorkRecoveryRecord] {
    for _ in 0..<100 {
        if recovery.records.count == count { return recovery.records }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw CocoaError(.fileReadUnknown)
}

private func disk(for profile: URL) -> NativeRecoveryDisk<WorkRecoveryRecord> {
    NativeRecoveryDisk(profile: profile, folder: "native-work-recovery-local",
                       maxEnvelope: 1024 * 1024, maxRecords: 24)
}

@Suite @MainActor
struct WorkRecoveryProcessTests {
    private nonisolated static let stage = ProcessInfo.processInfo.environment["AGENT2SSH_M606_STAGE"]

    @Test(.enabled(if: WorkRecoveryProcessTests.stage != nil))
    func isolatedProcessStage() async throws {
        let stage = try #require(Self.stage)
        let settings = try DaemonSettings()
        let workspace = Workspace()
        workspace.configureWorkRecovery(profile: settings.directory)
        await workspace.rediscoverDaemon()
        defer { workspace.stop() }
        for _ in 0..<200 {
            if workspace.hostsLoaded && workspace.snippets.supported { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(workspace.available && workspace.hostsLoaded && workspace.snippets.supported)
        let host = try #require(workspace.hosts.first { $0.name == "recovery-target" })
        let ready = settings.directory.appending(path: "m606-kill-pid")
        let command = "printf m606-should-never-run"
        let snippet = SnippetWorkDraft(name: "片段", command: command, detail: "复验", favorite: true, parameters: nil)

        switch stage {
        case "checkpoint":
            let playbooks = PlaybookStore()
            playbooks.attachWorkRecovery(workspace.workRecovery)
            #expect(playbooks.createNew())
            playbooks.editorMode = .yaml
            playbooks.setYAMLText("name: [bad\n")
            #expect(!playbooks.applyYAML())
            workspace.workRecovery.checkpoint(.snippet(snippet), kind: .snippet)
            let client = try #require(workspace.approvalPolicyClient)
            await workspace.approvalPolicies.reload(client)
            let rule = ApprovalPolicyRule(policy: ApprovalPolicy(name: "unsubmitted-recovery-rule"))
            workspace.approvalPolicies.editor = ApprovalPolicyEditorDraft(
                rule: rule, rowID: nil, source: workspace.approvalPolicies.snapshot?.source)
            let execution = ExecutionModel(workspace: workspace)
            execution.attachWorkRecovery(workspace.workRecovery)
            execution.setMode(.ping) // Avoid risk preview during fixture preparation.
            execution.setSingleCommand(command)
            execution.setSingleTarget(.host(host.name))
            execution.stdinText = "m606-probe-stdin"
            execution.setBatchCommand(command)
            execution.setBatchSelection([host.name])
            let pane = workspace.tabs.insert(host)
            pane.recoveryRouteDigest = FileDraftRecord.routeSHA256(try #require(workspace.sharedHostRoute(host.name)))
            workspace.tabs.currentTab?.nickname = "离线检查"
            // Wait for the normal asynchronous checkpoints, without a quit or
            // explicit flush. The runner sends SIGKILL to this process afterward.
            _ = try await waitForRecordsOnDisk(profile: settings.directory, count: WorkRecoveryRecord.Kind.allCases.count)
            try String(getpid()).write(to: ready, atomically: true, encoding: .utf8)
            try await Task.sleep(for: .seconds(55))
            Issue.record("The process was expected to be killed by the fixture.")
        case "restore":
            let records = try await waitForRecords(workspace.workRecovery, count: WorkRecoveryRecord.Kind.allCases.count)
            #expect(workspace.tabs.sessions.isEmpty && workspace.execution.model == nil)
            #expect(Set(records.map(\.payload.kind)) == Set(WorkRecoveryRecord.Kind.allCases))
            #expect(records.allSatisfy { !$0.payload.reviewText.isEmpty })
            for record in records { #expect(workspace.restoreWorkDraft(record, showWindows: false)) }
            #expect(workspace.recoveredSnippet == snippet)
            #expect(workspace.approvalPolicies.editor?.rule.policy.name == "unsubmitted-recovery-rule")
            #expect(workspace.approvalPolicies.pending == nil)
            #expect(workspace.playbooks.store?.yamlText == "name: [bad\n")
            #expect(workspace.playbooks.store?.yamlError != nil)
            #expect(workspace.execution.model?.singleCommand == command)
            #expect(workspace.execution.model?.batchCommand == command)
            #expect(workspace.execution.model?.singleTarget == .unselected)
            #expect(workspace.execution.model?.batchSelection.isEmpty == true)
            #expect(workspace.execution.model?.stdinText.isEmpty == true)
            #expect(workspace.tabs.currentTab?.nickname == "离线检查")
            #expect(workspace.tabs.current?.isClosed == true)
            #expect(workspace.tabs.current?.terminalId == nil)
            #expect(workspace.workRecovery.prepareExit(keep: false))
        case "empty":
            try await Task.sleep(for: .milliseconds(200))
            #expect(workspace.workRecovery.records.isEmpty)
            #expect(workspace.tabs.sessions.isEmpty)
        default: Issue.record("Unknown process stage")
        }
    }
}

private func waitForRecordsOnDisk(profile: URL, count: Int) async throws -> [WorkRecoveryRecord] {
    for _ in 0..<100 {
        let records = try disk(for: profile).scan().records
        if records.count == count { return records }
        try await Task.sleep(for: .milliseconds(30))
    }
    throw CocoaError(.fileReadUnknown)
}
