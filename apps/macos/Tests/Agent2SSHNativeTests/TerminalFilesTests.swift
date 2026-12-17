import Foundation
import Testing
@testable import Agent2SSHNative

@Test func osc7RecognizesChunkedPathsAndIgnoresUnrelatedOutput() {
    var decoder = TerminalDirectoryParser()
    #expect(decoder.consume(Data("prompt \u{1b}]7;file://ssh-host/tmp/".utf8)) == nil)
    #expect(decoder.consume(Data("%E4%B8%AD%20A\u{1b}".utf8)) == nil)
    #expect(decoder.consume(Data("\\prompt".utf8)) == "/tmp/中 A")
    #expect(decoder.consume(Data("\u{1b}]0;/tmp/other\u{7}".utf8)) == nil)
    #expect(decoder.consume(Data("\u{1b}]7;https://ssh-host/tmp/path\u{7}".utf8)) == nil)
    #expect(decoder.consume(Data("\u{1b}]7;file:///tmp/a%0Ab\u{7}".utf8)) == nil)
    #expect(decoder.consume(Data("\u{1b}]7;file:///new\u{7}".utf8)) == "/new")
}

@Test func shellPathIsQuotedWithoutIncludingInputControls() {
    #expect(FilePath.shellQuoted("/a path/it's $HOME") == "'/a path/it'\\''s $HOME'")
    #expect(FilePath.shellQuoted("/path/line\nfeed") == nil)
    #expect(FilePath.shellQuoted("/path/\u{1b}[F") == nil)
    #expect(!FilePath.validName("../x"))
    #expect(FilePath.validName("目录 .txt"))
    #expect(FilePath.parent("/dir") == "/")
    #expect(FilePath.join("/", "name") == "/name")
}

@Test @MainActor func localFileActionsRefuseToReplaceWithoutAFileTransfer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = root.appendingPathComponent("甲 文件")
    let b = root.appendingPathComponent("乙 文件")
    try LocalFiles.change(.init(operation: .mkdir, path: a.path))
    try LocalFiles.change(.init(operation: .mkdir, path: b.path))
    #expect(throws: POSIXError.self) { try LocalFiles.change(.init(operation: .mkdir, path: a.path)) }
    #expect(throws: POSIXError.self) { try LocalFiles.change(.init(operation: .rename, path: a.path, to: b.path)) }
    let before = try LocalFiles.list(root.path)
    #expect(Set(before.entries.map(\.name)) == ["甲 文件", "乙 文件"])
    try LocalFiles.change(.init(operation: .remove, path: a.path, directory: true, recursive: true))
    #expect(try LocalFiles.list(root.path).entries.map(\.name) == ["乙 文件"])
}


@Test func onlyMarkedRateRefusalCarriesSFTPWaitDuration() throws {
    let url = try #require(URL(string: "http://127.0.0.1:18030/sftp/terminal/example"))
    for (status, json, delay) in [
        (429, #"{"error":"rate","sftp_retry_after_secs":2}"#, 2 as Int?),
        (429, #"{"error":"rate"}"#, nil),
        (409, #"{"error":"conflict","sftp_retry_after_secs":2}"#, nil),
        (500, #"{"error":"disconnected","sftp_retry_after_secs":2}"#, nil),
    ] {
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: "1.1", headerFields: nil))
        do {
            try Daemon.check(response, data: Data(json.utf8))
            Issue.record("Expected a refusal")
        } catch let error as DaemonError {
            #expect(error.sftpRetryAfterSecs == delay)
        }
    }
}
