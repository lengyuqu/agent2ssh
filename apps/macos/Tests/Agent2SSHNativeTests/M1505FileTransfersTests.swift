import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1505FileTransfersTests {
    @Test func selectedBatchKeepsTheDisplayedOrderAndExactNames() throws {
        let entries = ["z.txt", "é", "e\u{301}", "folder"].map {
            FileEntry(name: $0, kind: .regular, size: 1, modifiedUnix: 11)
        }
        let paths = try #require(OrderedSFTPSelection.orderedPaths(directory: "/data", entries: entries))
        #expect(paths.map { Data($0.utf8) } == entries.map { Data(("/data/" + $0.name).utf8) })
        #expect(OrderedSFTPSelection.orderedPaths(directory: ".", entries: entries) == nil)
        #expect(OrderedSFTPSelection.orderedPaths(directory: "/data", entries: Array(repeating: entries[0], count: 33)) == nil)
    }

    @Test(arguments: [FileSide.local, .remote])
    func selectedDirectionRunsThreeFilesAtOnceAndKeepsEveryPathAndID(_ side: FileSide) async throws {
        let fixture = try FileFixture(direction: side)
        defer { fixture.remove() }
        let api = FileProbe(entries: fixture.remoteEntries)
        let files = fixture.files(api: api, concurrency: 3)
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        #expect(await api.requests().isEmpty)
        #expect(files.directoryPreview?.count == 5)
        files.confirmDirectoryTransfer([:])
        let started = await api.waitFor(count: 3)
        #expect(started)
        #expect(await api.activeCount() == 3)
        #expect(files.task?.files.filter { $0.state == .transferring }.count == 3)
        await api.unhold()
        await files.waitForWorkForTest()

        let requests = await api.requests()
        #expect(requests.count == 5)
        #expect(Set(requests.compactMap(\.transferId)).count == 5)
        #expect(await api.peak() == 3)
        #expect(requests.allSatisfy { $0.operation == (side == .local ? .upload : .download) })
        #expect(requests.allSatisfy { $0.path.hasPrefix("/remote/") &&
            ($0.localPath?.hasPrefix(fixture.local + "/") ?? false) && $0.directoryCopy != nil })
        #expect(files.task?.state == .finished)
        #expect(files.task?.completedCount == 5)
        #expect(files.task?.files.allSatisfy { $0.bytes == 1 } == true)
        #expect(fixture.store.saved.isEmpty)
    }

    @Test func disabledParallelismOnlySchedulesOneFile() async throws {
        let fixture = try FileFixture(direction: .local)
        defer { fixture.remove() }
        let api = FileProbe(entries: [])
        let files = fixture.files(api: api, concurrency: 1)
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        files.confirmDirectoryTransfer([:])
        let started = await api.waitFor(count: 1)
        #expect(started)
        #expect(await api.activeCount() == 1)
        await api.unhold()
        await files.waitForWorkForTest()
        #expect(await api.peak() == 1)
        #expect(files.task?.completedCount == 5)
    }

    @Test func cancelPausesEveryActiveIDAndContinueReusesThoseIDs() async throws {
        let fixture = try FileFixture(direction: .local)
        defer { fixture.remove() }
        let api = FileProbe(entries: [])
        let files = fixture.files(api: api, concurrency: 3)
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        files.confirmDirectoryTransfer([:])
        let started = await api.waitFor(count: 3)
        #expect(started)
        files.cancelTransfer()
        let cancelled = await api.waitFor(count: 3, forCancellation: true)
        #expect(cancelled)
        await api.unhold()
        await files.waitForWorkForTest()
        let first = await api.requests()
        let ids = Set(first.compactMap(\.transferId))
        #expect(first.count == 3 && ids.count == 3)
        #expect(await api.cancelledIDs() == ids)
        #expect(files.task?.completedCount == 0)
        #expect(files.canContinueDirectory)

        files.continueDirectoryTransfer()
        await files.waitForWorkForTest()
        let continued = Array((await api.requests()).dropFirst(first.count))
        #expect(continued.count == 5)
        #expect(Set(continued.prefix(3).compactMap(\.transferId)) == ids)
        #expect(continued.allSatisfy { $0.resume == true })
        #expect(files.task?.state == .finished)
    }

    @Test func lostReceiptIsLookedUpWithoutSendingThatFileAgain() async throws {
        let fixture = try FileFixture(direction: .local)
        defer { fixture.remove() }
        let api = FileProbe(entries: [], loseFirstFileReceipt: true)
        let files = fixture.files(api: api, concurrency: 3)
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        files.confirmDirectoryTransfer([:])
        await api.unhold()
        await files.waitForWorkForTest()
        #expect(files.task?.state == .unconfirmed)
        let unknown = try #require(files.task?.files.first { $0.state == .unconfirmed }?.id)
        #expect(await api.requests().count == 3)

        files.continueDirectoryTransfer()
        await files.waitForWorkForTest()
        #expect(await api.requests().filter { $0.transferId == unknown }.count == 1)
        #expect(await api.requests().count == 5)
        #expect(files.task?.state == .finished)
    }

    @Test func destinationDirectoryIsCreatedBeforeItsParallelChildren() async throws {
        let fixture = try FileFixture(direction: .local, nested: true)
        defer { fixture.remove() }
        let api = FileProbe(entries: [])
        let files = fixture.files(api: api, concurrency: 3)
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        #expect(await api.requests().isEmpty)
        files.confirmDirectoryTransfer([:])
        let started = await api.waitFor(count: 3)
        #expect(started)
        #expect(await api.requests().first?.operation == .mkdir)
        #expect(await api.requests().first?.path == "/remote/nested")
        await api.unhold()
        await files.waitForWorkForTest()
        let children = Array((await api.requests()).dropFirst())
        #expect(children.count == 5 && children.allSatisfy { $0.path.hasPrefix("/remote/nested/") })
        #expect(files.task?.state == .finished)
    }

    @Test func changedTargetClosesThePreviewBeforeAnyWrite() async throws {
        let fixture = try FileFixture(direction: .local)
        defer { fixture.remove() }
        let api = FileProbe(entries: [])
        let state = TargetState()
        let files = fixture.files(api: api, concurrency: 3, isCurrent: { state.current })
        files.previewBrowserTransfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        try #require(files.directoryPreview != nil, "Preview failed: \(files.status)")
        state.current = false
        files.confirmDirectoryTransfer([:])
        #expect(files.directoryPreview == nil)
        #expect(files.failed)
        #expect(await api.requests().isEmpty)
    }

    private final class TargetState {
        var current = true
    }
}

@MainActor
private struct FileFixture {
    let root: URL
    let local: String
    let plan: FileTransferPlan
    let remoteEntries: [FileEntry]
    let store = DirectoryQueueRecovery()

    init(direction: FileSide, nested: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "m1505-" + UUID().uuidString)
        let localFolder = root.appending(path: "files")
        try FileManager.default.createDirectory(at: localFolder, withIntermediateDirectories: true)
        local = try LocalFiles.list(localFolder.path).path
        let entries: [FileEntry]
        if direction == .local {
            let source = nested ? localFolder.appending(path: "nested") : localFolder
            if nested { try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false) }
            for index in 0..<5 { try Data([7]).write(to: source.appending(path: "file-\(index)")) }
            entries = try LocalFiles.list(local).entries
            remoteEntries = []
        } else {
            entries = (0..<5).map {
                FileEntry(name: "file-\($0)", kind: .regular, size: 1, modifiedUnix: 11)
            }
            remoteEntries = entries
        }
        plan = FileTransferPlan(direction: direction, source: direction == .local ? local : "/remote",
            destination: direction == .local ? "/remote" : local, entries: entries, replacing: [])
        store.configure(profile: root, remoteKey: "m1505-fixture")
    }

    func files(api: FileProbe, concurrency: Int, isCurrent: @escaping @MainActor () -> Bool = { true }) -> TerminalFiles {
        let files = TerminalFiles()
        files.bind(api, hostKey: "fixture-key")
        files.configureBackground(concurrency: concurrency, targetIsCurrent: isCurrent, refresh: {})
        let digest = String(repeating: "a", count: 64)
        files.bindDirectoryRecovery(store, host: "fixture", routeDigest: digest, instance: "fixture-instance") { digest }
        return files
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor FileProbe: TerminalFileTransport {
    nonisolated let revision = UUID()
    nonisolated let terminal = UUID()
    nonisolated let capabilities: Set<String> = ["sftp.terminal.directory_copy"]
    nonisolated let supportsPreview = false
    nonisolated let supportsResume = true
    let entries: [FileEntry]
    let loseFirstFileReceipt: Bool
    private var requestsSeen: [FileRequest] = []
    private var active = Set<UUID>()
    private var cancelled = Set<UUID>()
    private var unknown: UUID?
    private var maximum = 0
    private var created = Set<String>()
    private var hold = true

    init(entries: [FileEntry], loseFirstFileReceipt: Bool = false) {
        self.entries = entries
        self.loseFirstFileReceipt = loseFirstFileReceipt
    }

    func requests() -> [FileRequest] { requestsSeen }
    func activeCount() -> Int { active.count }
    func cancelledIDs() -> Set<UUID> { cancelled }
    func peak() -> Int { maximum }
    func unhold() { hold = false }

    func waitFor(count: Int, forCancellation: Bool = false) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if (forCancellation ? cancelled.count : active.count) >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func list(_ path: String) async throws -> FileListing { FileListing(path: path, entries: entries) }

    func run(_ request: FileRequest) async throws -> FileResult {
        if request.operation == .mkdir {
            requestsSeen.append(request)
            try await Task.sleep(for: .milliseconds(30))
            created.insert(request.path)
            return FileResult(ok: true, bytes: nil, resumedFrom: nil)
        }
        if FilePath.parent(request.path) != "/remote", !created.contains(FilePath.parent(request.path)) {
            throw DaemonError(message: "Directory creation did not finish")
        }
        let id = try #require(request.transferId)
        let previousAttempt = requestsSeen.contains { $0.transferId == id }
        requestsSeen.append(request)
        active.insert(id)
        maximum = max(maximum, active.count)
        defer { active.remove(id) }
        while hold { try await Task.sleep(for: .milliseconds(10)) }
        // Let other file requests start before the first one settles.
        try await Task.sleep(for: .milliseconds(30))
        if !previousAttempt, cancelled.contains(id) {
            throw DaemonError(message: "Paused by fixture", status: 410, kind: .response)
        }
        if loseFirstFileReceipt, request.path.hasSuffix("/file-0") {
            unknown = id
            throw DaemonError(message: "Lost fixture receipt", kind: .resultUnknown)
        }
        return FileResult(ok: true, bytes: 1, resumedFrom: nil)
    }

    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { throw CancellationError() }
    func progress(_ id: UUID) async throws -> FileProgress { FileProgress(bytes: 0, total: 1, resumedFrom: nil) }
    func cancel(_ id: UUID) async throws { if active.contains(id) { cancelled.insert(id) } }

    func directoryReceipt(_ id: UUID) async throws -> DirectoryTransferReceipt? {
        if id == unknown { return DirectoryTransferReceipt(status: .succeeded, bytes: 1) }
        if cancelled.contains(id) { return DirectoryTransferReceipt(status: .paused, bytes: 0) }
        return nil
    }
}
