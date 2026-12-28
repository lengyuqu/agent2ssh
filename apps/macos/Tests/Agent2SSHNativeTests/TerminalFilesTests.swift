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

/// MAC-FIX-01: dual directories with identically named children must keep
/// distinct transfer_ids, directory entries must not remain `.waiting`, and
/// `directoryPlan` / `mkdir` failures must mark the batch failed.
private final class FakeDirTransport: TerminalFileTransport, @unchecked Sendable {
    let revision = UUID()
    let terminal = UUID()
    let capabilities: Set<String> = ["sftp.terminal", "sftp.terminal.resume"]
    var supportsPreview: Bool { false }
    var supportsResume: Bool { true }
    var listHandler: (String) async throws -> FileListing = { FileListing(path: $0, entries: []) }
    var runHandler: (FileRequest) async throws -> FileResult = { _ in FileResult(ok: true, bytes: 1, resumedFrom: nil) }
    private var recordedUploads: [FileRequest] = []
    private let lock = NSLock()
    var uploads: [FileRequest] { lock.withLock { recordedUploads } }

    func list(_ path: String) async throws -> FileListing { try await listHandler(path) }
    func run(_ request: FileRequest) async throws -> FileResult {
        if request.operation == .upload || request.operation == .download {
            lock.withLock { recordedUploads.append(request) }
        }
        return try await runHandler(request)
    }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
        try Daemon.decode(FileReadResult.self, from: Data(#"{"ok":true,"size":0,"truncated":false,"binary":false,"content":""}"#.utf8))
    }
    func progress(_ id: UUID) async throws -> FileProgress { FileProgress(bytes: 0, total: 1, resumedFrom: nil) }
    func cancel(_ id: UUID) async throws {}
}

@Test @MainActor func downloadRetryKeepsItsEndpointsAndPhysicalDestinationAcrossTabs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let name = "读我 01.txt"
    let bytes = Data("目录测试 01\n".utf8)
    let target = root.appendingPathComponent(name)
    let tabs = TerminalTabs()
    let alpha = tabs.insert(Host(name: "alpha", host: "127.0.0.1", port: 24061))
    let beta = tabs.insert(Host(name: "beta", host: "127.0.0.1", port: 24062))
    let transport = FakeDirTransport()
    transport.runHandler = { _ in throw DaemonError(message: "connection reset", status: 400) }
    alpha.files.bind(transport)
    alpha.files.transfer(FileTransferPlan(direction: .remote, source: "/srv", destination: root.path,
        entries: [FileEntry(name: name, kind: .regular, size: UInt64(bytes.count), modifiedUnix: nil)],
        replacing: []), host: alpha.host)
    tabs.activate(beta)
    await alpha.files.waitForWorkForTest()

    let interrupted = try #require(alpha.files.task)
    #expect(interrupted.state == .resumable)
    #expect(interrupted.endpointRoute == "alpha → " + L("此 Mac"))
    #expect(interrupted.destinationPath == target.path)
    #expect(interrupted.localDestinationURL == nil)
    #expect(beta.files.task == nil)

    transport.runHandler = { request in
        let path = try #require(request.localPath)
        try bytes.write(to: URL(fileURLWithPath: path))
        return FileResult(ok: true, bytes: UInt64(bytes.count), resumedFrom: nil)
    }
    alpha.files.continueResumable()
    await alpha.files.waitForWorkForTest()
    let completed = try #require(alpha.files.task)
    #expect(completed.id == interrupted.id)
    #expect(completed.summary == interrupted.summary)
    #expect(completed.state == .finished)
    #expect(completed.localDestinationURL?.path == target.path)
    #expect(try Data(contentsOf: target) == bytes)
    #expect(transport.uploads.map(\.path) == ["/srv/" + name, "/srv/" + name])
    #expect(transport.uploads.allSatisfy { $0.operation == .download && $0.localPath == target.path })
}

@Test @MainActor func dualDirectoriesWithSameNamedChildUseDistinctTransferIDs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dirA = root.appendingPathComponent("dirA")
    let dirB = root.appendingPathComponent("dirB")
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("a".utf8).write(to: dirA.appendingPathComponent("config.json"))
    try Data("b".utf8).write(to: dirB.appendingPathComponent("config.json"))

    let transport = FakeDirTransport()
    let files = TerminalFiles()
    files.bind(transport)

    let entries = [
        FileEntry(name: "dirA", kind: .directory, size: nil, modifiedUnix: nil),
        FileEntry(name: "dirB", kind: .directory, size: nil, modifiedUnix: nil),
    ]
    files.transfer(FileTransferPlan(direction: .local, source: root.path, destination: "/remote", entries: entries, replacing: []), host: "lab")
    await files.waitForWorkForTest()

    let task = try #require(files.task)
    #expect(task.files.count == 2, "目录项不应保留永久 .waiting 占位记录")
    #expect(task.files.allSatisfy { $0.state == .done })
    #expect(task.state == .finished)
    #expect(transport.uploads.count == 2)
    let ids = Set(transport.uploads.compactMap(\.transferId))
    #expect(ids.count == 2, "同批双目录同名子文件不得碰撞复用 transfer_id")
}

@Test @MainActor func directoryPlanFailureMarksTaskAndFilesFailed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let missingDir = root.appendingPathComponent("missing")
    defer { try? FileManager.default.removeItem(at: root) }

    let transport = FakeDirTransport()
    let files = TerminalFiles()
    files.bind(transport)

    let entries = [FileEntry(name: missingDir.lastPathComponent, kind: .directory, size: nil, modifiedUnix: nil)]
    files.transfer(FileTransferPlan(direction: .local, source: root.path, destination: "/remote", entries: entries, replacing: []), host: "lab")
    await files.waitForWorkForTest()

    #expect(files.failed, "directoryPlan 失败后 failed 必须为 true")
    #expect(files.task?.state == .failed, "directoryPlan 失败后 task.state 不得为 .finished")
}

@Test @MainActor func mkdirFailureMarksTaskAndFilesFailed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let dir = root.appendingPathComponent("emptyDir")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let transport = FakeDirTransport()
    transport.runHandler = { request in
        if request.operation == .mkdir {
            throw DaemonError(message: "permission denied", status: 403, kind: .response)
        }
        return FileResult(ok: true, bytes: 0, resumedFrom: nil)
    }
    let files = TerminalFiles()
    files.bind(transport)

    let entries = [FileEntry(name: "emptyDir", kind: .directory, size: nil, modifiedUnix: nil)]
    files.transfer(FileTransferPlan(direction: .local, source: root.path, destination: "/remote", entries: entries, replacing: []), host: "lab")
    await files.waitForWorkForTest()

    #expect(files.failed, "mkdir 失败后 failed 必须为 true")
    #expect(files.task?.state == .failed, "mkdir 失败后 task.state 不得为 .finished")
}

@Test @MainActor func managedBatchRefreshPreservesTheBrowsersNewNavigationAndDraft() async throws {
    let browser = FileBrowser(path: "/old")
    browser.load("/old") { _ in FileListing(path: "/old", entries: []) }
    while browser.loading { await Task.yield() }
    #expect(browser.isSettled(at: "/old"))
    browser.draft = "/new"
    #expect(!browser.isSettled(at: "/old"))
    browser.load("/new") { _ in
        try await Task.sleep(for: .milliseconds(100))
        return FileListing(path: "/new", entries: [])
    }
    #expect(!browser.isSettled(at: "/old"))
    while browser.loading { await Task.yield() }
    #expect(!browser.isSettled(at: "/old"))
    #expect(browser.isSettled(at: "/new"))
}
