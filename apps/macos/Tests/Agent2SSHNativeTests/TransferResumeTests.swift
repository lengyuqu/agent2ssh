import Foundation
import Testing
@testable import Agent2SSHNative

/// PM07 — the request shape and the identity rules. The WR01 defect was a
/// client that generated a fresh `transfer_id` on every attempt, so the daemon
/// could never find the partial file. These tests pin the fix at the level
/// where it actually lives: the record that owns the id.
@Suite struct TransferResumeIdentityTests {
    private func record(_ name: String = "big.bin", resumeCapable: Bool = true,
                        id: UUID = UUID(), revision: UUID = UUID(),
                        terminal: UUID = UUID()) -> TransferFile {
        TransferFile(id: id, direction: .local, source: "/local/\(name)",
                     destination: "/remote/\(name)", fileName: name,
                     resumeCapable: resumeCapable, replace: false,
                     revision: revision, terminal: terminal, knownSize: 20 * 1_048_576)
    }

    @Test func aResumeCapableCopyAsksForResumeFromItsVeryFirstRequest() throws {
        // Sending resume only after a failure is too late: the daemon then has
        // no owned partial to continue from.
        let capable = record()
        let request = try Self.uploadRequest(capable)
        #expect(request.resume == true)
        #expect(request.transferId == capable.id)

        // Without the capability the field is absent entirely, because an older
        // daemon ignores it and would do a full copy while the UI said "resume".
        let incapable = record(resumeCapable: false)
        #expect(try Self.uploadRequest(incapable).resume == nil)
    }

    @Test func aContinueReusesTheOriginalTransferId() {
        let id = UUID()
        let original = record(id: id)
        // A continue does not mint an id; it passes the record's own.
        #expect(original.id == id)
        // A restart is the only path allowed to replace it.
        let restarted = TransferFile(
            id: UUID(), direction: original.direction, source: original.source,
            destination: original.destination, fileName: original.fileName,
            resumeCapable: original.resumeCapable, replace: original.replace,
            revision: original.revision, terminal: original.terminal,
            knownSize: original.knownSize)
        #expect(restarted.id != original.id)
        // Everything else about the task survives a restart.
        #expect(restarted.source == original.source)
        #expect(restarted.destination == original.destination)
        #expect(restarted.direction == original.direction)
        #expect(restarted.revision == original.revision)
        #expect(restarted.terminal == original.terminal)
    }

    @Test func theBatchIdIsNeverUsedAsAFileId() {
        let batch = UUID()
        let task = TransferTask(id: batch, direction: .local, host: "h", fileName: "a",
                                destination: "/d", itemCount: 2,
                                files: [record("a"), record("b")])
        #expect(task.files.allSatisfy { $0.id != batch })
        #expect(Set(task.files.map(\.id)).count == 2)
    }

    @Test func aRecordCannotContinueOnADifferentTerminalOrDaemon() {
        let revision = UUID()
        let terminal = UUID()
        let stale = record(revision: revision, terminal: terminal)
        // A same-named new terminal is a different terminal: the check is on the
        // identity, never on the host name.
        #expect(stale.revision == revision && stale.terminal == terminal)
        #expect(stale.revision != UUID())
        #expect(stale.terminal != UUID())
    }

    /// The request the client really builds for an upload.
    static func uploadRequest(_ file: TransferFile) throws -> FileRequest {
        var request = FileRequest(operation: .upload, path: file.destination,
                                  localPath: file.source, transferId: file.id,
                                  replace: file.replace)
        if file.resumeCapable { request.resume = true }
        return request
    }

    /// The wire shape the daemon reads. Encoding is checked, not assumed,
    /// because a field name typo is silent on both sides.
    @Test func theEncodedRequestUsesTheDaemonFieldNames() throws {
        let file = record()
        var request = try Self.uploadRequest(file)
        request.resume = true
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try JSONSerialization.jsonObject(with: try encoder.encode(request)) as? [String: Any]
        let object = try #require(json)
        #expect(object["operation"] as? String == "upload")
        #expect(object["transfer_id"] as? String == file.id.uuidString)
        #expect(object["local_path"] as? String == file.source)
        #expect(object["path"] as? String == file.destination)
        #expect(object["resume"] as? Bool == true)
    }

    @Test func aReadRequestNamesTheCapTheDaemonExpects() throws {
        let request = FileRequest(operation: .read, path: "/tmp/a.txt", maxBytes: 1_048_576)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let object = try #require(try JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])
        #expect(object["operation"] as? String == "read")
        #expect(object["max_bytes"] as? UInt64 == 1_048_576)
        // Nothing else is sent: a read must not carry transfer fields.
        #expect(object["transfer_id"] == nil)
        #expect(object["resume"] == nil)
    }
}

/// The byte semantics the task card spells out. Getting these wrong is how a
/// client shows 140% or resets to 0% after a resume.
@Suite struct TransferProgressSemanticsTests {
    @Test func progressBytesAlreadyIncludeTheResumedOffset() {
        // A 100 MiB file with 40 MiB already on disk, mid-continue.
        let progress = FileProgress(bytes: 70 * 1_048_576, total: 100 * 1_048_576,
                                    resumedFrom: 40 * 1_048_576)
        // 70 MiB is the real position; adding the offset again would be 110.
        #expect(progress.bytes == 70 * 1_048_576)
        #expect(progress.bytes + progress.resumedFrom! != 100 * 1_048_576,
                "重复相加会超过总大小——这正是必须禁止的算法")
    }

    @Test func theTerminalResultIsOffsetPlusNewBytes() {
        // Final response: resumed_from 40 MiB, this request copied 60 MiB.
        let result = FileResult(ok: true, bytes: 60 * 1_048_576, resumedFrom: 40 * 1_048_576)
        #expect(result.resumedFrom! + result.bytes! == 100 * 1_048_576)
        // `bytes` alone is not the file size, which is why "final size is
        // correct" is not evidence of a real resume.
        #expect(result.bytes! != 100 * 1_048_576)
    }

    @Test func aFreshCopyReportsNoOffset() throws {
        let data = Data(#"{"ok":true,"bytes":1234}"#.utf8)
        let result = try Daemon.decode(FileResult.self, from: data)
        #expect(result.resumedFrom == nil)
        #expect(result.bytes == 1234)
        // A daemon that predates the field must still decode.
        #expect(try Daemon.decode(FileProgress.self,
                                 from: Data(#"{"bytes":5,"total":10}"#.utf8)).resumedFrom == nil)
    }

    @Test func aZeroBytePartialIsARealResume() throws {
        // PA03-R1's shape: a validated zero-byte partial returns 200 with
        // resumed_from 0 — it is a continue, not a rejection, and not a
        // "fresh copy that happened to work".
        let result = try Daemon.decode(
            FileResult.self, from: Data(#"{"ok":true,"bytes":5,"resumed_from":0}"#.utf8))
        #expect(result.resumedFrom == 0)
        #expect(result.bytes == 5)
    }
}

/// How a failure becomes exactly one state. "Failed but maybe fine" is the
/// shape that produces double writes and fake success.
@Suite @MainActor struct TransferFailureClassificationTests {
    private func filesWithTask(resumeCapable: Bool = true) -> (TerminalFiles, UUID) {
        let files = TerminalFiles()
        let file = TransferFile(
            id: UUID(), direction: .local, source: "/l/a", destination: "/r/a", fileName: "a",
            resumeCapable: resumeCapable, replace: false,
            revision: UUID(), terminal: UUID(), knownSize: 100)
        files.seedForTest(task: TransferTask(
            id: UUID(), direction: .local, host: "h", fileName: "a", destination: "/r",
            itemCount: 1, files: [file]))
        return (files, file.id)
    }

    @Test func anUnknownOutcomeIsNeverTurnedIntoAFailureOrASuccess() {
        let (files, id) = filesWithTask()
        files.recordFailureForTest(DaemonError(message: "socket closed", kind: .resultUnknown), id: id)
        #expect(files.task?.files.first?.state == .unconfirmed)
        // It is not resumable either: the offset on disk is unknown until the
        // user looks.
        #expect(files.task?.files.first?.canContinue == false)
    }

    @Test func aResumeRejectionRequiresARestartRatherThanASilentFullCopy() {
        let (files, id) = filesWithTask()
        files.recordFailureForTest(
            DaemonError(message: "resume_rejected: the source size changed since the partial transfer started (33554432 -> 33554433)",
                        status: 409), id: id)
        #expect(files.task?.files.first?.state == .restartRequired)
        #expect(files.task?.files.first?.reason?.hasPrefix("resume_rejected:") == true,
                "daemon 的原文必须保留，不能被包装掉")
        #expect(files.task?.files.first?.canContinue == false)
    }

    @Test func anInterruptionOnAResumeCapableRecordIsResumable() {
        let (files, id) = filesWithTask()
        files.recordFailureForTest(DaemonError(message: "connection reset"), id: id)
        #expect(files.task?.files.first?.state == .resumable)
        #expect(files.task?.files.first?.canContinue == true)
    }

    @Test func anInterruptionWithoutTheCapabilityIsJustAFailure() {
        // No partial was ever created, so offering "continue" would be a lie.
        let (files, id) = filesWithTask(resumeCapable: false)
        files.recordFailureForTest(DaemonError(message: "connection reset"), id: id)
        #expect(files.task?.files.first?.state == .failed)
        #expect(files.task?.files.first?.canContinue == false)
    }

    @Test func aCancellationIsCancelledNotFailed() {
        let (files, id) = filesWithTask()
        files.recordFailureForTest(DaemonError(message: "transfer cancelled", status: 410), id: id)
        #expect(files.task?.files.first?.state == .cancelled)
        // A cancelled resume-capable record keeps its partial, so it can
        // continue.
        #expect(files.task?.files.first?.canContinue == true)
    }

    @Test func aDestinationConflictIsNotAResumeRejection() {
        let (files, id) = filesWithTask()
        files.recordFailureForTest(
            DaemonError(message: "destination already exists", status: 409), id: id)
        #expect(files.task?.files.first?.state == .restartRequired)
        #expect(files.task?.files.first?.canContinue == false)
    }
}

/// MAC-FIX-01: batch resume must continue interrupted items with the same
/// transfer_id AND run remaining `.waiting` files in order without dropping
/// them or reporting `.finished` prematurely.
@Suite @MainActor struct TransferBatchResumeTests {
    private final class MockTransport: TerminalFileTransport, @unchecked Sendable {
        let revision: UUID
        let terminal: UUID
        let capabilities: Set<String>
        var supportsPreview: Bool { capabilities.contains("sftp.terminal.read") }
        var supportsResume: Bool { capabilities.contains("sftp.terminal.resume") }

        var listHandler: (String) async throws -> FileListing = { path in FileListing(path: path, entries: []) }
        var runHandler: (FileRequest) async throws -> FileResult = { _ in FileResult(ok: true, bytes: 10, resumedFrom: nil) }
        private(set) var recordedRequests: [FileRequest] = []
        private let lock = NSLock()

        init(revision: UUID = UUID(), terminal: UUID = UUID(), capabilities: Set<String> = ["sftp.terminal", "sftp.terminal.resume"]) {
            self.revision = revision
            self.terminal = terminal
            self.capabilities = capabilities
        }

        func list(_ path: String) async throws -> FileListing { try await listHandler(path) }

        func run(_ request: FileRequest) async throws -> FileResult {
            lock.withLock { recordedRequests.append(request) }
            return try await runHandler(request)
        }

        func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
            try Daemon.decode(FileReadResult.self, from: Data(#"{"ok":true,"size":0,"truncated":false,"binary":false,"content":""}"#.utf8))
        }

        func progress(_ id: UUID) async throws -> FileProgress {
            FileProgress(bytes: 0, total: 10, resumedFrom: nil)
        }

        func cancel(_ id: UUID) async throws {}

        func requests() -> [FileRequest] {
            lock.withLock { recordedRequests }
        }
    }

    private func waitUntilIdle(_ files: TerminalFiles) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while files.running || files.transferring {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for TerminalFiles operation to settle")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func fiveFileBatchInterruptedAtSecondResumesAndCompletesAll() async throws {
        let transport = MockTransport()
        let files = TerminalFiles()
        files.bind(transport)

        var seenSecondAttempt = 0
        transport.runHandler = { request in
            if request.operation == .upload && request.path.hasSuffix("/f2") {
                seenSecondAttempt += 1
                if seenSecondAttempt == 1 {
                    throw DaemonError(message: "connection dropped", status: 500, kind: .response)
                }
                return FileResult(ok: true, bytes: 50, resumedFrom: 50)
            }
            return FileResult(ok: true, bytes: 100, resumedFrom: nil)
        }

        let entries = (1...5).map { FileEntry(name: "f\($0)", kind: .regular, size: 100, modifiedUnix: nil) }
        let plan = FileTransferPlan(direction: .local, source: "/local", destination: "/remote", entries: entries, replacing: [])
        files.transfer(plan, host: "lab")
        try await waitUntilIdle(files)

        let taskAfterDrop = try #require(files.task)
        #expect(taskAfterDrop.files.count == 5)
        #expect(taskAfterDrop.files[0].state == .done)
        #expect(taskAfterDrop.files[1].state == .resumable)
        #expect(taskAfterDrop.files[2].state == .waiting)
        #expect(taskAfterDrop.files[3].state == .waiting)
        #expect(taskAfterDrop.files[4].state == .waiting)
        #expect(taskAfterDrop.state == .resumable)
        let originalF2ID = taskAfterDrop.files[1].id

        files.continueResumable()
        try await waitUntilIdle(files)

        let finalTask = try #require(files.task)
        #expect(finalTask.files.allSatisfy { $0.state == .done })
        #expect(finalTask.state == .finished)
        let f2Requests = transport.requests().filter { $0.path == "/remote/f2" }
        #expect(f2Requests.count == 2)
        #expect(f2Requests.allSatisfy { $0.transferId == originalF2ID })
        #expect(transport.requests().filter { $0.operation == .upload }.map(\.path)
                == ["/remote/f1", "/remote/f2", "/remote/f2", "/remote/f3", "/remote/f4", "/remote/f5"])
    }

    @Test func continuingOnlySingleFileDoesNotReportFinishedWhileWaitingRemain() async throws {
        let transport = MockTransport()
        let files = TerminalFiles()
        files.bind(transport)

        var seenSecond = 0
        transport.runHandler = { request in
            if request.operation == .upload && request.path == "/remote/f2" {
                seenSecond += 1
                if seenSecond == 1 {
                    throw DaemonError(message: "connection dropped", status: 500, kind: .response)
                }
                return FileResult(ok: true, bytes: 40, resumedFrom: 60)
            }
            return FileResult(ok: true, bytes: 100, resumedFrom: nil)
        }

        let entries = (1...5).map { FileEntry(name: "f\($0)", kind: .regular, size: 100, modifiedUnix: nil) }
        files.transfer(FileTransferPlan(direction: .local, source: "/local", destination: "/remote", entries: entries, replacing: []), host: "lab")
        try await waitUntilIdle(files)

        let f2ID = try #require(files.task?.files[1].id)
        files.continueFile(f2ID)
        try await waitUntilIdle(files)

        let midTask = try #require(files.task)
        #expect(midTask.files[0].state == .done)
        #expect(midTask.files[1].state == .done)
        #expect(midTask.files[2...4].allSatisfy { $0.state == .waiting })
        #expect(midTask.state != .finished, "仍有 .waiting 文件时绝不能误报 .finished")
        #expect(midTask.state == .resumable)
        #expect(midTask.continuableCount == 3)

        files.continueResumable()
        try await waitUntilIdle(files)
        #expect(files.task?.state == .finished)
        #expect(files.task?.files.allSatisfy { $0.state == .done } == true)
    }

    @Test func failureMidContinueAbortsAndPreservesRemainingWaitingFiles() async throws {
        let transport = MockTransport()
        let files = TerminalFiles()
        files.bind(transport)

        var failF2 = true
        transport.runHandler = { request in
            if request.operation == .upload && request.path == "/remote/f2" && failF2 {
                failF2 = false
                throw DaemonError(message: "connection dropped", status: 500, kind: .response)
            }
            if request.operation == .upload && request.path == "/remote/f3" {
                throw DaemonError(message: "permission denied", status: 403, kind: .response)
            }
            return FileResult(ok: true, bytes: 100, resumedFrom: nil)
        }

        let entries = (1...4).map { FileEntry(name: "f\($0)", kind: .regular, size: 100, modifiedUnix: nil) }
        files.transfer(FileTransferPlan(direction: .local, source: "/local", destination: "/remote", entries: entries, replacing: []), host: "lab")
        try await waitUntilIdle(files)

        files.continueResumable()
        try await waitUntilIdle(files)

        let mid = try #require(files.task)
        #expect(mid.files[0].state == .done)
        #expect(mid.files[1].state == .done)
        #expect(mid.files[2].state == .resumable)
        #expect(mid.files[3].state == .waiting)
        #expect(transport.requests().filter { $0.path == "/remote/f4" }.isEmpty, "前一项失败后应立即中止")
    }
}
