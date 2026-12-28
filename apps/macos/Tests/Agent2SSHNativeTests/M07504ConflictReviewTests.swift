import CryptoKit
import Foundation
import Testing
@testable import Agent2SSHNative

@Test func m07504FingerprintComparisonDoesNotInferContentsFromMetadata() {
    let file = FileEntry(name: "example.txt", kind: .regular, size: 4, modifiedUnix: nil)
    let source = TerminalFileConflict.Snapshot(entry: file, fingerprint: m07504Fingerprint("east"))
    let different = TerminalFileConflict.Snapshot(entry: file, fingerprint: m07504Fingerprint("west"))

    let mismatch = TerminalFileConflict.Comparison(source: source, destination: different)
    #expect(!mismatch.contentsMatch)
    #expect(mismatch.sizeDifference == .same)
    #expect(mismatch.modificationOrder == .unknown)
    #expect(TerminalFileConflict.Comparison(source: source, destination: source).contentsMatch)

    let older = FileEntry(name: file.name, kind: .regular, size: 4, modifiedUnix: 1_700_000_000)
    let newer = FileEntry(name: file.name, kind: .regular, size: 8, modifiedUnix: 1_700_000_001)
    let ordered = TerminalFileConflict.Comparison(
        source: .init(entry: older, fingerprint: source.fingerprint),
        destination: .init(entry: newer, fingerprint: m07504Fingerprint("westwest")))
    #expect(ordered.sizeDifference == .destinationLarger(4))
    #expect(ordered.modificationOrder == .destinationNewer)
}

@Test @MainActor func m07504RecheckAndSkipNeverWriteFiles() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let name = "同名文件.txt"
    let local = directory.appending(path: name)
    try Data("east".utf8).write(to: local)

    let transport = M07504ConflictTransport(name: name)
    let files = TerminalFiles()
    files.bind(transport)
    files.navigate(.local, directory.path)
    files.navigate(.remote, "/target")
    try await waitForTestState { files.local.settled && files.remote.settled }
    let entry = try #require(files.local.entries.first)
    files.transfer(try files.plan(.local, entries: [entry]), host: "fixture")
    await files.waitForWorkForTest()
    #expect(files.fileConflict?.comparison == nil)
    #expect(files.fileConflict?.message == "Fingerprint unavailable")

    await transport.setContents("east")
    files.recheckFileConflict()
    await files.waitForWorkForTest()
    #expect(files.fileConflict?.comparison?.contentsMatch == true)
    #expect(files.fileConflict?.comparison?.modificationOrder == .unknown)
    #expect(files.task == nil)

    await transport.setContents("west")
    files.skipIdenticalFileConflict()
    await files.waitForWorkForTest()
    #expect(files.fileConflict?.message == TerminalFileConflict.changed.message)
    #expect(files.fileConflict?.comparison?.contentsMatch == false)
    #expect(files.fileConflict?.comparison?.sizeDifference == .same)
    #expect(files.task == nil)

    await transport.setContents("east")
    files.recheckFileConflict()
    await files.waitForWorkForTest()
    files.skipIdenticalFileConflict()
    await files.waitForWorkForTest()
    #expect(files.fileConflict == nil)
    #expect(files.task == nil)
    #expect(await transport.writes == 0)
    #expect(try String(contentsOf: local, encoding: .utf8) == "east")
}

@Test @MainActor func m07504ConflictFilterPreservesChoicesAndResolvedCopyName() async throws {
    let name = "同名文件.txt"
    let occupiedName = "同名文件 (1).txt"
    let conflict = FileEntry(name: name, kind: .regular, size: 4, modifiedUnix: nil)
    let ordinary = FileEntry(name: "普通文件.txt", kind: .regular, size: 4, modifiedUnix: nil)
    let occupied = FileEntry(name: occupiedName, kind: .regular, size: 4, modifiedUnix: nil)
    let plan = FileTransferPlan(direction: .local, source: "/source", destination: "/target",
                                entries: [conflict, ordinary], replacing: [conflict.id])
    let preview = try await DirectoryTransferPreview.build(plan: plan,
        host: "fixture", terminal: UUID(), revision: UUID(), targetNames: .init(local: false),
        list: { side, path in
            FileListing(path: path, entries: side == .local ? [conflict, ordinary] : [conflict, occupied])
        }, fingerprint: { _, _ in m07504Fingerprint("east") })
    let conflicts = preview.conflicts
    let row = try #require(conflicts.first)
    var review = DirectoryTransferReview()
    #expect(review.counts(for: conflicts) == [.skip: 1])

    review.choose(.keepBoth, for: row)
    let all = try review.outcome(for: preview, conflicts: conflicts)
    #expect(all.ordinary.map(\.source) == ["/source/普通文件.txt"])
    #expect(all.copies[row.id] == "/target/同名文件 (2).txt")
    #expect(all.stepCount == 2)
    #expect(all.skipped == 0)

    review.conflictsOnly = true
    let filtered = try review.outcome(for: preview, conflicts: conflicts)
    #expect(filtered.ordinary.isEmpty)
    #expect(filtered.copies == all.copies)
    #expect(review.counts(for: conflicts) == [.keepBoth: 1])
    #expect(review.choices == [row.id: .keepBoth])

    review.conflictsOnly = false
    #expect(try review.outcome(for: preview, conflicts: conflicts).ordinary.map(\.id) == all.ordinary.map(\.id))
}

private func m07504Fingerprint(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
}

private actor M07504ConflictTransport: TerminalFileTransport {
    nonisolated let revision = UUID()
    nonisolated let terminal = UUID()
    nonisolated let capabilities: Set<String> = ["sftp.terminal.directory_copy"]
    nonisolated let supportsPreview = false
    nonisolated let supportsResume = false
    let name: String
    private var contents: String?
    private(set) var writes = 0

    init(name: String) { self.name = name }

    func setContents(_ contents: String) { self.contents = contents }

    func list(_ path: String) async throws -> FileListing {
        FileListing(path: path, entries: [FileEntry(name: name, kind: .regular, size: 4, modifiedUnix: nil)])
    }

    func run(_ request: FileRequest) async throws -> FileResult {
        guard request.operation == .directoryFingerprint else {
            writes += 1
            throw CocoaError(.featureUnsupported)
        }
        guard let contents else { throw DaemonError(message: "Fingerprint unavailable") }
        return FileResult(ok: true, bytes: nil, resumedFrom: nil, sha256: m07504Fingerprint(contents))
    }

    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
        throw CocoaError(.featureUnsupported)
    }

    func progress(_ id: UUID) async throws -> FileProgress { FileProgress(bytes: 0, total: nil, resumedFrom: nil) }
    func cancel(_ id: UUID) async throws {}
}
