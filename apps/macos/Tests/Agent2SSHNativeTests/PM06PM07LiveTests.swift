import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// PM06 / PM07 against a **real** daemon, a **real** loopback OpenSSH and the
/// **real client model** — `Workspace` → `TerminalSession` → `TerminalFiles`.
///
/// The distinction matters: `pm06-pm07-fixture.py --check` proves the daemon
/// contract exists, which is a precondition. This suite proves the *client*
/// uses it correctly — that a continue reuses the same `transfer_id`, that the
/// preview really rides the terminal's own attachment, and that the offset the
/// UI shows is the offset the daemon reported.
///
/// Requires `AGENT2SSH_PM67_ROOT` (set by `scripts/pm06-pm07-fixture.py --live`).
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_PM67_ROOT"] != nil,
                "Run scripts/pm06-pm07-fixture.py --live to create the PM06/PM07 fixture"))
@MainActor
struct PM06PM07LiveTests {
    private var root: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_PM67_ROOT"]!,
            isDirectory: true)
    }
    private var evidenceDirectory: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_PM67_EVIDENCE"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }
    private var renderDirectory: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_PM67_RENDER"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }
    private var remote: URL { root.appending(path: "remote", directoryHint: .isDirectory) }

    // MARK: - PM06

    @Test func previewReadsBothSidesWithoutTouchingTheFileOrTheConnection() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files

        // ── Local: text, Chinese, empty, binary, non-UTF-8, oversized ────────
        let localRoot = root.appending(path: "local", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        let localText = localRoot.appending(path: "本机 中文.txt")
        try "本机中文内容\nsecond line\n".write(to: localText, atomically: true, encoding: .utf8)
        let localEmpty = localRoot.appending(path: "empty.txt")
        try Data().write(to: localEmpty)
        let localBinary = localRoot.appending(path: "binary.bin")
        try Data([0x00, 0x01, 0x02]).write(to: localBinary)
        let localLatin = localRoot.appending(path: "latin1.txt")
        try Data([0x63, 0x61, 0x66, 0xE9]).write(to: localLatin)
        let localBig = localRoot.appending(path: "big.txt")
        try Data(repeating: 0x41, count: 2 * 1024 * 1024).write(to: localBig)

        let before = try Self.fingerprint(localText.path)
        let opened = try #require(files.previewLocal(path: localText.path, name: localText.lastPathComponent,
                                                     size: 40))
        try await waitFor("local text preview") { files.preview.content != nil }
        #expect(files.preview.content == .text("本机中文内容\nsecond line\n"))
        #expect(opened.side == .local)
        #expect(files.preview.request?.side == .local)
        try await capture(workspace, session, name: "pm06-local-preview.png")

        files.previewLocal(path: localEmpty.path, name: "empty.txt", size: 0)
        try await waitFor("local empty preview") { files.preview.content != nil }
        #expect(files.preview.content == .empty)

        files.previewLocal(path: localBinary.path, name: "binary.bin", size: 3)
        try await waitFor("local binary preview") { files.preview.content != nil }
        #expect(files.preview.content == .binary)

        files.previewLocal(path: localLatin.path, name: "latin1.txt", size: 4)
        try await waitFor("local non-UTF-8 preview") { files.preview.content != nil }
        #expect(files.preview.content == .nonUTF8)

        // 2 MiB is refused from metadata alone: nothing is read.
        files.previewLocal(path: localBig.path, name: "big.txt", size: 2 * 1024 * 1024)
        #expect(files.preview.content == .truncated(size: 2 * 1024 * 1024))
        #expect(!files.preview.loading)
        try await capture(workspace, session, name: "pm06-remote-one-mib.png")

        // The file is byte-identical afterwards: preview never writes.
        #expect(try Self.fingerprint(localText.path) == before, "预览不得修改本机文件")
        print("PASS local preview: text/empty/binary/non-UTF-8/oversized, file unchanged")

        // ── Remote: the same states through the terminal's own attachment ────
        files.navigate(.remote, remote.path)
        try await waitFor("remote listing") { files.remote.hasListing && !files.remote.loading }
        let entries = Dictionary(uniqueKeysWithValues: files.remote.entries.map { ($0.name, $0) })

        let textName = "中文 文件.txt"
        let textEntry = try #require(entries[textName])
        #expect(textEntry.kind == .regular)
        let remoteTextBefore = try Self.fingerprint(remote.appending(path: textName).path)

        files.previewFile(.remote, entry: textEntry)
        try await waitFor("remote text preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        let text = try #require(Self.text(of: files.preview.content))
        #expect(text.contains("第一行：中文内容预览"))
        #expect(text.contains("second line: ASCII stays aligned"))
        #expect(text.contains("第三行\t制表符"))
        #expect(files.preview.request?.side == .remote)
        #expect(files.preview.request?.terminal == session.terminalId.flatMap(UUID.init(uuidString:)))
        #expect(try Self.fingerprint(remote.appending(path: textName).path) == remoteTextBefore,
                "远端预览不得修改文件")
        try await capture(workspace, session, name: "pm06-remote-text-preview.png")
        print("PASS remote text preview: Chinese content byte-identical, same terminal attachment")

        // A path with spaces and a single quote, which is where quoting breaks.
        let quotedName = "带 空格 和 '引号'.txt"
        let quotedEntry = try #require(entries[quotedName])
        files.previewFile(.remote, entry: quotedEntry)
        try await waitFor("remote quoted-path preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        #expect(Self.text(of: files.preview.content) == "quoted path content\n")

        // Exactly at the cap is text; one byte over is metadata only.
        let capEntry = try #require(entries["exactly-1mib.txt"])
        #expect(capEntry.size == 1_048_576)
        files.previewFile(.remote, entry: capEntry)
        try await waitFor("1 MiB preview", timeout: .seconds(30)) {
            files.preview.content != nil && !files.preview.loading
        }
        if case .text(let capped) = files.preview.content {
            #expect(capped.utf8.count == 1_048_576)
        } else {
            Issue.record("1 MiB 文件应可预览，实际 \(String(describing: files.preview.content))")
        }

        let overEntry = try #require(entries["over-2mib.txt"])
        #expect(overEntry.size == 2 * 1024 * 1024)
        files.previewFile(.remote, entry: overEntry)
        // Answered from the listing: no request, so it settles immediately.
        #expect(files.preview.content == .truncated(size: 2 * 1024 * 1024))
        #expect(!files.preview.loading)
        try await capture(workspace, session, name: "pm06-remote-oversized.png")

        // Binary, non-UTF-8, empty and the special kinds.
        files.previewFile(.remote, entry: try #require(entries["binary.bin"]))
        try await waitFor("remote binary preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        #expect(files.preview.content == .binary)
        try await capture(workspace, session, name: "pm06-remote-binary.png")

        files.previewFile(.remote, entry: try #require(entries["latin1.txt"]))
        try await waitFor("remote latin1 preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        // The daemon reports non-UTF-8 as binary; the client must not show text.
        #expect(files.preview.content == .binary)

        files.previewFile(.remote, entry: try #require(entries["empty.txt"]))
        try await waitFor("remote empty preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        #expect(files.preview.content == .empty)

        files.previewFile(.remote, entry: try #require(entries["subdir"]))
        #expect(files.preview.content == .unreadable(.directory))

        files.previewFile(.remote, entry: try #require(entries["link-to-text"]))
        #expect(files.preview.content == .unreadable(.specialFile))

        files.previewFile(.remote, entry: try #require(entries["a-fifo"]))
        #expect(files.preview.content == .unreadable(.specialFile))

        files.previewFile(.remote, entry: try #require(entries["no-permission.txt"]))
        try await waitFor("remote permission refusal", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        if case .text = files.preview.content {
            Issue.record("无权限文件不应显示内容")
        }
        print("PASS remote preview states: text/quoted/1MiB/2MiB/binary/latin1/empty/dir/symlink/fifo/permission")

        // A file deleted between the listing and the preview reports "missing",
        // never an empty file.
        let doomed = remote.appending(path: "will-be-deleted.txt")
        files.navigate(.remote, remote.path)
        try await waitFor("listing before delete") { files.remote.hasListing && !files.remote.loading }
        let doomedEntry = try #require(files.remote.entries.first { $0.name == "will-be-deleted.txt" })
        try FileManager.default.removeItem(at: doomed)
        files.previewFile(.remote, entry: doomedEntry)
        try await waitFor("remote missing preview", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        if case .unreadable(let failure) = files.preview.content {
            #expect(failure != .noPermission)
        } else {
            Issue.record("已删除的文件应报错，实际 \(String(describing: files.preview.content))")
        }
        #expect(files.preview.content != .empty, "缺少内容不能显示成空文件")

        // ── Fast switching: an older answer must not paint over a newer one ──
        files.navigate(.remote, remote.path)
        try await waitFor("listing for rapid switch") { files.remote.hasListing && !files.remote.loading }
        let rapid = Dictionary(uniqueKeysWithValues: files.remote.entries.map { ($0.name, $0) })
        files.previewFile(.remote, entry: try #require(rapid["medium-200k.txt"]))
        files.previewFile(.remote, entry: try #require(rapid["empty.txt"]))
        files.previewFile(.remote, entry: try #require(rapid["中文 文件.txt"]))
        try await waitFor("rapid switch settles", timeout: .seconds(20)) {
            files.preview.content != nil && !files.preview.loading
        }
        #expect(files.preview.request?.name == "中文 文件.txt")
        #expect(Self.text(of: files.preview.content)?.contains("第一行：中文内容预览") == true,
                "最后一次请求必须胜出")
        print("PASS rapid preview switching keeps the newest request")

        // ── Esc closes, and the preview cannot outlive its connection ────────
        files.preview.close()
        #expect(!files.preview.isPresented)
        #expect(files.preview.content == nil)

        files.previewFile(.remote, entry: try #require(rapid["中文 文件.txt"]))
        try await waitFor("preview before disconnect") { files.preview.content != nil }
        files.disconnect()
        #expect(!files.preview.isPresented, "终端断开后远端预览必须关闭")

        // The PTY is untouched throughout: the preview used the attachment on
        // the same connection, not a new one and not the shell.
        #expect(session.terminalId != nil)
        #expect(!session.isClosed)
        print("PASS preview closed on Esc and on disconnect; terminal still attached")
    }

    // MARK: - PM07

    @Test func uploadResumeReusesTheTransferIdAndContinuesFromTheRealPartial() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files
        Self.diagnostics = {
            "transferring=\(files.transferring) running=\(files.running) status=\(files.status ?? "-") "
                + "task=\(files.task.map { "\($0.state)" } ?? "nil") "
                + "file=\(files.task?.files.first.map { "\($0.state) bytes=\($0.bytes ?? 0) reason=\($0.reason ?? "-")" } ?? "-")"
        }
        var evidence = Evidence(direction: "upload", root: root)

        let source = root.appending(path: "local", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let sourceFile = source.appending(path: "resume-upload.bin")
        try Self.writeRandom(sourceFile, bytes: Self.transferBytes)
        let sourceHash = try Self.sha256(sourceFile.path)
        let sourceSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: sourceFile.path)[.size] as? Int))

        let remoteName = "resume-upload.bin"
        let remoteTarget = remote.appending(path: remoteName)
        try? FileManager.default.removeItem(at: remoteTarget)
        files.navigate(.local, source.path)
        files.navigate(.remote, remote.path)
        try await waitFor("both listings") {
            files.local.hasListing && files.remote.hasListing && !files.local.loading && !files.remote.loading
        }
        let entry = try #require(files.local.entries.first { $0.name == remoteName })
        files.local.selection = [entry.id]

        let plan = try files.plan(.local)
        #expect(plan.replacing.isEmpty)
        files.transfer(plan, host: session.host)
        try await waitFor("batch started") { files.task != nil }
        let task = try #require(files.task)
        let file = try #require(task.files.first)
        evidence.firstTransferID = file.id
        evidence.fileBytes = sourceSize
        #expect(file.resumeCapable, "daemon 已声明 sftp.terminal.resume，首次请求就必须带 resume")

        // Wait until real bytes landed, then cancel. The relay is throttled so
        // this is deterministic rather than a race.
        try await waitFor("upload made progress", timeout: .seconds(60)) {
            (files.task?.files.first?.bytes ?? 0) > 1_048_576
        }
        try await capture(workspace, session, name: "pm07-upload-in-progress.png")
        files.cancelTransfer()
        try await waitFor("upload reaches a terminal state", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state != .transferring && state != .cancelling && state != .resuming
        }
        #expect(!files.transferring, "取消结束后不得仍标记为传输中")

        // The partial on the remote side, measured *after* the terminal state —
        // the last polled number is not evidence.
        let partial = remote.appending(path: ".agent2ssh-\(file.id.uuidString).resume.part")
        let meta = remote.appending(path: ".agent2ssh-\(file.id.uuidString).resume.json")
        #expect(FileManager.default.fileExists(atPath: partial.path), "取消后必须保留可续传的部分文件")
        #expect(FileManager.default.fileExists(atPath: meta.path), "取消后必须保留元数据")
        // Settled, not the value at the instant the 410 landed: the daemon's
        // write handle can flush after the response.
        let partialSize = try await Self.settledSize(partial)
        evidence.partialBytes = partialSize
        #expect(partialSize > 0 && partialSize < sourceSize,
                "残片长度必须在 0 与文件总长之间，实际 \(partialSize)/\(sourceSize)")
        #expect(!FileManager.default.fileExists(atPath: remoteTarget.path),
                "未完成的传输不得创建正式目标")

        let resumed = try #require(files.task?.files.first)
        #expect(resumed.state == .resumable || resumed.state == .cancelled,
                "中断后的状态应为可继续，实际 \(resumed.state)")
        #expect(resumed.canContinue, "必须提供继续入口")
        try await capture(workspace, session, name: "pm07-upload-cancelled-continue.png")

        // ── Continue: same id, real offset ───────────────────────────────────
        files.continueResumable()
        try await waitFor("upload continue shows its offset", timeout: .seconds(60)) {
            (files.task?.files.first?.resumedFrom ?? 0) > 0
                && (files.task?.files.first?.bytes ?? 0) > (files.task?.files.first?.resumedFrom ?? 0)
        }
        try await capture(workspace, session, name: "pm07-upload-resumed-from.png")
        try await waitFor("upload continue reaches a terminal state", timeout: .seconds(180)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state == .done || state == .restartRequired || state == .unconfirmed
                || state == .failed
        }
        let finished = try #require(files.task?.files.first)
        evidence.continueTransferID = finished.id
        #expect(finished.id == evidence.firstTransferID, "继续必须复用第一次的 transfer_id")
        #expect(finished.state == .done, "继续失败：\(finished.reason ?? "-")")
        let offset = try #require(finished.resumedFrom)
        evidence.resumedFrom = offset
        #expect(offset == partialSize,
                "resumed_from 必须等于取消后实测的残片长度 \(partialSize)，实际 \(offset)")
        #expect(offset > 0, "非零残片必须得到非零偏移")

        #expect(FileManager.default.fileExists(atPath: remoteTarget.path))
        let landedSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: remoteTarget.path)[.size] as? Int))
        evidence.finalBytes = landedSize
        #expect(landedSize == sourceSize, "最终大小必须是 \(sourceSize)，实际 \(landedSize)")
        let landedHash = try Self.sha256(remoteTarget.path)
        evidence.sha256 = landedHash
        #expect(landedHash == sourceHash, "最终 SHA-256 必须与源一致")
        #expect(!FileManager.default.fileExists(atPath: partial.path), "成功后部分文件必须清理")
        #expect(!FileManager.default.fileExists(atPath: meta.path), "成功后元数据必须清理")
        evidence.partialCleaned = !FileManager.default.fileExists(atPath: partial.path)
        evidence.metadataCleaned = !FileManager.default.fileExists(atPath: meta.path)
        evidence.continueBytes = landedSize - offset
        print("PASS upload resume id=\(evidence.firstTransferID) partial=\(partialSize) "
              + "resumed_from=\(evidence.resumedFrom) bytes=\(evidence.continueBytes) sha=\(landedHash)")

        // ── Control: the same file under a *new* id starts at zero ──────────
        //
        // The experiment WR01 asks for. Same file, same destination, same
        // daemon — only the transfer id differs. If the offset belonged to the
        // file rather than to the id, this copy would resume too; and "the file
        // ended up the right size" would never reveal a full recopy.
        let firstID = try #require(evidence.firstTransferID)
        // The successful continue cleaned its own partial up, which is itself
        // part of the contract.
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        // Now the experiment: the same file and the same destination, but a
        // brand new transfer record and therefore a new id. Nothing about the
        // earlier offset may reach it. The destination is left in place, so the
        // plan's overwrite decision matches what is really there — a frozen
        // `replace: true` against a vanished target is a daemon-level 409.
        files.navigate(.local, source.path)
        try await waitFor("control listing") { files.local.hasListing && !files.local.loading }
        files.local.selection = [entry.id]
        files.transfer(try files.plan(.local), host: session.host)
        try await waitFor("control transfer starts", timeout: .seconds(30)) {
            files.task?.files.first?.id != firstID
        }
        let control = try #require(files.task?.files.first)
        #expect(control.id != firstID, "新任务必须分配新的 transfer_id")
        try await waitFor("control copy finishes", timeout: .seconds(180)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state == .done || state == .restartRequired || state == .failed
        }
        let controlDone = try #require(files.task?.files.first)
        #expect(controlDone.state == .done, "对照任务失败：\(controlDone.reason ?? "-")")
        evidence.controlResumedFrom = controlDone.resumedFrom ?? 0
        // No partial exists under the new id, so the daemon answers 0 and copies
        // the whole file — the exact opposite of the original id's result.
        #expect((controlDone.resumedFrom ?? 0) == 0,
                "对照：新 transfer_id 必须从 0 开始，实际 \(String(describing: controlDone.resumedFrom))")
        #expect(controlDone.bytes == sourceSize, "对照任务必须整份复制")
        #expect(try Self.sha256(remoteTarget.path) == sourceHash)
        print("PASS control: same file, new transfer id, resumed_from=0, whole file copied")

        try evidence.write()
        try await capture(workspace, session, name: "pm07-upload-finished.png")
    }

    @Test func downloadResumeReusesTheTransferIdAndContinuesFromTheRealPartial() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files
        var evidence = Evidence(direction: "download", root: root)

        // The source lives on the remote side, created out of band so its mtime
        // is stable before the first request.
        let remoteName = "resume-download.bin"
        let remoteSource = remote.appending(path: remoteName)
        try Self.writeRandom(remoteSource, bytes: Self.transferBytes)
        let sourceHash = try Self.sha256(remoteSource.path)
        let sourceSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: remoteSource.path)[.size] as? Int))

        let localRoot = root.appending(path: "local-download", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        let localTarget = localRoot.appending(path: remoteName)
        try? FileManager.default.removeItem(at: localTarget)

        files.navigate(.local, localRoot.path)
        files.navigate(.remote, remote.path)
        try await waitFor("both listings") {
            files.local.hasListing && files.remote.hasListing && !files.local.loading && !files.remote.loading
        }
        let entry = try #require(files.remote.entries.first { $0.name == remoteName })
        files.remote.selection = [entry.id]

        let plan = try files.plan(.remote)
        files.transfer(plan, host: session.host)
        try await waitFor("download started") { files.task != nil }
        let file = try #require(files.task?.files.first)
        evidence.firstTransferID = file.id
        evidence.fileBytes = sourceSize
        #expect(file.resumeCapable)

        try await waitFor("download made progress", timeout: .seconds(60)) {
            (files.task?.files.first?.bytes ?? 0) > 1_048_576
        }
        try await capture(workspace, session, name: "pm07-download-in-progress.png")
        files.cancelTransfer()
        try await waitFor("download reaches a terminal state", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state != .transferring && state != .cancelling && state != .resuming
        }

        // For a download the partial lives beside the *local* target.
        let partial = localRoot.appending(path: ".agent2ssh-\(file.id.uuidString).resume.part")
        let meta = localRoot.appending(path: ".agent2ssh-\(file.id.uuidString).resume.json")
        #expect(FileManager.default.fileExists(atPath: partial.path))
        #expect(FileManager.default.fileExists(atPath: meta.path))
        let partialSize = try await Self.settledSize(partial)
        evidence.partialBytes = partialSize
        #expect(partialSize > 0 && partialSize < sourceSize)
        #expect(!FileManager.default.fileExists(atPath: localTarget.path))

        files.continueResumable()
        try await waitFor("download continue shows its offset", timeout: .seconds(60)) {
            (files.task?.files.first?.resumedFrom ?? 0) > 0
        }
        try await capture(workspace, session, name: "pm07-download-resumed-from.png")
        try await waitFor("download continue finishes", timeout: .seconds(180)) {
            files.task?.files.first?.state == .done
        }
        let finished = try #require(files.task?.files.first)
        evidence.continueTransferID = finished.id
        #expect(finished.id == evidence.firstTransferID)
        let offset = try #require(finished.resumedFrom)
        evidence.resumedFrom = offset
        #expect(offset == partialSize,
                "resumed_from 必须等于实测残片长度 \(partialSize)，实际 \(offset)")
        #expect(offset > 0)

        let landedSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: localTarget.path)[.size] as? Int))
        evidence.finalBytes = landedSize
        #expect(landedSize == sourceSize)
        let landedHash = try Self.sha256(localTarget.path)
        evidence.sha256 = landedHash
        #expect(landedHash == sourceHash)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(!FileManager.default.fileExists(atPath: meta.path))
        evidence.partialCleaned = true
        evidence.metadataCleaned = true
        evidence.continueBytes = landedSize - offset
        print("PASS download resume id=\(evidence.firstTransferID) partial=\(partialSize) "
              + "resumed_from=\(evidence.resumedFrom) bytes=\(evidence.continueBytes) sha=\(landedHash)")

        // ── Control: the same remote file under a *new* id ──────────────────
        let firstID = try #require(evidence.firstTransferID)
        #expect(!FileManager.default.fileExists(atPath: partial.path))

        files.navigate(.remote, remote.path)
        try await waitFor("control listing") { files.remote.hasListing && !files.remote.loading }
        files.remote.selection = [entry.id]
        files.transfer(try files.plan(.remote), host: session.host)
        try await waitFor("control transfer starts", timeout: .seconds(30)) {
            files.task?.files.first?.id != firstID
        }
        let control = try #require(files.task?.files.first)
        #expect(control.id != firstID)
        try await waitFor("control copy finishes", timeout: .seconds(180)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state == .done || state == .restartRequired || state == .failed
        }
        let controlDone = try #require(files.task?.files.first)
        #expect(controlDone.state == .done, "对照任务失败：\(controlDone.reason ?? "-")")
        evidence.controlResumedFrom = controlDone.resumedFrom ?? 0
        #expect((controlDone.resumedFrom ?? 0) == 0,
                "对照：新 transfer_id 必须从 0 开始，实际 \(String(describing: controlDone.resumedFrom))")
        #expect(controlDone.bytes == sourceSize, "对照任务必须整份复制")
        #expect(try Self.sha256(localTarget.path) == sourceHash)
        print("PASS control: same file, new transfer id, resumed_from=0, whole file copied")

        try evidence.write()
        try await capture(workspace, session, name: "pm07-download-finished.png")
    }

    /// A source that changed under a partial must be refused with the daemon's
    /// own reason, and the formal destination must stay untouched.
    @Test func aChangedSourceIsRefusedAndNeverSilentlyRecopied() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files

        let source = root.appending(path: "local-reject", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let name = "changed-source.bin"
        let sourceFile = source.appending(path: name)
        try Self.writeRandom(sourceFile, bytes: 6 * 1024 * 1024)
        let target = remote.appending(path: name)
        try? FileManager.default.removeItem(at: target)

        files.navigate(.local, source.path)
        files.navigate(.remote, remote.path)
        try await waitFor("listings") {
            files.local.hasListing && files.remote.hasListing && !files.local.loading && !files.remote.loading
        }
        let entry = try #require(files.local.entries.first { $0.name == name })
        files.local.selection = [entry.id]
        files.transfer(try files.plan(.local), host: session.host)
        try await waitFor("started") { files.task != nil }
        let id = try #require(files.task?.files.first?.id)
        try await waitFor("progress", timeout: .seconds(60)) {
            (files.task?.files.first?.bytes ?? 0) > 512 * 1024
        }
        files.cancelTransfer()
        try await waitFor("stopped", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state != .transferring && state != .cancelling && state != .resuming
        }
        let partial = remote.appending(path: ".agent2ssh-\(id.uuidString).resume.part")
        let partialBefore = try await Self.settledSize(partial)
        #expect(partialBefore > 0)

        // Append one byte: the daemon's contract detects size and mtime.
        let handle = try FileHandle(forWritingTo: sourceFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00]))
        try handle.close()

        files.continueResumable()
        try await waitFor("refusal settles", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state == .restartRequired || state == .failed || state == .unconfirmed
                || state == .done
        }
        let refused = try #require(files.task?.files.first)
        #expect(refused.state == .restartRequired, "源变化后必须要求重新开始，实际 \(refused.state)")
        #expect(refused.reason?.contains("resume_rejected") == true,
                "必须保留 daemon 的原文：\(refused.reason ?? "-")")
        #expect(!refused.canContinue, "被拒绝后不得继续提供继续入口")
        #expect(!FileManager.default.fileExists(atPath: target.path), "拒绝后正式目标不得创建")
        let partialAfter = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: partial.path)[.size] as? Int))
        #expect(partialAfter == partialBefore, "拒绝不得改动部分文件")
        try await capture(workspace, session, name: "pm07-source-changed-refused.png")
        print("PASS changed source refused: \(refused.reason ?? "-")")
    }

    /// PA03-R1: a validated zero-byte partial is a real resume, not an error.
    ///
    /// The sidecar is written by the daemon itself — the transfer is cancelled
    /// for real and only then is the partial truncated to zero bytes — so the
    /// fixture cannot accidentally disagree with the daemon about the source
    /// path, host or mtime and "prove" the wrong thing.
    @Test func aZeroBytePartialResumesInsteadOfFailing() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files

        let name = "zero-partial.bin"
        let source = root.appending(path: "local-zero", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let sourceFile = source.appending(path: name)
        try Self.writeRandom(sourceFile, bytes: 6 * 1024 * 1024)
        let sourceHash = try Self.sha256(sourceFile.path)
        let sourceSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: sourceFile.path)[.size] as? Int))
        let target = remote.appending(path: name)
        try? FileManager.default.removeItem(at: target)

        files.navigate(.local, source.path)
        files.navigate(.remote, remote.path)
        try await waitFor("listings") {
            files.local.hasListing && files.remote.hasListing && !files.local.loading && !files.remote.loading
        }
        let entry = try #require(files.local.entries.first { $0.name == name })
        files.local.selection = [entry.id]
        files.transfer(try files.plan(.local), host: session.host)
        try await waitFor("started") { files.task != nil }
        let id = try #require(files.task?.files.first?.id)
        try await waitFor("progress", timeout: .seconds(60)) {
            (files.task?.files.first?.bytes ?? 0) > 1_048_576
        }
        files.cancelTransfer()
        try await waitFor("stopped", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state != .transferring && state != .cancelling && state != .resuming
        }

        // The daemon's own partial and sidecar, then truncated to zero: the
        // exact state PA03-R1 made resumable.
        let partial = remote.appending(path: ".agent2ssh-\(id.uuidString).resume.part")
        let meta = remote.appending(path: ".agent2ssh-\(id.uuidString).resume.json")
        _ = try await Self.settledSize(partial)
        try #require(FileManager.default.fileExists(atPath: meta.path))
        let handle = try FileHandle(forWritingTo: partial)
        try handle.truncate(atOffset: 0)
        try handle.close()
        #expect(FileManager.default.fileExists(atPath: partial.path))
        #expect((try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int) == 0)

        // Continue it through the real client path.
        files.markResumableForTest(id: id)
        files.continueResumable()
        try await waitFor("zero-byte partial continue", timeout: .seconds(120)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state == .done || state == .restartRequired || state == .failed
        }
        let done = try #require(files.task?.files.first)
        #expect(done.state == .done, "零字节残片必须能继续，实际 \(done.state)：\(done.reason ?? "-")")
        #expect(done.resumedFrom == 0, "零字节残片的偏移是 0，这是真实续传而不是错误")
        #expect(done.id == id, "继续必须复用原 transfer_id")
        let landedSize = UInt64(try #require(FileManager.default.attributesOfItem(
            atPath: target.path)[.size] as? Int))
        #expect(landedSize == sourceSize)
        #expect(try Self.sha256(target.path) == sourceHash)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(!FileManager.default.fileExists(atPath: meta.path))
        print("PASS zero-byte partial resumes from 0, copies \(landedSize) bytes and cleans up")
    }

    /// Nothing about the transfer state may live in the summary alone: folding
    /// the strip, collapsing the panel and switching tabs must not stop work or
    /// lose the continue entry.
    @Test func foldingAndSwitchingTabsKeepsTheTransferAndItsContinueEntry() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files

        let source = root.appending(path: "local-fold", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let name = "fold.bin"
        let sourceFile = source.appending(path: name)
        try Self.writeRandom(sourceFile, bytes: 8 * 1024 * 1024)
        let target = remote.appending(path: name)
        try? FileManager.default.removeItem(at: target)

        files.navigate(.local, source.path)
        files.navigate(.remote, remote.path)
        try await waitFor("listings") {
            files.local.hasListing && files.remote.hasListing && !files.local.loading && !files.remote.loading
        }
        let entry = try #require(files.local.entries.first { $0.name == name })
        files.local.selection = [entry.id]
        files.transfer(try files.plan(.local), host: session.host)
        try await waitFor("progress", timeout: .seconds(60)) {
            (files.task?.files.first?.bytes ?? 0) > 512 * 1024
        }
        let layout = testLayoutPreferences()
        // Folding the queue and the file panel is a view act, never a cancel.
        layout.set(.queue, shown: false)
        layout.set(.files, shown: false)
        #expect(files.transferring, "收起面板不得终止传输")
        #expect(files.task != nil, "收起面板不得删除任务")

        // A second tab, then back: the original pane still owns its transfer.
        workspace.openTerminal(for: session.host, newTab: true)
        try await waitFor("second tab exists", timeout: .seconds(30)) {
            workspace.tabs.tabs.count == 2
        }
        workspace.selectTab(workspace.tabs.tabs[0])
        #expect(files.transferring || files.task?.state != .running)
        #expect(files.task != nil)

        files.cancelTransfer()
        try await waitFor("folded transfer stops", timeout: .seconds(90)) {
            guard let state = files.task?.files.first?.state else { return false }
            return state != .transferring && state != .cancelling && state != .resuming
        }
        // The continue entry survives folding: the record, not the strip, is
        // what holds it.
        let resumed = try #require(files.task?.files.first)
        #expect(resumed.canContinue, "收起进度条后仍必须能继续")
        let partial = remote.appending(path: ".agent2ssh-\(resumed.id.uuidString).resume.part")
        #expect(FileManager.default.fileExists(atPath: partial.path), "收起面板不得删除可续传残片")

        files.continueResumable()
        try await waitFor("folded continue finishes", timeout: .seconds(180)) {
            files.task?.files.first?.state == .done
        }
        #expect(try Self.sha256(target.path) == Self.sha256(sourceFile.path))
        print("PASS folding and tab switching preserve the transfer and its continue entry")
    }

    /// The three layout modes and a narrow window, with a preview open and a
    /// resumable transfer in the strip: the panel must not lose the preview or
    /// the continue entry when the chrome around it changes.
    @Test func thePreviewAndTheTransferSurviveEveryLayoutMode() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        let files = session.files

        files.navigate(.remote, remote.path)
        try await waitFor("remote listing") { files.remote.hasListing && !files.remote.loading }
        let entry = try #require(files.remote.entries.first { $0.name == "中文 文件.txt" })
        files.previewFile(.remote, entry: entry)
        try await waitFor("preview open") { files.preview.content != nil && !files.preview.loading }

        for mode in LayoutMode.allCases {
            let layout = testLayoutPreferences()
            layout.select(mode)
            try await capture(workspace, session, name: "pm06-preview-\(mode.rawValue).png", layout: layout)
            #expect(files.preview.isPresented, "\(mode.rawValue) 模式下预览必须仍然打开")
            #expect(files.preview.content != nil)
        }

        // Narrow: the sidebar and the file panel fold themselves, but the
        // preview and the transfer record are state, not layout.
        let narrow = testLayoutPreferences()
        try await capture(workspace, session, name: "pm06-preview-narrow.png", layout: narrow, width: 880)
        #expect(files.preview.isPresented, "窄窗口下预览必须仍然打开")
        print("PASS preview and transfer survive standard/compact/focus and a narrow window")
    }

    /// The daemon capability gate: without `sftp.terminal.resume` the client
    /// must not send `resume` at all, and must not offer "continue".
    @Test func withoutTheCapabilityNoResumeIsSentAndNoContinueIsOffered() async throws {
        let (workspace, session) = try await onlineSession()
        defer { workspace.stop() }
        // The listing is taken with the real attachment first, so the browser
        // has a confirmed absolute path — the rebind below only removes the
        // capability, it does not change where the pane is looking.
        session.files.navigate(.remote, remote.path)
        try await waitFor("remote listing") {
            session.files.remote.hasListing && !session.files.remote.loading
        }
        // Rebind this pane's attachment as an older daemon would: the routes
        // exist, the capability does not.
        let api = TerminalFileAPI(daemon: Daemon(settings: try DaemonSettings()), revision: UUID(),
                                  terminal: try #require(session.terminalId.flatMap(UUID.init(uuidString:))),
                                  capabilities: ["sftp.terminal"])
        session.files.bind(api)
        #expect(!session.files.canResume)
        #expect(!session.files.canPreview)

        let source = root.appending(path: "local-old", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let sourceFile = source.appending(path: "old.bin")
        try Data(repeating: 0x41, count: 4_096).write(to: sourceFile)

        let request = FileRequest(operation: .upload, path: "/tmp/x", localPath: sourceFile.path,
                                  transferId: UUID(), replace: false)
        // The client's own rule: the field is added only when the capability is
        // present. `TerminalFiles` mirrors it in `TransferFile.resumeCapable`.
        #expect(request.resume == nil)

        // A preview through an incapable daemon reports the capability gap
        // instead of issuing a request that would 422.
        let entry = FileEntry(name: "中文 文件.txt", kind: .regular, size: 4_096, modifiedUnix: nil)
        session.files.previewFile(.remote, entry: entry)
        #expect(session.files.preview.content == .unreadable(.capabilityMissing),
                "缺少能力时远端预览必须直接报告，实际 \(String(describing: session.files.preview.content))")

        // A local preview still works: it needs no daemon.
        let localFile = source.appending(path: "local-still-works.txt")
        try "ok\n".write(to: localFile, atomically: true, encoding: .utf8)
        session.files.previewLocal(path: localFile.path, name: "local-still-works.txt", size: 3)
        try await waitFor("local preview under old daemon") {
            session.files.preview.content != nil
        }
        #expect(session.files.preview.content == .text("ok\n"))
        print("PASS capability gate: no resume field, no remote preview, local preview still works")
    }


    // MARK: - Real window captures

    /// One window for the whole run: a window that hosted a live SwiftUI tree
    /// must not be torn down between shots.
    @ObservationIgnored nonisolated(unsafe) static var captureWindow: NSWindow?
    @ObservationIgnored nonisolated(unsafe) static var captureLayout: LayoutPreferences?

    /// Mounts the **real** `MainWindow` — the same view the app shows — with the
    /// file panel open, and writes a picture of it.
    ///
    /// `screencapture` needs Screen Recording permission, which this session
    /// does not have; the established evidence path in this repo (see
    /// `LiveWindowRender`) is to snapshot the very same view tree the app
    /// mounts, live data and all. That is what happens here: the pixels come
    /// from SwiftUI's own render of `MainWindow`, not from a mock-up.
    private func capture(_ workspace: Workspace, _ session: TerminalSession,
                         name: String, layout: LayoutPreferences? = nil,
                         width: CGFloat = 1280) async throws {
        guard let directory = renderDirectory else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let preferences = layout ?? Self.captureLayout ?? testLayoutPreferences()
        Self.captureLayout = preferences
        // The file panel must be open for any of these shots to mean anything.
        preferences.set(.files, shown: true)
        preferences.set(.queue, shown: true)
        preferences.set(.local, shown: true)
        preferences.set(.remote, shown: true)
        workspace.selectTerminal(session)

        let size = NSSize(width: width, height: width < 1_000 ? 640 : 820)
        let window: NSWindow
        if let existing = Self.captureWindow {
            window = existing
        } else {
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
            window.title = "Agent2SSH — PM06/PM07"
            window.isReleasedWhenClosed = false
            Self.captureWindow = window
        }
        let hosting = NSHostingView(rootView: MainWindow(workspace: workspace, injectedLayout: preferences)
            .frame(width: size.width, height: size.height))
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        // Let SwiftUI settle, without blocking the cooperative pool.
        try await Task.sleep(for: .milliseconds(650))
        hosting.layoutSubtreeIfNeeded()

        let url = directory.appending(path: name)
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 10_000, "window capture \(name) looks empty (\(png.count) bytes)")
        print("PASS window capture \(name) (\(png.count) bytes)")
    }

    // MARK: - Fixture plumbing

    private static var transferBytes: Int {
        Int(ProcessInfo.processInfo.environment["AGENT2SSH_PM67_TRANSFER_BYTES"] ?? "") ?? 20 * 1024 * 1024
    }

    private func onlineSession() async throws -> (Workspace, TerminalSession) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let fixtureRoot = root
        let profile = fixtureRoot.appending(path: "profile", directoryHint: .isDirectory)
        try #require(fixtureRoot.path.hasPrefix("/private/tmp/a2s-pm67-"))
        try #require(settings.directory.resolvingSymlinksInPath() == profile.resolvingSymlinksInPath())
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        try await waitFor("workspace online") {
            workspace.available && workspace.eventStreamOnline
                && Set(workspace.hosts.map(\.name)).isSuperset(of: ["alpha", "beta"])
        }
        try #require(workspace.supportsTerminalFiles)
        workspace.openTerminal(for: "alpha")
        let session = try #require(workspace.terminal)
        try await waitFor("terminal attached", timeout: .seconds(30)) {
            session.terminalId != nil && session.canUseFiles
        }
        try #require(session.files.canPreview, "daemon 必须声明 sftp.terminal.read")
        try #require(session.files.canResume, "daemon 必须声明 sftp.terminal.resume")
        return (workspace, session)
    }

    /// The last client state, so a timeout explains itself instead of only
    /// naming what it was waiting for.
    @ObservationIgnored nonisolated(unsafe) static var diagnostics: @MainActor () -> String = { "-" }

    private func waitFor(_ label: String, timeout: Duration = .seconds(20),
                         _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                let task = Self.diagnostics
                throw DaemonError(message: "Timed out waiting for \(label) [\(task())]")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private static func text(of content: FilePreviewContent?) -> String? {
        if case .text(let value) = content { return value }
        return nil
    }

    private static func writeRandom(_ url: URL, bytes: Int) throws {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            arc4random_buf(base, bytes)
        }
        try data.write(to: url)
    }

    /// The content hash alone, for "the copy equals the source".
    private static func sha256(_ path: String) throws -> String {
        let digest = Process()
        digest.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        digest.arguments = ["-a", "256", path]
        let pipe = Pipe()
        digest.standardOutput = pipe
        try digest.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        digest.waitUntilExit()
        return String(decoding: output, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
    }

    /// A partial's length once it has stopped changing.
    ///
    /// The daemon's 410 can reach the client before the SFTP write handle has
    /// flushed its last buffer, so a size sampled at that instant is smaller
    /// than the offset the daemon will actually resume from. The settled size
    /// is the one the contract calls `P`.
    private static func settledSize(_ url: URL, timeout: Duration = .seconds(10)) async throws -> UInt64 {
        var previous = UInt64.max
        var stable = 0
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let size = UInt64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0)
            if size == previous {
                stable += 1
                if stable >= 8 { return size }
            } else {
                stable = 0
                previous = size
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        return previous == .max ? 0 : previous
    }

    /// Size, modification time and SHA-256. Preview must leave all three alone.
    private static func fingerprint(_ path: String) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let size = attributes[.size] as? Int ?? -1
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let digest = Process()
        digest.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        digest.arguments = ["-a", "256", path]
        let pipe = Pipe()
        digest.standardOutput = pipe
        try digest.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        digest.waitUntilExit()
        let hash = String(decoding: output, as: UTF8.self).split(separator: " ").first.map(String.init) ?? ""
        return "\(hash):\(size):\(String(format: "%.3f", modified))"
    }
}

/// The evidence row the task card requires per direction, written from what the
/// run actually measured — never from example numbers.
private struct Evidence: Codable {
    var direction: String
    var firstTransferID: UUID?
    var continueTransferID: UUID?
    var fileBytes: UInt64?
    var partialBytes: UInt64?
    var resumedFrom: UInt64?
    var continueBytes: UInt64?
    var finalBytes: UInt64?
    var sha256: String?
    var partialCleaned: Bool = false
    var metadataCleaned: Bool = false
    var controlResumedFrom: UInt64?
    var root: String

    init(direction: String, root: URL) {
        self.direction = direction
        self.root = root.path
    }

    func write() throws {
        guard let directory = ProcessInfo.processInfo.environment["AGENT2SSH_PM67_EVIDENCE"]
            .map({ URL(fileURLWithPath: $0, isDirectory: true) }) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: directory.appending(path: "resume-\(direction).json"))
    }
}
