import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Fakes

@MainActor
final class EditorTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var opened = false
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
final class FakeEditorServer {
    var bytes: Data
    var missing = false
    var mode: Int = 0o644
    var writeCount = 0
    var mtime: UInt64 = 1_700_000_000

    init(bytes: Data) { self.bytes = bytes }
}

@MainActor
final class FakeEditorTransport: RemoteEditorTransport {
    var capability = true
    var instanceCurrent = true
    var routeCurrent = true

    let server: FakeEditorServer
    var readCount = 0
    var writeAttempts = 0
    var lastWrittenExpectedSHA256: String?

    var pageTruncated = false
    var sizeMismatch = false
    var failNextRead: (any Error)?
    var failWriteBeforeApply: (any Error)?
    var dropReplyAfterWrite = false
    var simulateVerifiedFalse = false
    var simulateMissingOnWrite = false

    /// Holds writes after precondition check? No — holds *before* applying to
    /// the fake server, so external edits in that window also race honestly.
    var writeGate: EditorTestGate?
    var nextReadGate: EditorTestGate?
    var onWriteStarted: (@MainActor () -> Void)?

    init(server: FakeEditorServer) { self.server = server }

    func hasBoundRouteCapability() -> Bool { capability }

    func isInstanceCurrent(_ revision: UUID) -> Bool { instanceCurrent }

    func isRouteCurrent(_ route: SharedHostRoute) -> Bool { routeCurrent }

    func readFile(_ target: RemoteEditorTarget) async throws -> RemoteEditorReadPage {
        readCount += 1
        if let gate = nextReadGate {
            nextReadGate = nil
            await gate.wait()
        }
        if let error = failNextRead {
            failNextRead = nil
            throw error
        }
        let payload = server.bytes
        return RemoteEditorReadPage(
            bytes: payload,
            reportedSize: sizeMismatch ? UInt64(payload.count + 7) : UInt64(payload.count),
            modifiedUnix: server.mtime,
            truncated: pageTruncated,
            sha256: RemoteTextEncoding.sha256Hex(payload))
    }

    func writeFile(_ target: RemoteEditorTarget, bytes: Data,
                   expectedSHA256: String) async throws -> RemoteEditorWriteOutcome {
        writeAttempts += 1
        lastWrittenExpectedSHA256 = expectedSHA256
        onWriteStarted?()
        if let gate = writeGate { await gate.wait() }
        if let error = failWriteBeforeApply {
            failWriteBeforeApply = nil
            throw error
        }
        if simulateMissingOnWrite || server.missing {
            throw DaemonError(message: "remote file creation or replacement conflict", status: 400,
                              kind: .response, code: "sftp_conflict")
        }
        let currentDigest = RemoteTextEncoding.sha256Hex(server.bytes)
        guard currentDigest == expectedSHA256.lowercased() else {
            throw DaemonError(message: "remote file content conflict: \(target.path)", status: 400,
                              kind: .response, code: "sftp_conflict")
        }
        server.bytes = bytes
        server.writeCount += 1
        server.mtime += 1
        let digest = RemoteTextEncoding.sha256Hex(bytes)
        if dropReplyAfterWrite {
            dropReplyAfterWrite = false
            throw DaemonError(message: "connection closed before response", status: nil,
                              kind: .resultUnknown)
        }
        return RemoteEditorWriteOutcome(
            path: target.path, size: UInt64(bytes.count), sha256: digest,
            replaced: true, verified: simulateVerifiedFalse ? false : true,
            verificationError: simulateVerifiedFalse ? "simulated verification failure" : nil)
    }
}

@MainActor
private func makeTestTarget(paneID: UUID = UUID(), alias: String = "alpha",
                            port: Int = 22_101, revision: UUID = UUID()) -> RemoteEditorTarget {
    let host = Agent2SSHNative.Host(name: alias, host: "127.0.0.1", user: "tester",
                                   port: port, keyPath: "/tmp/test-key")
    let route = SharedHostRoute(alias: alias, hosts: [host], proxies: [])!
    return RemoteEditorTarget(
        paneID: paneID, attachmentID: UUID(), originTitle: alias,
        host: alias, path: "/srv/notes.txt", name: "notes.txt",
        revision: revision, route: route)
}

@MainActor
private func makeDraft(initial: Data,
                       transport: FakeEditorTransport? = nil,
                       target: RemoteEditorTarget = makeTestTarget()) -> (RemoteDraftModel, FakeEditorTransport) {
    let fake = transport ?? FakeEditorTransport(server: FakeEditorServer(bytes: initial))
    let model = RemoteDraftModel(target: target, transport: fake, originAlive: { true }, onClose: { _ in })
    return (model, fake)
}

// MARK: - Codec & byte-preservation

@Suite struct RemoteTextCodecTests {
    @Test func bomCRLFChineseEmojiTabsAndTrailingNewlineRoundTripByteIdentically() throws {
        let text = "中文\t🚀\r\n第二行 \"引号\"\r\n"
        var bytes = Data([0xEF, 0xBB, 0xBF])
        bytes.append(Data(text.utf8))
        let (decoded, encoding) = try RemoteTextEncoding.decode(bytes).get()
        #expect(encoding.hasBOM)
        #expect(encoding.newline == "\r\n")
        #expect(!decoded.hasPrefix("\u{FEFF}"), "Foundation stripped BOM; model must own it explicitly")
        #expect(decoded == text)
        #expect(encoding.encode(decoded) == bytes, "untouched decode→encode must be byte-identical")
    }

    @Test func lfWithoutTrailingNewlineAndTabsAreNotNormalized() throws {
        let text = "a\tb\nc"
        let (decoded, encoding) = try RemoteTextEncoding.decode(Data(text.utf8)).get()
        #expect(!encoding.hasBOM)
        #expect(encoding.newline == "\n")
        #expect(encoding.encode(decoded) == Data(text.utf8))
    }

    @Test func insertedNewlinesFollowDocumentConventionUsingScalars() {
        let crlf = RemoteTextEncoding(hasBOM: false, newline: "\r\n")
        #expect(crlf.normalizeInsertedNewlines("a\nb\r\nc\rd") == "a\r\nb\r\nc\r\nd")
        let lf = RemoteTextEncoding(hasBOM: false, newline: "\n")
        #expect(lf.normalizeInsertedNewlines("a\nb\r\nc\rd") == "a\nb\nc\nd")
    }

    @Test func binaryNonUTF8AndSizeLimitsAreClassifiedSeparately() throws {
        if case .failure(let f1) = RemoteTextEncoding.decode(Data([0x61, 0, 0x62])) { #expect(f1 == .binary) } else { Issue.record("expected binary") }
        if case .failure(let f2) = RemoteTextEncoding.decode(Data([0xFF, 0xFE, 0xC3])) { #expect(f2 == .nonUTF8) } else { Issue.record("expected nonUTF8") }
        let exact = Data(repeating: 0x61, count: RemoteEditorLimits.maxBytes)
        #expect(try RemoteTextEncoding.decode(exact).get().1.newline == "\n")
        let over = Data(repeating: 0x61, count: RemoteEditorLimits.maxBytes + 1)
        if case .failure(.tooLarge) = RemoteTextEncoding.decode(over) {} else {
            Issue.record("expected tooLarge for cap+1")
        }
    }

    @Test @MainActor func nfcVsNfdByteDifferenceIsDirtyEvenThoughSwiftStringsAreEqual() async {
        let (model, fake) = makeDraft(initial: Data("é".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        #expect(!model.isDirty)
        let nfd = "e\u{301}"
        #expect(nfd == "é", "Swift == is canonical-equivalent — that is the trap being pinned")
        model.updateText(nfd)
        #expect(model.isDirty, "dirty check must compare UTF-8 bytes, not canonical-equivalent strings")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.server.bytes == Data(nfd.utf8))
    }
}

// MARK: - Model state machine

@Suite @MainActor struct RemoteEditorModelTests {
    @Test func openBuildsFullByteBaselineAndRefusesTruncatedOrShrankReads() async {
        let bytes = Data("hello 世界\n".utf8)
        let (model, fake) = makeDraft(initial: bytes)
        model.startLoad()
        await model.waitForLoadForTest()
        #expect(model.loaded)
        #expect(model.text == "hello 世界\n")
        #expect(model.baselineSHA256 == RemoteTextEncoding.sha256Hex(bytes))
        #expect(!model.isDirty)

        // Truncated preview-style fragment must never become an overwrite baseline.
        let (truncModel, _) = makeDraft(initial: Data(repeating: 0x61, count: 3 * 1024 * 1024))
        fake.server.bytes = Data(repeating: 0x62, count: 3 * 1024 * 1024)
        truncModel.startLoad()
        await truncModel.waitForLoadForTest()
        #expect(truncModel.loaded) // 3 MiB fits inside 5 MiB and is not truncated.

        let transport = FakeEditorTransport(server: FakeEditorServer(bytes: bytes))
        transport.pageTruncated = true
        let (clipped, _) = makeDraft(initial: bytes, transport: transport)
        clipped.startLoad()
        await clipped.waitForLoadForTest()
        #expect(!clipped.loaded)
        #expect(clipped.openFailure == .tooLarge)
        #expect(!clipped.canSave)

        let shrank = FakeEditorTransport(server: FakeEditorServer(bytes: bytes))
        shrank.sizeMismatch = true
        let (shrunkModel, _) = makeDraft(initial: bytes, transport: shrank)
        shrunkModel.startLoad()
        await shrunkModel.waitForLoadForTest()
        #expect(!shrunkModel.loaded)
        #expect(shrunkModel.openFailure == .failed)
        #expect(!shrunkModel.canSave)
    }

    @Test func unchangedFileNeverWrites() async {
        let (model, fake) = makeDraft(initial: Data("unchanged\n".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        #expect(!model.canSave)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.writeAttempts == 0)
        #expect(fake.server.writeCount == 0)
    }

    @Test func normalEditSaveVerifyAndReloadRoundTrip() async {
        let (model, fake) = makeDraft(initial: Data("line1\nline2\n".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        model.updateText("line1\nchanged 中文 🚀\nline2\n")
        #expect(model.isDirty && model.canSave)
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(fake.server.writeCount == 1)
        #expect(fake.lastWrittenExpectedSHA256 != nil)
        #expect(!model.isDirty)
        #expect(model.savePhase == .idle)
        #expect(fake.server.mode == 0o644)

        // Server reload sees the persisted bytes.
        model.updateText("another local edit")
        model.requestReload()
        #expect(model.reloadConfirmationPending, "dirty reload must confirm first")
        model.cancelReload()
        #expect(model.text == "another local edit")
        model.requestReload()
        model.confirmReload()
        await model.waitForLoadForTest()
        #expect(model.text == "line1\nchanged 中文 🚀\nline2\n")
        #expect(!model.isDirty)
    }

    @Test func clearingToEmptyWritesZeroBytes() async {
        let (model, fake) = makeDraft(initial: Data("non-empty".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        model.updateText("")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.server.bytes.isEmpty)
        #expect(fake.server.writeCount == 1)
        #expect(!model.isDirty)
    }

    @Test func nearLimitSavesButOverLimitDraftIsBlockedBeforeSending() async {
        let near = String(repeating: "a", count: RemoteEditorLimits.maxBytes - 64)
        let (model, fake) = makeDraft(initial: Data("small\n".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        model.updateText(near)
        #expect(model.canSave)
        #expect(!model.limitExceededForDraft)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.server.bytes.count == RemoteEditorLimits.maxBytes - 64)
        #expect(fake.server.writeCount == 1)

        model.updateText(near + String(repeating: "b", count: 100))
        #expect(model.limitExceededForDraft)
        #expect(!model.canSave)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.server.writeCount == 1, "over-limit draft must not reach transport")
        #expect(model.savePhase == .failed)
    }

    @Test func editsTypedDuringInFlightSaveSurviveAndStayDirty() async {
        let (model, fake) = makeDraft(initial: Data("v0".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        let gate = EditorTestGate()
        fake.writeGate = gate
        model.updateText("v1")
        model.requestSave()
        #expect(model.isSaving)
        // Wait until transport entered writeFile and parked on gate.
        for _ in 0..<100 where fake.writeAttempts == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        model.updateText("v1 plus new keystrokes")
        gate.open()
        await model.waitForWriteForTest()
        #expect(String(data: fake.server.bytes, encoding: .utf8) == "v1")
        #expect(model.text == "v1 plus new keystrokes", "late save reply must not clobber newer typing")
        #expect(model.baselineText == "v1")
        #expect(model.isDirty)
        #expect(model.canSave, "user can explicitly save the newer revision")
        #expect(fake.server.writeCount == 1)
    }

    @Test func conflictKeepsDraftAndOffersDiffRebaseKeepAndReload() async {
        let (model, fake) = makeDraft(initial: Data("a\nb\nc\n".utf8))
        model.startLoad()
        await model.waitForLoadForTest()

        // External writer changes file behind our back.
        fake.server.bytes = Data("a\nexternal\n".utf8)
        fake.server.mtime += 1
        model.updateText("a\nlocal draft\n")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(String(data: fake.server.bytes, encoding: .utf8) == "a\nexternal\n")
        #expect(model.text == "a\nlocal draft\n")

        // Diff is read-only and shows remote-current vs draft.
        model.showDiff()
        await model.waitForDiffForTest()
        #expect(model.diffPresented)
        #expect(model.diffError == nil)
        #expect(model.diffRemoteText == "a\nexternal\n")
        let summary = try! #require(model.diffSummary)
        #expect(summary.lines.contains { $0.kind == .added && $0.text == "local draft" })
        #expect(summary.lines.contains { $0.kind == .removed && $0.text == "external" })

        // Rebase baseline onto freshly-read remote while keeping draft text.
        model.adoptRemoteBaselineKeepingDraft()
        #expect(!model.diffPresented)
        #expect(model.text == "a\nlocal draft\n")
        #expect(model.baselineText == "a\nexternal\n")
        #expect(model.isDirty)
        // Explicit user save now applies draft over latest baseline via CAS.
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(String(data: fake.server.bytes, encoding: .utf8) == "a\nlocal draft\n")
        #expect(!model.isDirty)
        #expect(fake.server.writeCount == 1, "conflicting attempt wrote 0 times; only explicit rebased save wrote once")
    }

    @Test func keepDraftDoesNotSilentlyRebaseAndReloadNeedsConfirmation() async {
        let (model, fake) = makeDraft(initial: Data("base".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        fake.server.bytes = Data("remote moved".utf8)
        model.updateText("draft")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        model.keepDraft()
        #expect(model.savePhase == .idle)
        #expect(model.text == "draft")
        #expect(model.baselineText == "base")
        #expect(model.isDirty)

        model.requestReload()
        #expect(model.reloadConfirmationPending)
        model.confirmReload()
        await model.waitForLoadForTest()
        #expect(model.text == "remote moved")
        #expect(!model.isDirty)
    }

    @Test func deletedOriginalFileIsNeverAutoRecreated() async {
        let (model, fake) = makeDraft(initial: Data("keep".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        fake.server.missing = true
        model.updateText("draft after delete")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(model.remoteMissing)
        #expect(fake.server.missing, "missing file must never be recreated by editor save")
        #expect(fake.server.writeCount == 0)
        #expect(model.isDirty)
        #expect(model.text == "draft after delete")
    }

    @Test func lostReplyAfterWriteNeverAutoResendsAndReadOnlyReconcileConfirmsIt() async {
        let (model, fake) = makeDraft(initial: Data("base".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        fake.dropReplyAfterWrite = true
        model.updateText("written but reply lost")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(fake.server.writeCount == 1)
        #expect(fake.writeAttempts == 1)
        #expect(model.savePhase == .unconfirmed)
        #expect(model.isDirty, "unconfirmed baseline must not be silently advanced")
        #expect(model.text == "written but reply lost")

        // Both requestSave() and performPrimaryAction() must route unconfirmed
        // to read-only check, never a replayed POST.
        model.requestSave()
        await model.waitForCheckForTest()
        #expect(fake.writeAttempts == 1, "no automatic replay of an ambiguous write")
        #expect(model.savePhase == .idle)
        #expect(!model.isDirty)

        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(fake.writeAttempts == 1)
    }

    @Test func unconfirmedWithThirdRemoteVersionKeepsDraftUntilExplicitChoice() async {
        let (model, fake) = makeDraft(initial: Data("v0".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        fake.failWriteBeforeApply = DaemonError(message: "timeout", kind: .resultUnknown)
        model.updateText("v1 draft")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .unconfirmed)

        // Remote moved to a third version by someone else before reconcile.
        fake.server.bytes = Data("third-party".utf8)
        model.performPrimaryAction() // must only read!
        await model.waitForCheckForTest()
        #expect(model.savePhase == .unconfirmed)
        #expect(model.text == "v1 draft")
        #expect(model.isDirty)
        #expect(fake.server.writeCount == 0)

        // Explicit rebase keeps draft and updates baseline to third-party, no write.
        model.showDiff()
        await model.waitForDiffForTest()
        model.adoptRemoteBaselineKeepingDraft()
        #expect(model.savePhase == .idle)
        #expect(model.text == "v1 draft")
        #expect(model.baselineText == "third-party")
        #expect(fake.server.writeCount == 0)
    }

    @Test func verificationFailureIsUnconfirmedRatherThanSilentSuccess() async {
        let (model, fake) = makeDraft(initial: Data("base".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        fake.simulateVerifiedFalse = true
        model.updateText("verified false")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .unconfirmed)
        #expect(model.baselineText == "base")
        #expect(model.isDirty)
        // Remote actually has the attempted bytes; read-only check resolves it.
        model.reconcileReadOnly()
        await model.waitForCheckForTest()
        #expect(model.savePhase == .idle)
        #expect(!model.isDirty)
    }

    @Test func refusalClassesKeepDraftAndExplainReasonWithoutConflictLabel() async {
        let cases: [(any Error, String)] = [
            (DaemonError(message: "approval rejected", status: 403, kind: .response, code: "approval_rejected"), "审批被拒绝"),
            (DaemonError(message: "Permission denied", status: 400, kind: .response, code: "sftp_permission_denied"), "没有写入权限"),
            (DaemonError(message: "gate paused", status: 423, kind: .response), "门禁已暂停"),
            (DaemonError(message: "target route changed", status: 409, kind: .response, code: "route_changed"), "主机路由已变化"),
        ]
        for (error, expectedFragment) in cases {
            let (model, fake) = makeDraft(initial: Data("base".utf8))
            model.startLoad()
            await model.waitForLoadForTest()
            fake.failWriteBeforeApply = error
            model.updateText("draft text")
            model.requestSave()
            await model.waitForWriteForTest()
            #expect(model.savePhase == .failed, "refusal should be failed, not conflict/unconfirmed")
            #expect(model.statusMessage?.contains(expectedFragment) == true,
                    "expected \(expectedFragment) in \(model.statusMessage ?? "nil")")
            #expect(model.text == "draft text")
            #expect(model.isDirty)
            #expect(fake.server.writeCount == 0)
        }
    }

    @Test func instanceRouteOrCapabilityChangeBlocksWriteBeforeTransport() async {
        let (model, fake) = makeDraft(initial: Data("base".utf8))
        model.startLoad()
        await model.waitForLoadForTest()
        model.updateText("draft")
        fake.instanceCurrent = false
        #expect(!model.canSave)
        model.requestSave()
        #expect(fake.writeAttempts == 0)
        #expect(model.statusMessage?.contains("daemon 实例已变化") == true)

        fake.instanceCurrent = true
        fake.routeCurrent = false
        model.requestSave()
        #expect(fake.writeAttempts == 0)
        #expect(model.statusMessage?.contains("路由已变化") == true)

        fake.routeCurrent = true
        fake.capability = false
        model.requestSave()
        #expect(fake.writeAttempts == 0)
        #expect(fake.server.writeCount == 0)
        #expect(model.text == "draft")
    }

    @Test func capabilityMissingOldDaemonDegradesWithoutSendingAnyRequest() async {
        let transport = FakeEditorTransport(server: FakeEditorServer(bytes: Data("x".utf8)))
        transport.capability = false
        let (model, _) = makeDraft(initial: Data("x".utf8), transport: transport)
        model.startLoad()
        await model.waitForLoadForTest()
        #expect(model.openFailure == .capabilityMissing)
        #expect(!model.isTextEditable)
        #expect(!model.loaded)
        #expect(transport.readCount == 0)
        #expect(transport.writeAttempts == 0)
        #expect(model.statusMessage?.contains("sftp.content.bound_route") == true)
    }

    @Test func binaryNonUTF8MissingAndSpecialFilesAreNeverEditable() async {
        let cases: [(Data, RemoteEditorOpenFailure)] = [
            (Data([0x41, 0x00, 0x42]), .binary),
            (Data([0xC3, 0x28]), .nonUTF8),
        ]
        for (bytes, expected) in cases {
            let (model, _) = makeDraft(initial: bytes)
            model.startLoad()
            await model.waitForLoadForTest()
            #expect(model.openFailure == expected)
            #expect(!model.isTextEditable)
            #expect(!model.canSave)
        }
        let missing = FakeEditorTransport(server: FakeEditorServer(bytes: Data()))
        missing.failNextRead = DaemonError(message: "no such remote file", status: 400, kind: .response, code: "sftp_not_found")
        let (mModel, _) = makeDraft(initial: Data(), transport: missing)
        mModel.startLoad()
        await mModel.waitForLoadForTest()
        #expect(mModel.openFailure == .missing)
        #expect(mModel.openFailure != nil)

        let symlink = FakeEditorTransport(server: FakeEditorServer(bytes: Data()))
        symlink.failNextRead = DaemonError(message: "not a regular remote file: /srv/notes.txt", status: 400, kind: .response)
        let (sModel, _) = makeDraft(initial: Data(), transport: symlink)
        sModel.startLoad()
        await sModel.waitForLoadForTest()
        #expect(sModel.openFailure == .specialFile)
        #expect(!sModel.canSave)
    }

    @Test func closeCancelDiscardAndSaveAndCloseRespectDraftAndInFlightSave() async {
        // Clean draft closes immediately with no prompt.
        let cleanServer = FakeEditorServer(bytes: Data("clean".utf8))
        let cleanTransport = FakeEditorTransport(server: cleanServer)
        var closedIDs: [UUID] = []
        let cleanModel = RemoteDraftModel(target: makeTestTarget(), transport: cleanTransport,
                                          originAlive: { true }, onClose: { closedIDs.append($0) })
        cleanModel.startLoad()
        await cleanModel.waitForLoadForTest()
        #expect(cleanModel.requestClose())
        #expect(closedIDs.count == 1)
        #expect(!cleanModel.closeConfirmationPending)

        // Dirty draft prompts; Esc cancels confirmation first, never double-prompts.
        let (dirty, _) = makeDraft(initial: Data("base".utf8))
        dirty.startLoad()
        await dirty.waitForLoadForTest()
        dirty.updateText("draft")
        #expect(!dirty.requestClose())
        #expect(dirty.closeConfirmationPending)
        #expect(!dirty.requestClose())
        dirty.handleEscape()
        #expect(!dirty.closeConfirmationPending, "second Esc cancels close confirmation instead of stacking")
        #expect(dirty.text == "draft")
        dirty.handleEscape()
        #expect(dirty.closeConfirmationPending)
        dirty.confirmDiscardAndClose()
        #expect(!dirty.closeConfirmationPending)

        // Close requested while saving: confirmation warns about in-flight write.
        let (saving, savingFake) = makeDraft(initial: Data("base".utf8))
        saving.startLoad()
        await saving.waitForLoadForTest()
        let gate = EditorTestGate()
        savingFake.writeGate = gate
        saving.updateText("in flight")
        saving.requestSave()
        #expect(saving.isSaving)
        #expect(!saving.requestClose())
        #expect(saving.closeConfirmationPending)
        #expect(saving.closeConfirmationMessage.contains("正在保存"))
        saving.cancelClose()
        gate.open()
        await saving.waitForWriteForTest()
        #expect(saving.text == "in flight")

        // saveAndClose closes only when clean after save.
        var closedCount = 0
        let (saveClose, scFake) = makeDraft(initial: Data("base".utf8))
        _ = saveClose
        let scModel = RemoteDraftModel(target: makeTestTarget(), transport: scFake,
                                       originAlive: { true }, onClose: { _ in closedCount += 1 })
        scModel.startLoad()
        await scModel.waitForLoadForTest()
        scModel.updateText("saved to close")
        scModel.saveAndClose()
        await scModel.waitForWriteForTest()
        #expect(closedCount == 1)
        #expect(scFake.server.writeCount == 1)
    }

    @Test func staleReadReplyCannotOverwriteNewerReload() async {
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("first".utf8)))
        let (model, _) = makeDraft(initial: Data("first".utf8), transport: fake)
        // Simulate a delayed first load superseded by a newer load:
        // applyReadPage path is guarded by loadGeneration.
        model.startLoad()
        await model.waitForLoadForTest()
        fake.server.bytes = Data("second".utf8)
        model.confirmReload()
        await model.waitForLoadForTest()
        #expect(model.text == "second")
    }

    @Test func typingDuringAReloadSurvivesAndStaysDirty() async {
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base\n".utf8)))
        let (model, _) = makeDraft(initial: Data("base\n".utf8), transport: fake)
        model.startLoad()
        await model.waitForLoadForTest()
        #expect(model.loaded && !model.isDirty)

        let gate = EditorTestGate()
        fake.nextReadGate = gate
        model.confirmReload()
        for _ in 0..<200 where fake.nextReadGate != nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.nextReadGate == nil, "reload read must be parked on the gate")
        #expect(model.isTextEditable && model.loading, "editor accepts input while the reload read is in flight")

        let typed = "base\ntyped during reload\n"
        model.updateText(typed)
        #expect(model.isDirty)

        gate.open()
        await model.waitForLoadForTest()
        #expect(model.text == typed, "typed input must survive the reload that started before it")
        #expect(model.isDirty, "draft must remain dirty after the reload")

        // Edits made before (not during) a confirmed reload are still replaced.
        let afterGate = EditorTestGate()
        fake.server.bytes = Data("remote v3\n".utf8)
        fake.nextReadGate = afterGate
        model.confirmReload()
        for _ in 0..<200 where fake.nextReadGate != nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.nextReadGate == nil)
        afterGate.open()
        await model.waitForLoadForTest()
        #expect(model.text == "remote v3\n" && !model.isDirty, "reload without in-flight typing replaces the draft")
    }

    @Test func lateReconcileReplyAfterReloadIsDiscardedByGeneration() async throws {
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base".utf8)))
        let (model, _) = makeDraft(initial: Data("base".utf8), transport: fake)
        model.startLoad()
        await model.waitForLoadForTest()

        // Put draft into unconfirmed via a failed-before-write transport error.
        fake.failWriteBeforeApply = DaemonError(message: "timeout", kind: .resultUnknown)
        model.updateText("draft-1")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .unconfirmed)

        // Park next read (the reconcile read) on a gate, then trigger reload.
        let gate = EditorTestGate()
        fake.nextReadGate = gate
        model.reconcileReadOnly()
        for _ in 0..<100 where fake.nextReadGate != nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        fake.server.bytes = Data("fresh-reload".utf8)
        model.confirmReload()
        await model.waitForLoadForTest()
        #expect(model.text == "fresh-reload")
        #expect(model.savePhase == .idle)
        gate.open()
        await model.waitForCheckForTest()
        #expect(model.text == "fresh-reload", "late reconcile reply overwrote a newer reload")
        #expect(model.baselineText == "fresh-reload")
        #expect(model.savePhase == .idle)
    }

    @Test func lineDiffCapsLargeMiddleBlocks() {
        let remote = (0..<2000).map { "r\($0)" }.joined(separator: "\n")
        let draft = (0..<2000).map { "d\($0)" }.joined(separator: "\n")
        let summary = RemoteLineDiff.compute(remote: remote, draft: draft, maxMiddleLines: 500)
        #expect(summary.capped)
        #expect(summary.added == 2000)
        #expect(summary.removed == 2000)
    }

    @Test func nativeTextViewInsertsCRLFAndTabAndSupportsUndoRedo() async throws {
        let (model, _) = makeDraft(initial: Data("甲\r\n乙\r\n".utf8))
        model.startLoad()
        await model.waitForLoadForTest()

        // NSTextView only gets an UndoManager from its NSWindow responder chain.
        // The test window is never ordered on screen.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let textView = RemoteEditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        textView.isRichText = false
        textView.allowsUndo = true
        textView.newline = model.encoding.newline
        textView.string = model.text
        window.contentView!.addSubview(textView)
        model.textView = textView
        textView.undoManager?.removeAllActions()

        // Simulate two distinct key events with their own undo groups.
        let um = try #require(textView.undoManager)
        um.groupsByEvent = false

        um.beginUndoGrouping()
        textView.insertNewline(nil)
        um.endUndoGrouping()
        model.updateText(textView.string)
        #expect(textView.string.hasSuffix("\r\n"), "insertNewline must insert CRLF: \(Array(textView.string.utf8))")

        um.beginUndoGrouping()
        textView.insertText("\t", replacementRange: textView.selectedRange())
        um.endUndoGrouping()
        model.updateText(textView.string)
        #expect(textView.string.hasSuffix("\r\n\t"))
        #expect(model.isDirty)

        model.undo()
        #expect(textView.string == "甲\r\n乙\r\n\r\n", "first undo removes only tab insertion")
        model.undo()
        #expect(textView.string == "甲\r\n乙\r\n")
        #expect(!model.isDirty)
        model.redo()
        model.redo()
        #expect(model.text == "甲\r\n乙\r\n\r\n\t")
        #expect(model.isDirty)
    }

    @Test func requestPayloadKeysMatchSnakeCaseContractAndWireDecodesViaDaemon() throws {
        let target = makeTestTarget()
        let readBody = RemoteSFTPReadRequest(
            host: target.host, path: target.path, offset: 0,
            maxBytes: RemoteEditorLimits.maxBytes, timeoutSecs: 300, expectedRoute: target.routePayload)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let readJSON = try JSONSerialization.jsonObject(with: encoder.encode(readBody)) as! [String: Any]
        #expect(readJSON["max_bytes"] as? Int == RemoteEditorLimits.maxBytes)
        #expect(readJSON["maxBytes"] == nil)
        let expectedRoute = try #require(readJSON["expected_route"] as? [String: Any])
        let profile = try #require((expectedRoute["profiles"] as? [[String: Any]])?.first)
        #expect(profile["name"] as? String == "alpha")
        #expect(profile["key_path"] != nil)

        let writeBody = RemoteSFTPWriteRequest(
            host: target.host, path: target.path, contentBase64: "eA==",
            expectedSha256: String(repeating: "a", count: 64),
            append: false, verify: true, timeoutSecs: 300, expectedRoute: target.routePayload)
        let writeJSON = try JSONSerialization.jsonObject(with: encoder.encode(writeBody)) as! [String: Any]
        #expect(writeJSON["content_base64"] as? String == "eA==")
        #expect(writeJSON["expected_sha256"] as? String == String(repeating: "a", count: 64))
        #expect(writeJSON["append"] as? Bool == false)
        #expect(writeJSON["verify"] as? Bool == true)

        let wireJSON = Data("""
        {"path":"/srv/notes.txt","offset":0,"next_offset":4,"truncated":false,"size":4,"modified_unix":1700000000,"content_base64":"eA==","encoding":"base64","utf8_text":true,"sha256":"abc"}
        """.utf8)
        let wire = try Daemon.decode(RemoteSFTPReadWire.self, from: wireJSON)
        #expect(wire.nextOffset == 4)
        #expect(wire.contentBase64 == "eA==")
        #expect(wire.modifiedUnix == 1_700_000_000)

        let writeWireJSON = Data("""
        {"path":"/srv/notes.txt","size":1,"sha256":"abc","replaced":true,"verified":true,"verification_error":null}
        """.utf8)
        let wwire = try Daemon.decode(RemoteSFTPWriteWire.self, from: writeWireJSON)
        #expect(wwire.verified == true)
        #expect(wwire.replaced)
    }

    @Test func proxyProtocolEncodesLowercaseProtocolField() throws {
        var proxy = HostProxy(id: "p1", name: "Proxy", protocolName: "socks5", host: "127.0.0.1", port: 1080, username: "u")
        proxy.username = "u"
        let host = Agent2SSHNative.Host(name: "jump-target", host: "10.0.0.1", proxyId: "p1")
        let route = SharedHostRoute(alias: "jump-target", hosts: [host], proxies: [proxy])
        let payload = route.map { RemoteEditorRoutePayload(route: $0) }
        let encoded = try JSONEncoder().encode(payload)
        let obj = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        let proxies = try #require(obj["proxies"] as? [[String: Any]])
        #expect(proxies.first?["protocol"] as? String == "socks5")
    }
}

// MARK: - Store, two panes, lifecycle & close protection

@Suite @MainActor struct RemoteEditorStoreAndCloseTests {
    private func makeTarget(paneID: UUID = UUID()) -> RemoteEditorTarget {
        makeTestTarget(paneID: paneID)
    }

    @Test func sameNamedLocalAndRemoteDraftsUseSeparateStorage() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/a2s-edit-sides-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = Workspace()
        let pane = workspace.tabs.insert(Host(name: "poc", host: "127.0.0.1"))
        let target = makeTarget(paneID: pane.id)
        let localURL = directory.appendingPathComponent(target.name)
        try Data("local".utf8).write(to: localURL)
        let entry = try LocalFiles.entry(localURL)
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("remote".utf8)))
        let store = workspace.remoteEditors
        let remote = store.registerForTest(target: target, transport: fake)
        let local = try #require(store.openLocalEditor(session: pane, directory: directory.path, entry: entry))
        await local.waitForLoadForTest()
        await remote.waitForLoadForTest()
        #expect(local.name == remote.name && local.id != remote.id)
        #expect(local.text == "local" && remote.text == "remote")
        #expect(local.fileSide == .local && remote.fileSide == .remote)

        local.updateText("saved here")
        local.requestSave()
        await local.waitForWriteForTest()
        #expect(fake.writeAttempts == 0)
        #expect(remote.text == "remote")
        #expect(try Data(contentsOf: localURL) == Data("saved here".utf8))
        remote.updateText("saved there")
        remote.requestSave()
        await remote.waitForWriteForTest()
        #expect(fake.writeAttempts == 1)
        #expect(try Data(contentsOf: localURL) == Data("saved here".utf8))
    }

    @Test func twoPanesEditingSameFileSecondSaveConflictsWithoutOverwritingFirst() async {
        let server = FakeEditorServer(bytes: Data("shared-base\n".utf8))
        let t1 = FakeEditorTransport(server: server)
        let t2 = FakeEditorTransport(server: server)
        let m1 = RemoteDraftModel(target: makeTarget(), transport: t1, originAlive: { true }, onClose: { _ in })
        let m2 = RemoteDraftModel(target: makeTarget(), transport: t2, originAlive: { true }, onClose: { _ in })
        m1.startLoad(); await m1.waitForLoadForTest()
        m2.startLoad(); await m2.waitForLoadForTest()

        m1.updateText("from pane 1\n")
        m1.requestSave(); await m1.waitForWriteForTest()
        #expect(server.writeCount == 1)
        #expect(!m1.isDirty)

        m2.updateText("from pane 2\n")
        m2.requestSave(); await m2.waitForWriteForTest()
        #expect(m2.savePhase == .conflict)
        #expect(server.writeCount == 1)
        #expect(String(data: server.bytes, encoding: .utf8) == "from pane 1\n", "pane 2 must never overwrite pane 1's newer save")
        #expect(m2.text == "from pane 2\n")
        #expect(!m1.isDirty)
    }

    @Test func storeSurvivesSourcePaneLossAndHidesNeverDropDraftsAndRevealsLocate() async {
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base".utf8)))
        var alive = true
        var layoutCalls: [(LayoutRegion, Bool)] = []
        let store = RemoteEditorStore(
            transportFactory: { fake },
            layoutSetter: { region, shown in layoutCalls.append((region, shown)) })

        let workspace = Workspace()
        store.attach(workspace)
        let model = store.openDraft(target: makeTarget(), originAlive: { alive })
        await model.waitForLoadForTest()
        model.updateText("unsaved draft")
        #expect(store.dirtyDraftCount == 1)
        #expect(store.savingDraftCount == 0)

        // Source pane closes / window hidden: draft stays in store.
        alive = false
        #expect(!model.sourcePaneAlive)
        #expect(store.drafts.count == 1)
        #expect(store.dirtyDraftCount == 1)

        // Reveal locates without writing.
        let beforeWrites = fake.writeAttempts
        store.reveal(draftID: model.id)
        #expect(store.activeDraftID == model.id)
        #expect(layoutCalls.contains { $0.0 == .files && $0.1 })
        #expect(workspace.mainPageRequest == .terminal)
        #expect(fake.writeAttempts == beforeWrites)

        // ⌘W shortcut closes draft through confirmation, not source pane.
        #expect(store.closeActiveFromShortcut())
        #expect(model.closeConfirmationPending)
        #expect(store.drafts.count == 1)
        model.cancelClose()
        model.keepDraft() // still dirty? keepDraft keeps dirty draft, isDirty true
        #expect(model.isDirty)
        model.updateText("base") // back to clean
        #expect(store.closeActiveFromShortcut())
        #expect(store.drafts.isEmpty)
        #expect(!store.closeActiveFromShortcut(), "no active draft returns false for F83 fallback")
    }

    @Test func hiddenEditorDoesNotInterceptCloseOrQueueInvisibleConfirmation() async {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["sftp.terminal"])
        let pane = workspace.tabs.insert(Host(name: "poc", host: "127.0.0.1"))
        let layout = testLayoutPreferences()
        let store = workspace.remoteEditors
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base".utf8)))
        let draft = store.registerForTest(target: makeTarget(paneID: pane.id), transport: fake)
        await draft.waitForLoadForTest()
        draft.updateText("pending")

        layout.set(.files, shown: false)
        #expect(store.visibleDraft(in: layout) == nil)
        #expect(!store.closeActiveFromShortcut(in: layout))
        layout.set(.files, shown: true)
        #expect(store.visibleDraft(in: layout) === draft)
        #expect(!draft.closeConfirmationPending)

        workspace.tabs.displayed = false
        #expect(!WindowCloseHook.handleCommandW(workspace: workspace))
        #expect(!draft.closeConfirmationPending)
        workspace.tabs.displayed = true
        #expect(store.closeActiveFromShortcut(in: layout))
        #expect(draft.closeConfirmationPending)
        draft.cancelClose()
        workspace.seedForTest(online: false)
        #expect(!store.closeActiveFromShortcut(in: layout))
        #expect(!draft.closeConfirmationPending)
        #expect(draft.text == "pending")
        #expect(fake.writeAttempts == 0)
    }

    @Test func lastTabClosureShowsSameDraftOfflineWithoutReopeningOrWriting() async {
        let workspace = Workspace()
        let pane = workspace.tabs.insert(Host(name: "poc", host: "127.0.0.1"))
        let layout = testLayoutPreferences()
        layout.set(.files, shown: false)
        let store = workspace.remoteEditors
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base".utf8)))
        let draft = store.registerForTest(target: makeTarget(paneID: pane.id), transport: fake,
                                          originAlive: { false })
        await draft.waitForLoadForTest()
        draft.updateText("未保存 📝")
        workspace.removeTerminal(pane)
        #expect(workspace.tabs.currentTab == nil)
        #expect(!workspace.supportsTerminalFiles)
        #expect(store.visibleDraft(in: layout) === draft)
        #expect(draft.isTextEditable)
        #expect(!layout.visible(.files))
        #expect(WindowCloseHook.handleCommandW(workspace: workspace))
        #expect(draft.closeConfirmationPending)
        draft.cancelClose()
        #expect(draft.text == "未保存 📝")
        #expect(TerminalClosePrompt.summarize(workspace).editorDirtyDrafts == 1)
        draft.showDiff()
        #expect(!draft.isTextEditable)
        #expect(WindowCloseHook.handleCommandW(workspace: workspace))
        #expect(!draft.diffPresented)
        #expect(draft.closeConfirmationPending)
        draft.confirmDiscardAndClose()
        #expect(store.visibleDraft(in: layout) == nil)
        #expect(store.drafts.isEmpty)
        #expect(!WindowCloseHook.handleCommandW(workspace: workspace))
        #expect(workspace.tabs.sessions.isEmpty)
        #expect(fake.writeAttempts == 0)
    }

    @Test func summarizeFeedsCloseProtectionSummaryWithDraftAndSavingCounts() async throws {
        let fake = FakeEditorTransport(server: FakeEditorServer(bytes: Data("base".utf8)))
        let workspace = Workspace()
        workspace.remoteEditors.registerForTest(target: makeTarget(), transport: fake)
        let m1 = try #require(workspace.remoteEditors.activeDraft)
        await m1.waitForLoadForTest()
        m1.updateText("dirty")
        #expect(workspace.remoteEditors.dirtyDraftCount == 1)

        // Pure CloseProtectionSummary keeps defaults and memberwise call shape.
        let baseSummary = CloseProtectionSummary(
            sessionTitles: [], sessionAddress: nil, activeTransfers: 0,
            broadcastInFlight: false, executionInFlight: false, playbookDirty: false)
        #expect(!baseSummary.needsConfirmation)
        #expect(baseSummary.editorDirtyDrafts == 0 && baseSummary.editorSaving == 0)

        let summary = TerminalClosePrompt.summarize(workspace)
        #expect(summary.editorDirtyDrafts == 1)
        #expect(summary.needsConfirmation)
        let message = TerminalClosePrompt.message(for: summary, quitting: true)
        #expect(message.detail.contains("1"))
        #expect(message.detail.contains("未保存草稿"))

        // Add an in-flight saving draft (driven via writeGate). It is counted in
        // savingDraftCount and not double-counted in dirtyDraftCount.
        let fake2 = FakeEditorTransport(server: FakeEditorServer(bytes: Data("x".utf8)))
        fake2.writeGate = EditorTestGate()
        workspace.remoteEditors.registerForTest(target: makeTarget(), transport: fake2)
        let m2 = try #require(workspace.remoteEditors.activeDraft)
        await m2.waitForLoadForTest()
        m2.updateText("y")
        m2.requestSave()
        for _ in 0..<100 where fake2.writeAttempts == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(workspace.remoteEditors.savingDraftCount == 1)
        #expect(workspace.remoteEditors.dirtyDraftCount == 1)
        let busySummary = TerminalClosePrompt.summarize(workspace)
        #expect(busySummary.editorSaving == 1)
        #expect(busySummary.editorDirtyDrafts == 1)
        let busyMsg = TerminalClosePrompt.message(for: busySummary, quitting: false)
        #expect(busyMsg.detail.contains("正在保存"))

        fake2.writeGate?.open()
        workspace.remoteEditors.shutdown()
        await m2.waitForWriteForTest()
    }
}
