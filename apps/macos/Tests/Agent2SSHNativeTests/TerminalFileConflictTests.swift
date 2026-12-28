import CryptoKit
import Foundation
import Testing
@testable import Agent2SSHNative

private actor ConflictFileTransport: TerminalFileTransport {
    nonisolated let revision = UUID()
    nonisolated let terminal = UUID()
    nonisolated let capabilities: Set<String>
    nonisolated let supportsPreview = false
    nonisolated let supportsResume = true
    private var contents = Data("east".utf8)
    private var fingerprintGate: TestReplyGate?
    private var readFailure = false
    private var copyFailure = false
    private(set) var copies: [FileRequest] = []

    init(supportsConditions: Bool = true) {
        capabilities = supportsConditions ? ["sftp.terminal.directory_copy"] : []
    }

    func list(_ path: String) async throws -> FileListing {
        FileListing(path: path, entries: [FileEntry(name: "probe.txt", kind: .regular,
            size: UInt64(contents.count), modifiedUnix: 1_700_000_000)])
    }

    func run(_ request: FileRequest) async throws -> FileResult {
        switch request.operation {
        case .directoryFingerprint:
            if let fingerprintGate { await fingerprintGate.pause() }
            if readFailure { throw DaemonError(message: "synthetic read refused", status: 403) }
            return FileResult(ok: true, bytes: nil, resumedFrom: nil, sha256: Self.fingerprint(contents))
        case .upload, .download:
            copies.append(request)
            if copyFailure { throw DaemonError(message: "synthetic interruption", status: 400) }
            return FileResult(ok: true, bytes: 4, resumedFrom: nil)
        default:
            Issue.record("Unexpected file operation \(request.operation)")
            return FileResult(ok: false, bytes: nil, resumedFrom: nil)
        }
    }

    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
        throw CocoaError(.featureUnsupported)
    }
    func progress(_ id: UUID) async throws -> FileProgress { FileProgress(bytes: 0, total: 4, resumedFrom: nil) }
    func cancel(_ id: UUID) async throws {}

    func setContents(_ text: String) { contents = Data(text.utf8) }
    func gateFingerprint(_ gate: TestReplyGate) { fingerprintGate = gate }
    func refuseRead() { readFailure = true }
    func refuseCopy(_ refused: Bool) { copyFailure = refused }

    nonisolated static func fingerprint(_ contents: Data) -> String {
        SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
    }
}

@MainActor
private struct ConflictFixture {
    let directory: URL
    let localFile: URL
    let files = TerminalFiles()
    let transport: ConflictFileTransport

    init(transport: ConflictFileTransport = ConflictFileTransport()) throws {
        self.transport = transport
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        localFile = directory.appending(path: "probe.txt")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try writeLocal("west")
        files.bind(transport)
        files.navigate(.local, directory.path)
        files.navigate(.remote, "/srv")
    }

    func writeLocal(_ contents: String) throws {
        try Data(contents.utf8).write(to: localFile)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: localFile.path)
    }

    func begin(_ side: FileSide) async throws {
        try await waitForTestState { files.local.settled && files.remote.settled }
        let entry = try #require(files.browser(side).entries.first)
        let plan = try files.plan(side, entries: [entry])
        files.transfer(plan, host: "fixture")
        await files.waitForWorkForTest()
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

@Test @MainActor func uploadSameSizeAndTimeChangeInvalidatesConfirmation() async throws {
    let fixture = try ConflictFixture()
    defer { fixture.cleanup() }
    let files = fixture.files
    let transport = fixture.transport
    try await fixture.begin(.local)
    let before = try #require(files.fileConflict?.comparison)
    #expect(before.source.version == before.destination.version)
    #expect(before.source.fingerprint != before.destination.fingerprint)
    #expect(files.fileConflict?.source.path == FilePath.join(files.local.path, "probe.txt"))
    #expect(files.fileConflict?.destination.path == "/srv/probe.txt")

    await transport.setContents("noon")
    files.confirmFileConflict()
    await files.waitForWorkForTest()
    let after = try #require(files.fileConflict?.comparison)
    #expect(after.destination.version == before.destination.version)
    #expect(after.destination.fingerprint != before.destination.fingerprint)
    #expect(files.fileConflict?.message == TerminalFileConflict.changed.message)
    #expect(await transport.copies.isEmpty)

    files.confirmFileConflict()
    await files.waitForWorkForTest()
    let request = try #require(await transport.copies.first)
    #expect(await transport.copies.count == 1)
    #expect(request.operation == .upload)
    #expect(request.replace == true)
    #expect(request.path == "/srv/probe.txt")
    #expect(request.directoryCopy == after.condition)
}

@Test @MainActor func downloadSameSizeAndTimeChangeLeavesLocalDestinationIntact() async throws {
    let fixture = try ConflictFixture()
    defer { fixture.cleanup() }
    let files = fixture.files
    try await fixture.begin(.remote)
    let before = try #require(files.fileConflict?.comparison)
    try fixture.writeLocal("dusk")

    files.confirmFileConflict()
    await files.waitForWorkForTest()
    let after = try #require(files.fileConflict?.comparison)
    #expect(after.destination.version == before.destination.version)
    #expect(after.destination.fingerprint != before.destination.fingerprint)
    #expect(files.fileConflict?.message == TerminalFileConflict.changed.message)
    #expect(await fixture.transport.copies.isEmpty)
    #expect(try String(contentsOf: fixture.localFile, encoding: .utf8) == "dusk")

    files.locateFileConflict()
    try await waitForTestState { files.local.reveal != nil }
    #expect(files.local.reveal?.entry == Data("probe.txt".utf8))
    #expect(files.fileConflict == nil)
    #expect(await fixture.transport.copies.isEmpty)
}

@Test @MainActor func cancelDuringConfirmationDiscardsLateFingerprint() async throws {
    let fixture = try ConflictFixture()
    defer { fixture.cleanup() }
    let files = fixture.files
    try await fixture.begin(.local)
    let gate = TestReplyGate()
    await fixture.transport.gateFingerprint(gate)
    defer { gate.release() }

    files.confirmFileConflict()
    try await gate.waitForRequest()
    files.cancelFileConflict()
    gate.release()
    #expect(files.fileConflict == nil)
    #expect(files.task == nil)
    #expect(await fixture.transport.copies.isEmpty)
}

@Test(arguments: [true, false]) @MainActor func unverifiableConflictsStayReadOnly(supportsConditions: Bool) async throws {
    let transport = ConflictFileTransport(supportsConditions: supportsConditions)
    await transport.refuseRead()
    let fixture = try ConflictFixture(transport: transport)
    defer { fixture.cleanup() }
    try await fixture.begin(.local)
    let review = try #require(fixture.files.fileConflict)
    #expect(!review.checking)
    #expect(review.comparison == nil)
    #expect(review.message?.contains(supportsConditions ? "synthetic read refused" : TerminalFileConflict.unverified.message) == true)
    fixture.files.confirmFileConflict()
    #expect(await transport.copies.isEmpty)
}

@Test @MainActor func protectedContinuationRetainsTransferIDAndDestinationCondition() async throws {
    let fixture = try ConflictFixture()
    defer { fixture.cleanup() }
    let files = fixture.files
    let transport = fixture.transport
    try await fixture.begin(.remote)
    let comparison = try #require(files.fileConflict?.comparison)
    await transport.refuseCopy(true)
    files.confirmFileConflict()
    await files.waitForWorkForTest()
    let row = try #require(files.task?.files.first)
    #expect(row.canContinue)

    await transport.refuseCopy(false)
    files.continueFile(row.id)
    await files.waitForWorkForTest()
    let requests = await transport.copies
    #expect(requests.count == 2)
    #expect(requests.allSatisfy { $0.transferId == row.id && $0.directoryCopy == comparison.condition })
    #expect(files.task?.state == .finished)
}

@Test @MainActor func changedTargetBlocksProtectedContinuationAndRestart() async throws {
    let fixture = try ConflictFixture()
    defer { fixture.cleanup() }
    let files = fixture.files
    let transport = fixture.transport
    try await fixture.begin(.local)
    await transport.refuseCopy(true)
    files.confirmFileConflict()
    await files.waitForWorkForTest()
    let row = try #require(files.task?.files.first)

    await transport.setContents("dusk")
    files.continueFile(row.id)
    await files.waitForWorkForTest()
    #expect(files.task?.files.first?.state == .restartRequired)
    #expect(await transport.copies.count == 1)
    files.restartFile(row.id)
    #expect(await transport.copies.count == 1)
}
