import AppKit
import GhosttyVt
import Testing
@testable import Agent2SSHNative

@MainActor @Test func commandBlocksWithInferredPromptAndScrollback() throws {
    let vt = GhosttyTerminalModel(cols: 36, rows: 5, trackCommands: true)
    vt.feed("poc> ")
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("printf hello\r".utf8))
    vt.feed("printf hello\r\nhello\r\npoc> ")
    let first = try #require(vt.commands.summaries.first)
    #expect(first.command == "printf hello")
    #expect(first.origin == .inferred)
    #expect(first.state == .promptReturned)
    #expect(first.exitCode == nil)
    #expect(vt.canSearchCommandHistory)
    let text = try #require(vt.commandBlockText(first.id))
    #expect(text.contains("printf hello"))
    #expect(text.contains("\nhello"))
    #expect(!text.hasSuffix("poc>"))
    vt.acceptedCommandInput(Data("ls\r".utf8))
    vt.feed("ls\r\n" + String(repeating: "other\r\n", count: 16) + "poc> ")
    #expect(vt.commands.summaries.count == 2)
    #expect(vt.commandBlockText(first.id) == text)
    #expect(vt.locateCommandBlock(first.id))
    #expect(vt.visibleCommandRanges().contains { $0.id == first.id })
    vt.resize(cols: 24, rows: 5, cellWidth: 8, cellHeight: 18)
    #expect(vt.commandBlockText(first.id)?.contains("hello") == true)
    #expect(vt.commands.history.map(\.text) == ["ls", "printf hello"])
}

@MainActor @Test func semanticCommandBlocksSeparateSeveralMarkersInOneFrame() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("\u{1b}]133;A\u{7}odd prompt! \u{1b}]133;B\u{7}")
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("false\r".utf8))
    vt.feed("false\r\n\u{1b}]133;C\u{7}first output\r\n\u{1b}]133;D;7\u{7}\u{1b}]133;A\u{7}odd prompt! \u{1b}]133;B\u{7}")
    let one = try #require(vt.commands.summaries.first)
    #expect(one.command == "false")
    #expect(one.origin == .shell)
    #expect(one.state == .finished)
    #expect(one.exitCode == 7)
    #expect(vt.commandBlockText(one.id)?.contains("first output") == true)
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("echo second\r".utf8))
    vt.feed("echo second\r\n\u{1b}]133;C\u{7}second output\r\n\u{1b}]133;D;0\u{7}\u{1b}]133;A\u{7}odd prompt! \u{1b}]133;B\u{7}")
    let two = try #require(vt.commands.summaries.last)
    #expect(two.id != one.id)
    #expect(two.exitCode == 0)
    #expect(vt.commandBlockText(one.id)?.contains("second output") == false)
    #expect(vt.commandBlockText(two.id)?.contains("first output") == false)
    #expect(vt.commands.history.map(\.text) == ["echo second", "false"])
    vt.feed("\u{1b}[?1049h\u{1b}[H")
    #expect(!vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("application input\r".utf8))
    vt.feed("\u{1b}[?1049l")
    #expect(vt.commands.history.count == 2)
    #expect(vt.canSearchCommandHistory)
}

@MainActor @Test func commandHistoryDoesNotCaptureRunningProgramInput() throws {
    let vt = GhosttyTerminalModel(cols: 36, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("read answer\r".utf8))
    vt.feed("read answer\r\nPassword: ")
    #expect(!vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("not-a-command\r".utf8))
    vt.feed("\r\npoc> ")
    #expect(vt.commands.history.map(\.text) == ["read answer"])
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("read answer\r".utf8))
    vt.feed("read answer\r\npoc> ")
    #expect(vt.commands.history.count == 1)
    vt.acceptedCommandInput(Data("sleep 1\r".utf8))
    vt.feed("sleep 1\r\n")
    vt.commandConnectionClosed()
    #expect(vt.commands.summaries.last?.state == .connectionEnded)
    #expect(!vt.canSearchCommandHistory)
}

@Test func commandInputEstimateHandlesUTF8AndBracketedPaste() {
    var estimate = TerminalInputEstimate()
    let bytes = Array("echo 中文".utf8)
    for byte in bytes { _ = estimate.consume(Data([byte])) }
    _ = estimate.consume(Data([127]))
    _ = estimate.consume(Data("字".utf8))
    let events = estimate.consume(Data([13]))
    guard case .submitted(let text)? = events.first else { Issue.record("Missing submission"); return }
    #expect(text == "echo 中字")
    _ = estimate.consume(Data("\u{1b}[200~echo a\necho b\u{1b}[201~".utf8))
    let pasted = estimate.consume(Data([13]))
    guard case .submitted(let multiline)? = pasted.first else { Issue.record("Missing multiline submission"); return }
    #expect(multiline == "echo a\necho b")
}

@MainActor @Test func inferredBlockKeepsOutputWithoutTrailingNewline() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("printf hi\r".utf8))
    vt.feed("printf hi\r\nhipoc> ")
    let first = try #require(vt.commands.summaries.last)
    #expect(first.state == .promptReturned)
    #expect(vt.commandBlockText(first.id)?.hasSuffix("hi") == true)
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("echo next\r".utf8))
    vt.feed("echo next\r\nnext\r\npoc> ")
    let second = try #require(vt.commands.summaries.last)
    #expect(vt.commandBlockText(second.id)?.hasPrefix("poc> echo next") == true)
}

@MainActor @Test func semanticRedrawKeepsAlreadyTypedCommand() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    let prompt = "\u{1b}]133;A\u{7}poc> \u{1b}]133;B\u{7}"
    vt.feed(prompt)
    vt.acceptedCommandInput(Data("echo ".utf8))
    vt.feed("echo ")
    vt.feed("\r\u{1b}[2K" + prompt + "echo ")
    vt.acceptedCommandInput(Data("hello\r".utf8))
    vt.feed("hello\r\n\u{1b}]133;C\u{7}hello\r\n\u{1b}]133;D;0\u{7}" + prompt)
    #expect(vt.commands.history.map(\.text) == ["echo hello"])
    #expect(vt.commands.summaries.count == 1)
}

@MainActor @Test func semanticContinuationKeepsOneCommandAndOneExitCode() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 10, trackCommands: true)
    let prompt = "\u{1b}]133;A\u{7}poc> \u{1b}]133;B\u{7}"
    vt.feed(prompt)
    vt.acceptedCommandInput(Data("echo 'one\r".utf8))
    vt.feed("echo 'one\r\n\u{1b}]133;P;k=s\u{7}> \u{1b}]133;B\u{7}")
    #expect(!vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("two'\r".utf8))
    vt.feed("two'\r\n\u{1b}]133;C\u{7}one\r\ntwo\r\n\u{1b}]133;D;0\u{7}" + prompt)
    #expect(vt.commands.summaries.count == 1)
    #expect(vt.commands.summaries.first?.exitCode == 0)
    #expect(vt.commands.history.map(\.text) == ["echo 'one\ntwo'"])
    #expect(vt.canSearchCommandHistory)
}

@MainActor @Test func unrelatedGenericPromptDoesNotEndRunningInferredBlock() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("read answer\r".utf8))
    vt.feed("read answer\r\nAnswer> ")
    #expect(!vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("program-input\r".utf8))
    vt.feed("\r\npoc> ")
    #expect(vt.commands.history.map(\.text) == ["read answer"])
    #expect(vt.commands.summaries.count == 1)
    #expect(vt.canSearchCommandHistory)
}

@MainActor @Test func fragmentedPromptStillRetainsOutputWithoutNewline() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc>")
    vt.feed(" ")
    vt.acceptedCommandInput(Data("printf hi\r".utf8))
    vt.feed("printf hi\r\nhipoc>")
    vt.feed(" ")
    let block = try #require(vt.commands.summaries.last)
    #expect(block.state == .promptReturned)
    #expect(vt.commandBlockText(block.id)?.hasSuffix("hi") == true)
    #expect(vt.canSearchCommandHistory)
}

@MainActor @Test func unacknowledgedComplexEditDoesNotReplayStaleEcho() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("echo old".utf8))
    vt.feed("echo old")
    vt.acceptedCommandInput(Data("\u{1b}[A\r".utf8))
    vt.feed("\r\u{1b}[2Kpoc> echo new\r\nnew\r\npoc> ")
    #expect(vt.commands.history.isEmpty)
    #expect(vt.commands.summaries.count == 1)
    #expect(vt.commands.summaries.last?.command == nil)
}

@Test func oversizedBracketedPasteDoesNotAccumulateUnboundedInput() {
    var estimate = TerminalInputEstimate()
    _ = estimate.consume(Data("\u{1b}[200~".utf8))
    _ = estimate.consume(Data(repeating: 10, count: TerminalInputEstimate.byteLimit + 1024))
    #expect(estimate.text.utf8.count <= TerminalInputEstimate.byteLimit)
    _ = estimate.consume(Data("\u{1b}[201~".utf8))
    let events = estimate.consume(Data([13]))
    guard case .submitted(let command)? = events.first else { Issue.record("Missing submission"); return }
    #expect(command?.utf8.count == nil)
}

@MainActor @Test func semanticInputOnlyMarkerStartsAtNewPromptAfterExit() throws {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    let prompt = "poc> \u{1b}]133;B\u{7}"
    vt.feed(prompt)
    vt.acceptedCommandInput(Data("echo first\r".utf8))
    vt.feed("echo first\r\n\u{1b}]133;C\u{7}first\r\n\u{1b}]133;D;0\u{7}" + prompt)
    #expect(vt.canSearchCommandHistory)
    vt.acceptedCommandInput(Data("echo second\r".utf8))
    vt.feed("echo second\r\n\u{1b}]133;C\u{7}second\r\n\u{1b}]133;D;0\u{7}" + prompt)
    let second = try #require(vt.commands.summaries.last)
    #expect(vt.commands.summaries.count == 2)
    #expect(vt.commandBlockText(second.id)?.hasPrefix("poc> echo second") == true)
    #expect(vt.commandBlockText(second.id)?.contains("echo first") == false)
}

@MainActor @Test func fragmentedPromptEchoStartsAfterFinalSpace() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc>")
    vt.feed(" ")
    vt.acceptedCommandInput(Data("echo x".utf8))
    vt.feed("echo x")
    vt.acceptedCommandInput(Data("\u{1b}[D".utf8))
    vt.feed("\u{1b}[D")
    vt.acceptedCommandInput(Data([13]))
    vt.feed("\r\nx\r\npoc> ")
    #expect(vt.commands.history.map(\.text) == ["echo x"])
}

@MainActor @Test func directoryNamePromptCanChangeAfterCD() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("start$ ")
    vt.acceptedCommandInput(Data("cd next\r".utf8))
    vt.feed("cd next\r\nnext$ ")
    #expect(vt.canSearchCommandHistory)
    #expect(vt.commands.history.map(\.text) == ["cd next"])
}

@MainActor @Test func commandPasteReportsActualQueueRejection() {
    let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.feed(Data("poc> \u{1b}[?2004h".utf8))
    var offered = Data()
    var rawWrites = 0
    view.sendUserInput = { _ in rawWrites += 1 }
    view.sendUserPaste = { chunks in
        offered = chunks.reduce(into: Data()) { $0.append($1) }
        return false
    }
    #expect(view.deliver("echo replay") == .queueRejected)
    #expect(String(decoding: offered, as: UTF8.self) == "\u{1b}[200~echo replay\u{1b}[201~")
    #expect(rawWrites == 0)
    view.sendUserPaste = { _ in true }
    #expect(view.deliver("echo replay") == .accepted(chunks: 1))
}

@MainActor @Test func reopeningCommandPanelInvalidatesOldPanelIdentity() {
    let session = TerminalSession(profile: Host(name: "poc", host: "192.0.2.1"), number: 1)
    session.openCommandPanel(.history)
    let original = session.commandPanelID
    session.dismissCommandPanel()
    session.openCommandPanel(.history)
    #expect(session.commandPanelID != original)
    session.openCommandPanel(.blocks)
    #expect(session.commandPanel == .blocks)
}

@MainActor @Test func oversizedCommandImagePreservesClipboard() async throws {
    let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.feed(Data("poc> ".utf8))
    view.terminal.acceptedCommandInput(Data("echo hello\r".utf8))
    view.feed(Data("echo hello\r\nhello\r\npoc> ".utf8))
    let block = try #require(view.terminal.commands.summaries.last)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("KEEP", forType: .string)
    let center = ClipboardCopyCenter()
    center.redact = { _ in String(repeating: "long redacted line\n", count: 5000) }
    view.copyCenter = center
    if case .failed = await view.copyCommandBlock(block.id, image: true, imagePasteboard: board) {} else {
        Issue.record("Oversized image should be refused")
    }
    #expect(board.string(forType: .string) == "KEEP")
}

@MainActor @Test func supersededImageWriterDoesNotOverwriteNewerTextCopy() async throws {
    let center = ClipboardCopyCenter()
    var imageWrote = false
    var textWrote: String?
    center.redact = { text in
        if text == "older" { try await Task.sleep(for: .milliseconds(100)) }
        return "redacted " + text
    }
    center.writeClipboard = { textWrote = $0; return true }
    let old = Task {
        await center.copy(text: "older", sourceId: UUID(), writer: { _ in
            imageWrote = true
            return true
        })
    }
    // Wait until the older request actually entered the redaction pipeline.
    let deadline = ContinuousClock.now + .seconds(1)
    while !center.hasPendingRequest && ContinuousClock.now < deadline { await Task.yield() }
    try #require(center.hasPendingRequest)
    _ = await center.copy(text: "newer", sourceId: UUID())
    #expect(await old.value == .superseded)
    #expect(!imageWrote)
    #expect(textWrote == "redacted newer")
}

@MainActor @Test func enhancedKeyboardReturnStopsHistoryCaptureWhileCommandRuns() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 6, trackCommands: true)
    vt.feed("poc> \u{1b}[>8u")
    let enter = vt.key(GHOSTTY_KEY_ENTER)
    #expect(enter != Data([13]))
    let keypad = vt.key(GHOSTTY_KEY_NUMPAD_ENTER)
    #expect(TerminalInputEstimate.isSubmission(enter))
    #expect(TerminalInputEstimate.isSubmission(keypad))
    #expect(!TerminalInputEstimate.isSubmission(Data("\u{1b}[13;2u".utf8)))
    #expect(!TerminalInputEstimate.isSubmission(Data("\u{1b}[13;1:3u".utf8)))
    vt.acceptedCommandInput(Data("echo hello".utf8))
    vt.acceptedCommandInput(enter)
    #expect(!vt.canSearchCommandHistory)
    vt.feed("echo hello\r\nhello\r\npoc> ")
    #expect(vt.commands.history.map(\.text) == ["echo hello"])
    #expect(vt.canSearchCommandHistory)
}

@MainActor @Test func promptRedrawAfterQueuedReturnDoesNotSplitTheBlock() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    let prompt = "\u{1b}]133;A\u{7}poc> \u{1b}]133;B\u{7}"
    vt.feed(prompt)
    vt.acceptedCommandInput(Data("echo hello".utf8))
    vt.feed("echo hello")
    vt.acceptedCommandInput(Data([13]))
    vt.feed("\r\u{1b}[2K" + prompt + "echo hello\r\n\u{1b}]133;C\u{7}hello\r\n\u{1b}]133;D;0\u{7}" + prompt)
    #expect(vt.commands.summaries.count == 1)
    #expect(vt.commands.summaries.first?.state == .finished)
    #expect(vt.commands.history.map(\.text) == ["echo hello"])
}

@MainActor @Test func inferredContinuationOmitsPartialCommandOnlyWhenInputContinues() {
    let vt = GhosttyTerminalModel(cols: 40, rows: 8, trackCommands: true)
    vt.feed("poc> ")
    vt.acceptedCommandInput(Data("echo '>'\r".utf8))
    vt.feed("echo '>'\r\n> ")
    #expect(!vt.canSearchCommandHistory)
    vt.feed("\r\npoc> ")
    #expect(vt.commands.history.map(\.text) == ["echo '>'"])

    vt.acceptedCommandInput(Data("echo 'one\r".utf8))
    vt.feed("echo 'one\r\n> ")
    vt.acceptedCommandInput(Data("two'\r".utf8))
    vt.feed("two'\r\none\r\ntwo\r\npoc> ")
    #expect(vt.commands.summaries.count == 2)
    #expect(vt.commands.summaries.last?.command == nil)
    #expect(vt.commands.history.map(\.text) == ["echo '>'"])
    #expect(vt.canSearchCommandHistory)
}
