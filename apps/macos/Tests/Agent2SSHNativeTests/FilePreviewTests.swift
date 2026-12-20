import Foundation
import Testing
@testable import Agent2SSHNative

/// PM06 — the pure gates. No daemon, no socket: every decision the preview
/// makes before any I/O is decided here, so each rule is pinned on its own.
@Suite struct FilePreviewPlannerTests {
    private let remoteWithPreview: Set<String> = ["sftp.terminal", "sftp.terminal.read"]

    @Test func aKnownOversizedFileIsAnsweredFromMetadataWithoutReading() {
        // The listing already says it is too large: the daemon must not be
        // asked, so no content crosses the wire for nothing.
        let plan = FilePreviewPlanner.plan(
            side: .remote, path: "/tmp/big", size: 2 * 1_048_576, kind: .regular,
            capabilities: remoteWithPreview, attachmentBusy: false)
        #expect(plan == .metadataOnly(.truncated(size: 2 * 1_048_576)))

        let local = FilePreviewPlanner.plan(
            side: .local, path: "/tmp/big", size: 2 * 1_048_576, kind: .regular,
            capabilities: [], attachmentBusy: false)
        #expect(local == .metadataOnly(.truncated(size: 2 * 1_048_576)))
    }

    @Test func theBoundaryIsInclusiveAtExactlyTheCap() {
        // 1 MiB exactly is previewable; one byte more is not.
        #expect(FilePreviewPlanner.plan(side: .local, path: "/a", size: 1_048_576,
                                        kind: .regular, capabilities: [], attachmentBusy: false)
                == .local(path: "/a"))
        #expect(FilePreviewPlanner.plan(side: .local, path: "/a", size: 1_048_577,
                                        kind: .regular, capabilities: [], attachmentBusy: false)
                == .metadataOnly(.truncated(size: 1_048_577)))
    }

    @Test func anUnknownSizeStillGoesThroughTheReader() {
        // Without a size the client cannot claim it is too large; the reader
        // enforces the cap itself.
        #expect(FilePreviewPlanner.plan(side: .remote, path: "/tmp/x", size: nil, kind: .regular,
                                        capabilities: remoteWithPreview, attachmentBusy: false)
                == .remote(path: "/tmp/x"))
    }

    @Test func onlyRegularFilesArePreviewable() {
        for (kind, expected) in [
            (FileEntry.Kind.directory, FilePreviewFailure.directory),
            (.symlink, .specialFile),
            (.other, .specialFile)
        ] {
            #expect(FilePreviewPlanner.plan(side: .local, path: "/a", size: 1, kind: kind,
                                            capabilities: [], attachmentBusy: false)
                    == .unavailable(expected))
        }
    }

    @Test func aDaemonWithoutTheCapabilityDisablesRemotePreviewOnly() {
        // The exact WR01-style mistake this guards: assuming an older daemon
        // supports a field it will silently ignore.
        let withoutCapability = FilePreviewPlanner.plan(
            side: .remote, path: "/tmp/x", size: 10, kind: .regular,
            capabilities: ["sftp.terminal"], attachmentBusy: false)
        #expect(withoutCapability == .unavailable(.capabilityMissing))
        // Local preview needs no daemon at all.
        #expect(FilePreviewPlanner.plan(side: .local, path: "/tmp/x", size: 10, kind: .regular,
                                        capabilities: [], attachmentBusy: false) == .local(path: "/tmp/x"))
    }

    @Test func aBusyAttachmentIsNeverBypassed() {
        // A transfer already owns this pane's SFTP attachment. Opening another
        // connection to dodge it is exactly what the contract forbids.
        let busy = FilePreviewPlanner.plan(side: .remote, path: "/tmp/x", size: 10, kind: .regular,
                                           capabilities: remoteWithPreview, attachmentBusy: true)
        #expect(busy == .unavailable(.busy))
    }
}

/// The daemon's answer is turned into a display state without inventing one.
@Suite struct RemotePreviewInterpretationTests {
    private func result(size: UInt64?, truncated: Bool = false, binary: Bool = false,
                        content: String? = nil) -> FileReadResult {
        // Decoded from JSON, because the decoder is what the client really uses
        // and `content` is absent rather than null in the daemon's answer.
        var object: [String: Any] = ["ok": true, "truncated": truncated, "binary": binary]
        if let size { object["size"] = size }
        if let content { object["content"] = content }
        let data = try! JSONSerialization.data(withJSONObject: object)
        return try! JSONDecoder().decode(FileReadResult.self, from: data)
    }

    @Test func completeTextBecomesText() {
        #expect(RemotePreviewInterpretation.interpret(result(size: 5, content: "hello"))
                == .text("hello"))
    }

    @Test func aRealEmptyFileIsNotTheSameAsNoContent() {
        // The distinction the task card calls out: an empty file has content,
        // an answer without content has none.
        #expect(RemotePreviewInterpretation.interpret(result(size: 0, content: "")) == .empty)
        let missing = RemotePreviewInterpretation.interpret(result(size: 0))
        #expect(missing != .empty)
        if case .unreadable = missing {} else {
            Issue.record("缺少 content 不能显示成空文件：\(missing)")
        }
    }

    @Test func truncatedAndBinaryNeverShowText() {
        #expect(RemotePreviewInterpretation.interpret(result(size: 2_097_152, truncated: true))
                == .truncated(size: 2_097_152))
        #expect(RemotePreviewInterpretation.interpret(result(size: 18, binary: true)) == .binary)
        // A truncation flag wins over a stray content field: the daemon's own
        // contract says content is omitted then.
        #expect(RemotePreviewInterpretation.interpret(
            result(size: 9, truncated: true, content: "ignored")) == .truncated(size: 9))
    }
}

/// The local reader enforces the same rules as the daemon, on the real
/// filesystem.
@Suite struct LocalPreviewReaderTests {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("a2s-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func readsUTF8TextIncludingChinese() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("中文 文件.txt")
        try "第一行\nsecond line\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(LocalPreviewReader.read(path: file.path, limit: 1_048_576)
                == .text("第一行\nsecond line\n"))
    }

    @Test func anEmptyFileReadsAsEmptyNotAsAFailure() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("empty.txt")
        try Data().write(to: file)
        #expect(LocalPreviewReader.read(path: file.path, limit: 1_048_576) == .empty)
    }

    @Test func nulBytesAndInvalidUTF8AreClassifiedSeparately() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appendingPathComponent("blob.bin")
        try Data([0x41, 0x00, 0x42]).write(to: binary)
        #expect(LocalPreviewReader.read(path: binary.path, limit: 1_048_576) == .binary)

        let latin1 = root.appendingPathComponent("latin1.txt")
        try Data([0x63, 0x61, 0x66, 0xE9]).write(to: latin1)  // "café" in Latin-1
        #expect(LocalPreviewReader.read(path: latin1.path, limit: 1_048_576) == .nonUTF8)
    }

    @Test func anOversizedFileIsAnsweredWithoutReadingItsContent() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("big.txt")
        try Data(repeating: 0x41, count: 3_000).write(to: file)
        #expect(LocalPreviewReader.read(path: file.path, limit: 1_000) == .truncated(size: 3_000))
    }

    @Test func symlinksAreRefusedRatherThanFollowed() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target.txt")
        try "secret\n".write(to: target, atomically: true, encoding: .utf8)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        // O_NOFOLLOW is what makes this a refusal instead of a read of the
        // target's contents.
        #expect(LocalPreviewReader.read(path: link.path, limit: 1_048_576)
                == .unreadable(.specialFile))
    }

    @Test func directoriesAndMissingFilesReportTheirOwnReason() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(LocalPreviewReader.read(path: root.path, limit: 1_048_576)
                == .unreadable(.directory))
        #expect(LocalPreviewReader.read(path: root.appendingPathComponent("gone").path,
                                       limit: 1_048_576) == .unreadable(.missing))
    }

    @Test func anUnreadableFileIsReportedAsNoPermission() throws {
        let root = try temporaryDirectory()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                   ofItemAtPath: root.appendingPathComponent("locked").path)
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("locked")
        try "nope\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        // Root would bypass the mode bits; the suite must not claim a pass it
        // did not observe.
        try #require(geteuid() != 0, "以 root 运行时无法验证权限拒绝")
        #expect(LocalPreviewReader.read(path: file.path, limit: 1_048_576)
                == .unreadable(.noPermission))
    }

    @Test func aTwoHundredKilobyteFileIsReadExactly() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("medium.txt")
        let lines = (0..<6_000).map { "line \($0): 中文内容 stays intact" }.joined(separator: "\n")
        try lines.write(to: file, atomically: true, encoding: .utf8)
        let read = LocalPreviewReader.read(path: file.path, limit: 1_048_576)
        #expect(read == .text(lines), "200 KiB 文本必须逐字一致")
        #expect(try Data(contentsOf: file).count > 190_000)
    }
}

/// The preview model's ordering and lifetime rules. These are what keep a late
/// answer from painting over a newer preview.
@Suite @MainActor struct FilePreviewModelTests {
    private func request(_ name: String, side: FileSide = .remote) -> FilePreviewRequest {
        FilePreviewRequest(id: UUID(), side: side, path: "/tmp/\(name)", name: name,
                           listedSize: 10, listedModified: nil,
                           revision: UUID(), terminal: side == .remote ? UUID() : nil)
    }

    @Test func anOlderResponseCannotOverwriteANewerPreview() async throws {
        let model = FilePreviewModel()
        let slow = request("slow.txt")
        let fast = request("fast.txt")
        // The first load never finishes before the second is presented.
        model.present(slow) {
            try await Task.sleep(for: .milliseconds(400))
            return .text("slow")
        }
        model.present(fast) { .text("fast") }
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.request?.id == fast.id)
        #expect(model.content == .text("fast"))
        #expect(!model.loading)
    }

    @Test func closingCancelsTheReadInFlight() async throws {
        let model = FilePreviewModel()
        let pending = request("pending.txt")
        model.present(pending) {
            try await Task.sleep(for: .milliseconds(300))
            return .text("late")
        }
        #expect(model.isPresented)
        #expect(model.loading)
        model.close()
        #expect(!model.isPresented)
        try await Task.sleep(for: .milliseconds(400))
        // The cancelled read must not resurrect the panel.
        #expect(model.request == nil)
        #expect(model.content == nil)
    }

    @Test func anImmediateStateNeedsNoIO() {
        let model = FilePreviewModel()
        let oversized = request("big.bin")
        model.present(oversized, content: .truncated(size: 2_097_152))
        #expect(model.content == .truncated(size: 2_097_152))
        #expect(!model.loading)
        #expect(model.isPresented)
    }

    @Test func aSessionThatGoesAwayTakesItsRemotePreviewWithIt() {
        let model = FilePreviewModel()
        model.present(request("remote.txt"), content: .text("x"))
        model.invalidate()
        #expect(!model.isPresented, "远端预览不能比它读取的连接活得更久")

        // A local preview does not depend on the connection.
        model.present(request("local.txt", side: .local), content: .text("x"))
        model.invalidate()
        #expect(model.isPresented)
    }

    @Test func aFailureIsReportedAsItsOwnState() async throws {
        let model = FilePreviewModel()
        model.present(request("gone.txt")) {
            throw DaemonError(message: "the preview path does not exist", status: 400)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.content == .unreadable(.missing))
        #expect(model.detail?.contains("does not exist") == true)
    }
}
