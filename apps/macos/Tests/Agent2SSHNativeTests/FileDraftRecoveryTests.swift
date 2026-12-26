import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct FileDraftRecoveryTests {
    @Test func profileFilesArePrivateAndExactWhileMultipleHostsRemainDistinct() throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let another = try RecoveryFixture()
        defer { another.remove() }
        let one = fixture.remoteRecord(host: "one")
        let two = fixture.remoteRecord(host: "two", bytes: Data())
        let disk = FileDraftRecoveryDisk(profile: fixture.root)
        try disk.write(one)
        try disk.write(two)
        let saved = try disk.scan()
        #expect(Set(saved.records.map(\.id)) == [one.id, two.id])
        #expect(saved.records.first { $0.id == one.id }?.bytes == one.bytes)
        #expect(saved.records.first { $0.id == two.id }?.bytes == Data())
        #expect(saved.records.allSatisfy { $0.target.path == "/tmp/same.txt" })
        #expect(try FileDraftRecoveryDisk(profile: another.root).scan().records.isEmpty)

        let directory = fixture.root.appending(path: "native-editor-drafts")
        let stored = directory.appending(path: one.id.uuidString + ".draft-v1")
        let mode = try FileManager.default.attributesOfItem(atPath: stored.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try Data(contentsOf: stored).range(of: one.bytes) == nil)
        #expect(try Data(contentsOf: stored).range(of: Data(one.target.path.utf8)) == nil)

        try Data([0]).write(to: stored)
        let corrupt = try disk.scan()
        #expect(corrupt.unreadable == 1)
        #expect(corrupt.records.map(\.id) == [two.id])
        try disk.remove(two.id)
        #expect(try disk.scan().records.isEmpty)
        #expect(FileManager.default.fileExists(atPath: stored.path))
    }

    @Test func permissionsAndOversizeAreReportedWithoutReplacingLastGoodCopy() throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let disk = FileDraftRecoveryDisk(profile: fixture.root)
        let original = fixture.remoteRecord(host: "one")
        try disk.write(original)
        let oversize = fixture.remoteRecord(id: original.id, host: "one",
            bytes: Data(repeating: 0x61, count: RemoteEditorLimits.maxBytes + 1))
        #expect(throws: FileDraftRecoveryError.self) { try disk.write(oversize) }
        #expect(try disk.scan().records.first?.bytes == original.bytes)
        let directory = fixture.root.appending(path: "native-editor-drafts")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(throws: FileDraftRecoveryError.self) { _ = try disk.scan() }
        #expect(throws: FileDraftRecoveryError.self) { try disk.write(original) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(try disk.scan().records.first?.bytes == original.bytes)
    }

    @Test func cancelCloseKeepsInputWhileSavingAndDiscardingRemoveRecovery() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let (workspace, store) = fixture.workspace()
        let model = try await fixture.openLocal(in: workspace, store: store)
        model.updateText("输入未丢失\r\n")
        #expect(!model.requestClose())
        model.cancelClose()
        #expect(model.isDirty && model.text == "输入未丢失\r\n")
        #expect(store.prepareFileDraftExit(keep: true))
        let disk = FileDraftRecoveryDisk(profile: fixture.root)
        #expect(try disk.scan().records.count == 1)
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(!model.isDirty && model.recoveryIssue == nil)
        #expect(try disk.scan().records.isEmpty)
        model.updateText("second")
        #expect(!model.requestClose())
        model.confirmDiscardAndClose()
        #expect(store.activeDraft == nil)
        #expect(try disk.scan().records.isEmpty)
        #expect(try Data(contentsOf: fixture.file) == fixture.encoded("输入未丢失\r\n"))
    }

    @Test func restoredLocalChecksIdentityAndOnlySavesAfterExplicitCheck() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let (first, firstStore) = fixture.workspace()
        let model = try await fixture.openLocal(in: first, store: firstStore)
        model.updateText("中文草稿\r\n")
        model.keepAndClose()
        #expect(firstStore.activeDraft == nil)

        let (second, secondStore) = fixture.workspace()
        let reopened = try await fixture.restore(in: secondStore)
        #expect(second.tabs.sessions.isEmpty)
        #expect(reopened.text == "中文草稿\r\n")
        #expect(reopened.encoding.hasBOM && reopened.lineEndingLabel == "CRLF")
        #expect(reopened.isReadOnly && !reopened.canSave)
        #expect(reopened.statusLabel == L("已恢复"))
        reopened.performPrimaryAction()
        #expect(try Data(contentsOf: fixture.file) == fixture.encoded("original\r\n"))

        await secondStore.verifyRestored(reopened)
        #expect(reopened.canSave)
        reopened.requestSave()
        await reopened.waitForWriteForTest()
        #expect(try Data(contentsOf: fixture.file) == fixture.encoded("中文草稿\r\n"))
        #expect(try FileDraftRecoveryDisk(profile: fixture.root).scan().records.isEmpty)
    }

    @Test func fileReplacementAndUnknownSaveRemainReadOnlyAndCanSaveAsNewFile() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let (first, firstStore) = fixture.workspace()
        let model = try await fixture.openLocal(in: first, store: firstStore)
        model.updateText("")
        #expect(model.checkpoint(durable: true))
        let baseline = try Data(contentsOf: fixture.file)
        try baseline.write(to: fixture.file, options: .atomic)

        let (_, secondStore) = fixture.workspace()
        let restored = try await fixture.restore(in: secondStore)
        await secondStore.verifyRestored(restored)
        #expect(restored.isReadOnly && restored.text.isEmpty)
        #expect(restored.recoveryNotice == L("原文件已变化。可以复制草稿或另存为新文件。"))
        try FileManager.default.removeItem(at: fixture.file)
        await restored.saveRecoveredCopy(to: fixture.file)
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
        #expect(secondStore.activeDraft != nil)
        let copy = fixture.root.appending(path: "different.txt")
        await restored.saveRecoveredCopy(to: copy)
        #expect(try Data(contentsOf: copy) == fixture.encoded(""))
        #expect(secondStore.activeDraft == nil)
        #expect(try FileDraftRecoveryDisk(profile: fixture.root).scan().records.isEmpty)
    }

    @Test func coldClientUsesCurrentRevisionOnlyForSameDaemonProfileAndRoute() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let transport = RecoveryTransport(bytes: fixture.encoded("original\r\n"))
        let (workspace, store) = fixture.workspace(transport: transport)
        workspace.seedForTest(hosts: [fixture.host], capabilities: fixture.capabilities,
                              recoveryIdentity: (fixture.root.path, fixture.instance))
        let record = fixture.remoteRecord(host: fixture.host.name)
        try FileDraftRecoveryDisk(profile: fixture.root).write(record)
        store.recovery?.reload()
        let restored = try await fixture.restore(in: store)
        #expect(transport.reads.isEmpty && transport.writes == 0)
        await store.verifyRestored(restored)
        #expect(transport.reads.count == 1)
        #expect(transport.reads.first?.revision == workspace.hostRevision)
        #expect(restored.canSave && transport.writes == 0)

        let (_, changedStore) = fixture.workspace()
        let changed = try await fixture.restore(in: changedStore)
        await changedStore.verifyRestored(changed)
        #expect(changed.isReadOnly)
        #expect(changed.recoveryNotice == L("本地服务离线。可以复制草稿或另存为。"))
    }

    @Test func replacedDaemonChangedRouteAndLegacyDaemonCannotReadOrWriteRestoredFile() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let transport = RecoveryTransport(bytes: fixture.encoded("original\r\n"))
        let (workspace, store) = fixture.workspace(transport: transport)
        try FileDraftRecoveryDisk(profile: fixture.root).write(fixture.remoteRecord(host: fixture.host.name))
        store.recovery?.reload()
        let draft = try await fixture.restore(in: store)
        workspace.seedForTest(hosts: [fixture.host], recoveryIdentity: (fixture.root.path, fixture.instance))
        await store.verifyRestored(draft)
        #expect(draft.recoveryNotice == L("此 daemon 不支持只读核对恢复的远端文件。"))
        workspace.seedForTest(hosts: [fixture.host], capabilities: fixture.capabilities,
                              recoveryIdentity: (fixture.root.path, "replacement"))
        await store.verifyRestored(draft)
        #expect(draft.isReadOnly)
        var changedHost = fixture.host
        changedHost.host = "localhost"
        workspace.seedForTest(hosts: [changedHost], capabilities: fixture.capabilities,
                              recoveryIdentity: (fixture.root.path, fixture.instance))
        await store.verifyRestored(draft)
        #expect(draft.recoveryNotice == L("原 daemon 实例或主机连接配置已变化。可以复制草稿或另存为。"))
        #expect(transport.reads.isEmpty && transport.writes == 0)
    }

    @Test func interruptedWriteDoesNotReplayAfterReadOnlyVerification() async throws {
        let fixture = try RecoveryFixture()
        defer { fixture.remove() }
        let transport = RecoveryTransport(bytes: fixture.encoded("original\r\n"))
        let (workspace, store) = fixture.workspace(transport: transport)
        workspace.seedForTest(hosts: [fixture.host], capabilities: fixture.capabilities,
                              recoveryIdentity: (fixture.root.path, fixture.instance))
        let restoredBytes = fixture.encoded("之前提交的草稿\r\n")
        let record = fixture.remoteRecord(host: fixture.host.name, bytes: restoredBytes,
                                          attempted: RemoteTextEncoding.sha256Hex(restoredBytes))
        try FileDraftRecoveryDisk(profile: fixture.root).write(record)
        store.recovery?.reload()
        let draft = try await fixture.restore(in: store)
        transport.bytes = restoredBytes
        await store.verifyRestored(draft)
        draft.performPrimaryAction()
        #expect(draft.isReadOnly && !draft.canSave)
        #expect(transport.writes == 0 && transport.reads.count == 1)
        #expect(draft.recoveryNotice == L("原文件当前内容与上次提交相同。恢复的草稿仍为只读。"))
    }
}

@MainActor
private struct RecoveryFixture {
    let root: URL
    let file: URL
    var host: Agent2SSHNative.Host { .init(name: "fixture", host: "127.0.0.1") }
    let instance = "fixture-daemon"
    let capabilities: Set<String> = ["sftp.content", "sftp.content.bound_route"]

    init(root: URL? = nil, create: Bool = true) throws {
        self.root = root ?? URL(fileURLWithPath: "/private/tmp/a2s-m403-test-\(UUID())", isDirectory: true)
        file = self.root.appending(path: "文本.txt")
        if create {
            try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try encoded("original\r\n").write(to: file)
        }
    }

    func workspace(transport: RecoveryTransport? = nil) -> (Workspace, RemoteEditorStore) {
        let workspace = Workspace()
        let factory: (@MainActor () -> any RemoteEditorTransport)?
        if let transport { factory = { transport } } else { factory = nil }
        let store = RemoteEditorStore(transportFactory: factory, layoutSetter: { _, _ in })
        store.attach(workspace)
        store.configureRecovery(directory: root)
        return (workspace, store)
    }

    func openLocal(in workspace: Workspace, store: RemoteEditorStore) async throws -> RemoteDraftModel {
        let pane = workspace.tabs.insert(host)
        let entry = try LocalFiles.entry(file)
        let draft = try #require(store.openLocalEditor(session: pane, directory: root.path, entry: entry))
        await draft.waitForLoadForTest()
        try #require(draft.loaded)
        return draft
    }

    func restore(in store: RemoteEditorStore) async throws -> RemoteDraftModel {
        let deadline = ContinuousClock.now + .seconds(5)
        while store.restorableRecords.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let record = try #require(store.restorableRecords.first)
        store.restore(record)
        return try #require(store.activeDraft)
    }

    func remoteRecord(id: UUID = UUID(), host: String, bytes: Data? = nil,
                      attempted: String? = nil) -> FileDraftRecord {
        let profile = Agent2SSHNative.Host(name: host, host: self.host.host)
        let route = SharedHostRoute(alias: host, hosts: [profile], proxies: [])!
        let baseline = encoded("original\r\n")
        return FileDraftRecord(id: id, target: .remote(path: "/tmp/same.txt", host: host,
            revision: UUID(), instanceID: instance, routeSHA256: FileDraftRecord.routeSHA256(route)),
            paneID: UUID(), originTitle: host, baselineSHA256: RemoteTextEncoding.sha256Hex(baseline),
            baselineSize: UInt64(baseline.count), baselineModifiedUnix: 10, attemptedSHA256: attempted,
            bytes: bytes ?? encoded("恢复的草稿\r\n"), updatedAt: .now)
    }

    func encoded(_ text: String) -> Data { Data([0xef, 0xbb, 0xbf]) + Data(text.utf8) }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
private final class RecoveryTransport: RemoteEditorTransport {
    var bytes: Data
    private(set) var reads: [RemoteEditorTarget] = []
    private(set) var writes = 0
    init(bytes: Data) { self.bytes = bytes }

    func hasBoundRouteCapability() -> Bool { true }
    func isInstanceCurrent(_ revision: UUID) -> Bool { true }
    func isRouteCurrent(_ route: SharedHostRoute) -> Bool { true }
    func readFile(_ target: RemoteEditorTarget) async throws -> RemoteEditorReadPage {
        reads.append(target)
        return RemoteEditorReadPage(bytes: bytes, reportedSize: UInt64(bytes.count), modifiedUnix: 10,
                                    truncated: false, sha256: RemoteTextEncoding.sha256Hex(bytes))
    }
    func writeFile(_ target: RemoteEditorTarget, bytes: Data, expectedSHA256: String) async throws -> RemoteEditorWriteOutcome {
        writes += 1
        throw FileDraftRecoveryError.writeFailed
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_DRAFT_CRASH_DIR"] != nil))
@MainActor
struct FileDraftRecoveryCrashTests {
    private func crashRoot() throws -> URL {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_DRAFT_CRASH_DIR"])
        let url = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        try #require(["/private/tmp", "/tmp"].contains(url.deletingLastPathComponent().path))
        try #require(url.lastPathComponent.hasPrefix("a2s-m403-crash."))
        return url
    }

    @Test func checkpointThenForceKill() async throws {
        let fixture = try RecoveryFixture(root: crashRoot())
        let (workspace, store) = fixture.workspace()
        let model = try await fixture.openLocal(in: workspace, store: store)
        model.updateText("终止进程后仍可恢复\r\n")
        let disk = FileDraftRecoveryDisk(profile: fixture.root)
        let deadline = ContinuousClock.now + .seconds(5)
        while try disk.scan().records.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(disk.scan().records.first?.bytes == fixture.encoded("终止进程后仍可恢复\r\n"))
        try Data("ready".utf8).write(to: fixture.root.appending(path: "checkpoint-ready"), options: .atomic)
        kill(getpid(), SIGKILL)
        Issue.record("the force-killed process did not terminate")
    }

    @Test func restoreInFreshProcess() async throws {
        let fixture = try RecoveryFixture(root: crashRoot(), create: false)
        try #require(FileManager.default.fileExists(atPath: fixture.root.appending(path: "checkpoint-ready").path))
        let (workspace, store) = fixture.workspace()
        let model = try await fixture.restore(in: store)
        #expect(model.text == "终止进程后仍可恢复\r\n")
        #expect(model.isReadOnly)
        #expect(workspace.tabs.sessions.isEmpty)
        #expect(try Data(contentsOf: fixture.file) == fixture.encoded("original\r\n"))
    }
}
