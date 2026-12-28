import Foundation
import Testing
@testable import Agent2SSHNative

@Test @MainActor func m07501HistoryMovesOnlyAfterASuccessfulDirectoryChange() async throws {
    let browser = FileBrowser(path: ".")
    let a = "/home/a", b = "/home/b", c = "/home/c", d = "/home/d"
    browser.load(".", navigation: .refresh) { _ in FileListing(path: a, entries: []) }
    try await m07501Wait { !browser.loading }
    #expect(browser.isSettled(at: a))
    #expect(browser.history.isEmpty && browser.forwardHistory.isEmpty)

    // Stepping past either end doesn't even send a read.
    browser.load(a, navigation: .back) { _ in
        Issue.record("Back at the beginning must not list")
        return FileListing(path: a, entries: [])
    }
    browser.load(a, navigation: .forward) { _ in
        Issue.record("Forward at the end must not list")
        return FileListing(path: a, entries: [])
    }
    #expect(!browser.loading)

    browser.load(b, navigation: .visit, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    browser.load(c, navigation: .visit, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.history == [a, b])

    browser.load(b, back: true, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    browser.load(a, navigation: .back, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.isSettled(at: a))
    #expect(browser.history.isEmpty && browser.forwardHistory == [c, b])

    browser.load(b, navigation: .forward) { _ in throw POSIXError(.ENOENT) }
    try await m07501Wait { !browser.loading }
    #expect(browser.error != nil)
    #expect(browser.path == a && browser.history.isEmpty && browser.forwardHistory == [c, b])
    browser.load(b, navigation: .forward) { _ in FileListing(path: d, entries: []) }
    try await m07501Wait { !browser.loading }
    #expect(browser.failure != nil)
    #expect(browser.path == a && browser.history.isEmpty && browser.forwardHistory == [c, b])

    browser.load(b, navigation: .forward, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.isSettled(at: b))
    #expect(browser.history == [a] && browser.forwardHistory == [c])
    browser.load(b, navigation: .refresh, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    browser.load("/home/alias", navigation: .visit) { _ in FileListing(path: b, entries: []) }
    try await m07501Wait { !browser.loading }
    #expect(browser.history == [a] && browser.forwardHistory == [c])

    browser.load(d, navigation: .visit, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.isSettled(at: d))
    #expect(browser.history == [a, b] && browser.forwardHistory.isEmpty)
}

@Test @MainActor func m07501PathDraftAndAncestorsUseExactUTF8Bytes() async throws {
    let first = "/目录/\u{301}prefix/%25 e\u{301} "
    let second = "/目录/\u{301}prefix/%25 é "
    let draft = "/ 假目录 % # "
    let child = FileEntry(name: ".选中 e\u{301}", kind: .regular, size: 1, modifiedUnix: nil)
    let browser = FileBrowser(path: "/")
    browser.load("/", navigation: .refresh, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.directoryAncestors.isEmpty)
    browser.load(first, navigation: .visit) { request in
        #expect(request.utf8.elementsEqual(first.utf8))
        return FileListing(path: request, entries: [child])
    }
    try await m07501Wait { !browser.loading }
    #expect(browser.directoryAncestors.map { Data($0.utf8) } == ["/", "/目录", "/目录/\u{301}prefix"].map { Data($0.utf8) })
    #expect(browser.loadedAbsolutePath.map { Data($0.utf8) } == Data(first.utf8))

    browser.showHidden = true
    browser.filter = "选中"
    browser.selection = [child.id]
    browser.draft = draft
    browser.load(first, navigation: .refresh) { path in FileListing(path: path, entries: [child]) }
    try await m07501Wait { !browser.loading }
    #expect(browser.draft.utf8.elementsEqual(draft.utf8))
    #expect(browser.loadedAbsolutePath.map { Data($0.utf8) } == Data(first.utf8))
    #expect(browser.showHidden && browser.filter == "选中" && browser.selected.map(\.id) == [child.id])
    #expect(browser.history == ["/"] && !browser.settled)
    browser.returnToListedDirectory()
    #expect(browser.isSettled(at: first))

    browser.draft = second
    #expect(browser.hasPathDraft && !browser.settled)
    browser.load(second, navigation: .visit, using: m07501Listing)
    try await m07501Wait { !browser.loading }
    #expect(browser.isSettled(at: second) && !browser.isSettled(at: first))
    #expect(browser.history.map { Data($0.utf8) } == ["/", first].map { Data($0.utf8) })
    #expect(browser.selection.isEmpty)

    browser.load(second, navigation: .refresh) { _ in FileListing(path: first, entries: [child]) }
    try await m07501Wait { !browser.loading }
    #expect(browser.failure != nil && !browser.settled)
    #expect(browser.path.utf8.elementsEqual(second.utf8) && browser.entries.isEmpty)
}

@Test @MainActor func m07501EditsAndHistorySurviveOverlappingResponsesAndFailures() async throws {
    let browser = FileBrowser(path: "/loaded")
    let gate = M07501PendingListings()
    defer { gate.cancelAll() }
    browser.load("/loaded", navigation: .refresh, using: m07501Listing)
    try await m07501Wait { !browser.loading }

    browser.draft = "/earlier"
    browser.load(browser.draft, navigation: .visit, using: gate.list)
    try await m07501Wait { gate.hasRequest("/earlier") }
    browser.draft = "/later"
    browser.load(browser.draft, navigation: .visit, using: gate.list)
    try await m07501Wait { gate.hasRequest("/later") }
    browser.draft = "/unsubmitted"
    browser.load("/loaded", navigation: .refresh) { path in
        Issue.record("Refresh must not interrupt a pending navigation")
        return FileListing(path: path, entries: [])
    }
    try gate.finish("/later")
    try await m07501Wait { !browser.loading }
    try gate.finish("/earlier")
    try await m07501Wait { gate.returned.contains("/earlier") }
    #expect(browser.path == "/later" && browser.draft == "/unsubmitted")
    #expect(browser.history == ["/loaded"] && browser.forwardHistory.isEmpty)
    #expect(browser.error == nil && !browser.settled)

    browser.load(browser.draft, navigation: .visit, using: gate.list)
    try await m07501Wait { gate.hasRequest("/unsubmitted") }
    browser.draft = "/more edits"
    try gate.finish("/unsubmitted", error: POSIXError(.ENOENT))
    try await m07501Wait { !browser.loading }
    #expect(browser.error != nil && browser.draft == "/more edits")
    #expect(browser.path == "/later" && browser.history == ["/loaded"])
    browser.returnToListedDirectory()
    #expect(browser.isSettled(at: "/later") && browser.error == nil)

    browser.draft = "/abandoned"
    browser.load(browser.draft, navigation: .visit, using: gate.list)
    try await m07501Wait { gate.hasRequest("/abandoned") }
    browser.returnToListedDirectory()
    #expect(browser.isSettled(at: "/later"))
    try gate.finish("/abandoned", error: POSIXError(.ENOENT))
    try await m07501Wait { gate.returned.contains("/abandoned") }
    #expect(browser.isSettled(at: "/later") && browser.error == nil)
    #expect(browser.history == ["/loaded"] && browser.forwardHistory.isEmpty)
}

@Test @MainActor func m07501OperationCompletionRespectsNavigationOnBothTerminalSides() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = M07501PendingListings()
    defer { gate.cancelAll() }
    let files = TerminalFiles()
    files.bind(M07501FileTransport(gate: gate))
    files.navigate(.local, root.path)
    try await m07501Wait { files.local.settled }
    let localPath = files.local.path
    files.navigate(.remote, "/remote")
    try await m07501Wait { gate.hasRequest("/remote") }
    try gate.finish("/remote")
    try await m07501Wait { files.remote.settled }

    files.local.draft = "/local draft"
    files.change(.remote, FileRequest(operation: .mkdir, path: "/remote/mutation"), label: "test")
    try await m07501Wait { gate.hasRequest("/remote/mutation") }
    files.remote.draft = "/next"
    files.submitPath(.remote)
    try await m07501Wait { gate.hasRequest("/next") }
    files.remote.draft = "/remote draft"
    try gate.finish("/remote/mutation")
    await files.waitForWorkForTest()
    try await m07501Wait { !files.local.loading }
    #expect(files.local.path == localPath && files.local.draft == "/local draft")
    #expect(files.local.history.isEmpty && files.local.forwardHistory.isEmpty)
    #expect(files.remote.loading && !gate.hasRequest("/remote"))
    try gate.finish("/next")
    try await m07501Wait { !files.remote.loading }
    #expect(files.remote.path == "/next" && files.remote.draft == "/remote draft")
    #expect(files.remote.history == ["/remote"] && !files.remote.settled)

    files.remote.draft = "/next\u{0}/tail"
    files.submitPath(.remote)
    try await m07501Wait { !files.remote.loading }
    #expect(files.remote.failure?.code == "invalid_directory_path")
    #expect(files.remote.path == "/next" && !files.remote.settled)
}

@MainActor private func m07501Listing(_ path: String) -> FileListing {
    FileListing(path: path, entries: [])
}

@MainActor private func m07501Wait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(condition())
}

@MainActor private final class M07501PendingListings {
    private var requests: [String: CheckedContinuation<FileListing, any Error>] = [:]
    private(set) var returned: Set<String> = []

    func list(_ path: String) async throws -> FileListing {
        defer { returned.insert(path) }
        return try await withCheckedThrowingContinuation { requests[path] = $0 }
    }

    func hasRequest(_ path: String) -> Bool { requests[path] != nil }

    func finish(_ path: String, error: (any Error)? = nil) throws {
        let pending = requests.removeValue(forKey: path)
        let request = try #require(pending)
        if let error { request.resume(throwing: error) }
        else { request.resume(returning: m07501Listing(path)) }
    }

    func cancelAll() {
        for request in requests.values { request.resume(throwing: CancellationError()) }
        requests.removeAll()
    }
}

private struct M07501FileTransport: TerminalFileTransport {
    let gate: M07501PendingListings
    let revision = UUID()
    let terminal = UUID()
    let capabilities: Set<String> = ["sftp.terminal"]
    var supportsPreview: Bool { false }
    var supportsResume: Bool { false }

    func list(_ path: String) async throws -> FileListing { try await gate.list(path) }
    func run(_ request: FileRequest) async throws -> FileResult {
        _ = try await gate.list(request.path)
        return FileResult(ok: true, bytes: nil, resumedFrom: nil)
    }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { throw POSIXError(.ENOSYS) }
    func progress(_ id: UUID) async throws -> FileProgress { throw POSIXError(.ENOSYS) }
    func cancel(_ id: UUID) async throws {}
}
