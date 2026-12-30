import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct DirectoryTransferTests {
    @Test func managedRemoteModificationTimeUsesSecondsNotFloatingPointBits() throws {
        let json = Data(#"{"name":"item","file_type":"file","size":5,"modified_unix":1798353610}"#.utf8)
        let entry = try Daemon.decode(RemoteFilePage.Entry.self, from: json)
        #expect(entry.fileEntry.modifiedUnix == 1_798_353_610.0)
    }

    @Test func localListingKeepsThePhysicalParentThroughPreviewAndCreation() throws {
        let name = "m9-directory-" + UUID().uuidString
        let folder = "/tmp/" + name
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let listed = try LocalFiles.list(folder)
        #expect(listed.path == "/private/tmp/" + name)
        try DirectoryLocalCreate.run(FilePath.join(listed.path, "empty"))
        #expect(try LocalFiles.list(folder).entries.map(\.name) == ["empty"])
    }

    @Test @MainActor func previewsNestedConflictsAndAllocatesDistinctCopiesBeforeAnyWrites() async throws {
        let folder = row("folder", .directory)
        let empty = row("empty", .directory)
        let mixed = row("mixed", .directory)
        let plan = FileTransferPlan(direction: .local, source: "/local", destination: "/remote", entries: [folder], replacing: [])
        let listings: [String: [FileEntry]] = [
            "/local": [folder],
            "/local/folder": [row("replace.txt"), row("keep.txt"), row("skip.txt"), mixed, empty, row("link", .symlink)],
            "/local/folder/mixed": [row("nested.txt")], "/local/folder/empty": [],
            "/remote": [folder],
            "/remote/folder": [row("replace.txt"), row("keep.txt"), row("keep (1).txt"), row("skip.txt"), row("mixed", .symlink), row("unrelated.txt")],
        ]
        let preview = try await DirectoryTransferPreview.build(plan: plan, host: "fixture", terminal: UUID(),
            revision: UUID(), targetNames: DirectoryTargetNames(local: false), list: { _, path in
                FileListing(path: path, entries: try #require(listings[path]))
            }, fingerprint: { _, path in "original at " + path })
        let conflicts = Dictionary(uniqueKeysWithValues: preview.conflicts.map { ($0.path, $0) })
        let replace = try #require(conflicts["folder/replace.txt"])
        let keep = try #require(conflicts["folder/keep.txt"])
        let type = try #require(conflicts["folder/mixed"])
        #expect(type.options == [.skip, .keepBoth])
        #expect(conflicts["folder/link"]?.options == [.skip])
        let chosen = try preview.resolve([replace.id: .overwrite, keep.id: .keepBoth, type.id: .keepBoth])
        let output = Dictionary(uniqueKeysWithValues: chosen.steps.map { ($0.relativePath, $0) })
        #expect(chosen.skipped == 2)
        #expect(output["folder"]?.kind == .existingDirectory)
        #expect(output["folder/empty"]?.kind == .createDirectory)
        #expect(output["folder/mixed/nested.txt"]?.destination == "/remote/folder/mixed (1)/nested.txt")
        #expect(output["folder/replace.txt"]?.overwriteSHA256 == "original at /remote/folder/replace.txt")
        #expect(output["folder/keep.txt"]?.destination == "/remote/folder/keep (2).txt")
        #expect(output["folder/skip.txt"] == nil)
        #expect(output["folder/link"] == nil)
        #expect(output["folder/unrelated.txt"] == nil)
    }

    @Test @MainActor func recoversAcknowledgedAndUnacknowledgedWritesAcrossAttachments() async throws {
        let fixture = try makeSource()
        defer { try? FileManager.default.removeItem(atPath: fixture.source) }
        let files = TerminalFiles()
        let first = Probe(unknown: true)
        files.bind(first, hostKey: "fixture-key")
        files.transfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        #expect(files.directoryPreview?.conflicts.isEmpty == true)
        files.confirmDirectoryTransfer([:])
        await files.waitForWorkForTest()
        let firstRequests = await first.requests()
        #expect(firstRequests.map(\.path) == ["/remote/folder", "/remote/folder/a", "/remote/folder/a/1.txt", "/remote/folder/a/2.txt"])
        #expect(files.task?.state == .unconfirmed)
        #expect(files.directoryRun?.remaining == 2)
        let uncertain = try #require(firstRequests.last?.transferId)

        files.disconnect()
        let second = Probe(existing: ["/remote/folder", "/remote/folder/a"], confirmed: uncertain)
        files.bind(second, hostKey: "different-key")
        #expect(!files.canContinueDirectory)
        files.bind(second, hostKey: "fixture-key")
        #expect(files.canContinueDirectory)
        files.continueDirectoryTransfer()
        await files.waitForWorkForTest()
        #expect(await second.requests().map(\.path) == ["/remote/folder/z-empty"])
        #expect(files.task?.state == .finished)
        #expect(files.task?.completedCount == 2)
        #expect(files.directoryRun?.remaining == 0)
    }

    @Test @MainActor func retainsRemainingFoldersAndTransferIDAfterACancelledFile() async throws {
        let fixture = try makeSource()
        defer { try? FileManager.default.removeItem(atPath: fixture.source) }
        let files = TerminalFiles()
        let first = Probe(paused: true)
        files.bind(first, hostKey: "fixture-key")
        files.transfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        files.confirmDirectoryTransfer([:])
        await files.waitForWorkForTest()
        #expect(files.directoryRun?.remaining == 2)
        let id = try #require(await first.requests().last?.transferId)
        files.disconnect()
        let second = Probe(existing: ["/remote/folder", "/remote/folder/a"], pausedID: id)
        files.bind(second, hostKey: "fixture-key")
        files.continueDirectoryTransfer()
        await files.waitForWorkForTest()
        let writes = await second.requests()
        #expect(writes.map(\.path) == ["/remote/folder/a/2.txt", "/remote/folder/z-empty"])
        #expect(writes.first?.resume == true)
        #expect(writes.first?.transferId == id)
        #expect(files.directoryRun?.remaining == 0)
    }

    @Test @MainActor func parkingKeepsTheOriginalTransferUntilRestored() async throws {
        let fixture = try makeSource()
        defer { try? FileManager.default.removeItem(atPath: fixture.source) }
        let files = TerminalFiles()
        let api = Probe(paused: true)
        files.bind(api, hostKey: "fixture-key")
        files.transfer(fixture.plan, host: "fixture")
        await files.waitForWorkForTest()
        files.confirmDirectoryTransfer([:])
        await files.waitForWorkForTest()
        let task = try #require(files.task)
        let saved = try #require(files.parkDirectory())
        #expect(files.task == nil && files.directoryRun == nil)
        #expect(files.restoreParked(saved))
        #expect(files.task?.id == task.id && files.directoryRun?.remaining == 2)
        #expect(!files.restoreParked(saved))
        files.disconnect()
        #expect(!files.restoreParked(saved))
    }

    @Test @MainActor func allSkippedAndMixedResultsAreVisibleOutsideTheQueue() {
        var task = TransferTask(id: UUID(), direction: .remote, host: "a", fileName: "report",
                                destination: "/tmp", itemCount: 0, files: [], directoryRemaining: 0,
                                directorySkipped: 1)
        #expect(task.skippedAll && task.localDestinationURL == nil)
        #expect(task.stateLabel == L("跳过 \(1) 项"))
        #expect(TransferQueuePresentation(task: task).completedLabel == task.stateLabel)
        task = TransferTask(id: UUID(), direction: .local, host: "a", fileName: "report",
                            destination: "/tmp", itemCount: 2, files: [], directoryRemaining: 0,
                            directorySkipped: 1)
        #expect(!task.skippedAll && task.stateLabel == L("已完成 \(2) 项，跳过 \(1) 项"))
    }

    @Test func wireConditionsAndCompletedReceiptsDecode() throws {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let request = FileRequest(operation: .download, path: "/fixture/source", localPath: "/fixture/destination",
                                  transferId: UUID(), replace: true,
                                  directoryCopy: DirectoryCopyCondition(source: FileVersionHint(row("source")),
                                                                       overwriteHash: "fixture digest"))
        let json = try #require(JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        let condition = try #require(json["directory_copy"] as? [String: Any])
        #expect(condition["overwrite_hash"] as? String == "fixture digest")
        #expect((condition["source"] as? [String: Any])?["modified_unix"] as? Double == 11)
        let receipt = try Daemon.decode(DirectoryTransferReceipt.self, from: Data(#"{"status":"succeeded","bytes":64}"#.utf8))
        #expect(receipt.status == .succeeded && receipt.bytes == 64)
    }

    private func makeSource() throws -> (source: String, plan: FileTransferPlan) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let a = root.appending(path: "folder/a")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "folder/z-empty"), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: a.appending(path: "1.txt"))
        try Data("2".utf8).write(to: a.appending(path: "2.txt"))
        let listing = try LocalFiles.list(root.path)
        return (listing.path, FileTransferPlan(direction: .local, source: listing.path, destination: "/remote",
            entries: listing.entries, replacing: []))
    }
}

private func row(_ name: String, _ kind: FileEntry.Kind = .regular) -> FileEntry {
    FileEntry(name: name, kind: kind, size: kind == .regular ? 1 : nil, modifiedUnix: 11)
}

private actor Probe: TerminalFileTransport {
    nonisolated let revision = UUID()
    nonisolated let terminal = UUID()
    nonisolated let capabilities: Set<String> = ["sftp.terminal.directory_copy"]
    nonisolated let supportsPreview = false
    nonisolated let supportsResume = true
    private var existing: Set<String>
    private var writes: [FileRequest] = []
    let unknown: Bool
    let paused: Bool
    let confirmed: UUID?
    let pausedID: UUID?

    init(existing: Set<String> = [], unknown: Bool = false, paused: Bool = false,
         confirmed: UUID? = nil, pausedID: UUID? = nil) {
        self.existing = existing
        self.unknown = unknown
        self.paused = paused
        self.confirmed = confirmed
        self.pausedID = pausedID
    }

    func requests() -> [FileRequest] { writes }
    func list(_ path: String) async throws -> FileListing {
        guard path == "/remote" || existing.contains(path) else {
            if path == "." { return FileListing(path: "/remote", entries: []) }
            throw DaemonError(message: "Missing \(path)")
        }
        return FileListing(path: path, entries: existing.filter { FilePath.parent($0) == path }.map {
            row(($0 as NSString).lastPathComponent, .directory)
        })
    }
    func run(_ request: FileRequest) async throws -> FileResult {
        writes.append(request)
        if request.operation == .mkdir { existing.insert(request.path) }
        if request.path.hasSuffix("/2.txt") && unknown {
            throw DaemonError(message: "Response unavailable", kind: .resultUnknown)
        }
        if request.path.hasSuffix("/2.txt") && paused {
            throw DaemonError(message: "Cancelled", status: 410, kind: .response)
        }
        return FileResult(ok: true, bytes: 1, resumedFrom: nil)
    }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { throw CancellationError() }
    func progress(_ id: UUID) async throws -> FileProgress { throw CancellationError() }
    func cancel(_ id: UUID) async throws {}
    func directoryReceipt(_ id: UUID) async throws -> DirectoryTransferReceipt? {
        if id == confirmed { return DirectoryTransferReceipt(status: .succeeded, bytes: 1) }
        if id == pausedID { return DirectoryTransferReceipt(status: .paused, bytes: nil) }
        return nil
    }
}
