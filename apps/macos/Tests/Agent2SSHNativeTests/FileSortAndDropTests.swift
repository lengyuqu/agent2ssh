import Foundation
import Testing
@testable import Agent2SSHNative

private func entry(_ name: String, kind: FileEntry.Kind = .regular,
                   size: UInt64? = nil, modified: Double? = nil) -> FileEntry {
    FileEntry(name: name, kind: kind, size: size, modifiedUnix: modified)
}

private final class M02Transport: TerminalFileTransport, @unchecked Sendable {
    let revision: UUID
    let terminal: UUID
    let capabilities: Set<String> = ["sftp.terminal", "sftp.terminal.resume"]
    var supportsPreview: Bool { false }
    var supportsResume: Bool { true }
    var listHandler: (String) async throws -> FileListing = { FileListing(path: $0, entries: []) }
    private let lock = NSLock()
    private var recorded: [FileRequest] = []
    var requests: [FileRequest] { lock.withLock { recorded } }

    init(revision: UUID = UUID(), terminal: UUID = UUID()) {
        self.revision = revision
        self.terminal = terminal
    }

    func list(_ path: String) async throws -> FileListing { try await listHandler(path) }
    func run(_ request: FileRequest) async throws -> FileResult {
        lock.withLock { recorded.append(request) }
        return FileResult(ok: true, bytes: 0, resumedFrom: nil)
    }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult {
        try Daemon.decode(FileReadResult.self,
                          from: Data(#"{"ok":true,"size":0,"truncated":false,"binary":false,"content":""}"#.utf8))
    }
    func progress(_ id: UUID) async throws -> FileProgress {
        FileProgress(bytes: 0, total: nil, resumedFrom: nil)
    }
    func cancel(_ id: UUID) async throws {}
}

@MainActor private func settle(_ browser: FileBrowser) async throws {
    // The listing task and the rest of this suite share the main actor.
    // Don't attempt the drag while either browser is still at its initial path.
    let deadline = ContinuousClock.now + .seconds(15)
    while browser.loading && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(!browser.loading, "The pending directory listing did not complete")
}

@Suite @MainActor struct FileSortAndDropTests {
    // Finder's ordering of these names differs between English and Chinese systems.
    private static let directoryNames = ["甲 目录", "乙 目录"].sorted {
        $0.localizedStandardCompare($1) == .orderedAscending
    }

    private static let sample = [
        entry("f10.txt", size: 100, modified: 300),
        entry("f2.txt", size: 20, modified: 100),
        entry("乙 目录", kind: .directory, size: nil, modified: nil),
        entry("甲 目录", kind: .directory, size: nil, modified: nil),
        entry("no-size", size: nil, modified: 200),
        entry("no-time", size: 30, modified: nil),
        entry("same-a", size: 20, modified: 100),
        entry("same-b", size: 20, modified: 100),
    ]

    @Test func defaultSortGroupsDirectoriesFirstAndUsesNaturalNameOrder() {
        let names = FileEntrySort.sorted(Self.sample, by: .default).map(\.name)
        #expect(names == Self.directoryNames + ["f2.txt", "f10.txt", "no-size", "no-time", "same-a", "same-b"])
    }

    @Test func nameSortTogglesDirectionWhileDirectoriesStayAhead() {
        let asc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .name, direction: .ascending)).map(\.name)
        let desc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .name, direction: .descending)).map(\.name)
        #expect(Array(asc.prefix(2)) == Self.directoryNames)
        #expect(Array(desc.prefix(2)) == Array(Self.directoryNames.reversed()))
        #expect(Array(asc.dropFirst(2)) == Array(desc.dropFirst(2).reversed()))
        #expect(FileSort.default.toggling(.name) == FileSort(key: .name, direction: .descending))
        #expect(FileSort.default.toggling(.size) == FileSort(key: .size, direction: .ascending))
    }

    @Test func sizeSortKeepsMissingValuesLastAndTiesStable() {
        let asc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .size, direction: .ascending)).map(\.name)
        let desc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .size, direction: .descending)).map(\.name)
        #expect(asc == Self.directoryNames + ["f2.txt", "same-a", "same-b", "no-time", "f10.txt", "no-size"])
        #expect(desc == Self.directoryNames + ["f10.txt", "no-time", "f2.txt", "same-a", "same-b", "no-size"])
    }

    @Test func modifiedSortKeepsMissingValuesLastAndTiesStable() {
        let asc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .modified, direction: .ascending)).map(\.name)
        let desc = FileEntrySort.sorted(Self.sample, by: FileSort(key: .modified, direction: .descending)).map(\.name)
        #expect(asc == Self.directoryNames + ["f2.txt", "same-a", "same-b", "no-size", "f10.txt", "no-time"])
        #expect(desc == Self.directoryNames + ["f10.txt", "no-size", "f2.txt", "same-a", "same-b", "no-time"])
    }

    @Test func selectionFilterRefreshAndDirectoryChangeFollowFileIdentity() async throws {
        let browser = FileBrowser(path: "/a")
        browser.load("/a") { _ in FileListing(path: "/a", entries: Self.sample) }
        try await settle(browser)
        browser.selection = Set([entry("same-b").id, entry("f10.txt").id])

        browser.sort = FileSort(key: .size, direction: .descending)
        #expect(Set(browser.selected.map(\.name)) == ["same-b", "f10.txt"])

        browser.filter = "same"
        #expect(browser.visible.map(\.name) == ["same-a", "same-b"])
        #expect(Set(browser.selected.map(\.name)) == ["same-b"])
        browser.filter = ""

        // A refresh of the same directory keeps selection by identity.
        browser.load("/a") { _ in FileListing(path: "/a", entries: Self.sample.reversed()) }
        try await settle(browser)
        #expect(Set(browser.selected.map(\.name)) == ["same-b", "f10.txt"])

        // Entering another directory clears the stale selection.
        browser.load("/b") { _ in FileListing(path: "/b", entries: [entry("other.txt", size: 1)]) }
        try await settle(browser)
        #expect(browser.selection.isEmpty)
        #expect(browser.isSettled(at: "/b"))
    }

    @Test func largeDirectoryIsSortedOncePerListingAndSortChange() async throws {
        let browser = FileBrowser(path: "/big")
        let entries = (0..<400).map { entry(String(format: "file-%03d", $0), size: UInt64(400 - $0)) }
        browser.load("/big") { _ in FileListing(path: "/big", entries: entries) }
        try await settle(browser)
        let afterLoad = browser.sortComputations
        #expect(afterLoad >= 1)
        for _ in 0..<20 {
            _ = browser.visible
            _ = browser.selected
        }
        #expect(browser.sortComputations == afterLoad)
        browser.sort = FileSort(key: .size, direction: .descending)
        #expect(browser.sortComputations == afterLoad + 1)
        _ = browser.visible
        #expect(browser.sortComputations == afterLoad + 1)
    }

    @Test func dragPayloadCarriesOnlyExplicitEntriesAndRoundTrips() throws {
        let transport = M02Transport()
        let files = TerminalFiles()
        files.bind(transport)
        let payload = try #require(files.dragPayload(.local, entries: [entry("a.txt")], host: "poc"))
        #expect(payload.paneID == files.paneID)
        #expect(payload.sessionID == transport.terminal)
        #expect(payload.revision == transport.revision)
        #expect(payload.side == .local)
        #expect(payload.names == ["a.txt"])
        let encoded = try #require(payload.encode())
        let decoded = try #require(FileDragPayload.decode(encoded))
        #expect(decoded.destination == files.remote.path)
        #expect(decoded.names == ["a.txt"])
        #expect(decoded.paneID == payload.paneID)
        #expect(FileDragPayload.decode(Data("not-a-payload".utf8)) == nil)
    }

    private func context(_ payload: FileDragPayload, files: TerminalFiles,
                         targetSide: FileSide,
                         currentDirectory: String = "/dest",
                         sourceDirectory: String = "/src",
                         sourceEntries: [FileEntry] = [entry("a.txt", size: 5)]) -> FileDropEvaluator.Context {
        FileDropEvaluator.Context(
            payload: payload, targetPaneID: files.paneID,
            targetSessionID: files.sessionID ?? UUID(), targetRevision: files.revision ?? UUID(),
            targetSide: targetSide,
            currentTargetDirectory: currentDirectory, sourceDirectory: sourceDirectory,
            sourceEntries: sourceEntries, sourceSettled: true, targetSettled: true,
            connected: true, running: false)
    }

    @Test func dropRejectsSameSideStalePaneConnectionDirectoryAndBadItems() throws {
        let transport = M02Transport()
        let files = TerminalFiles()
        files.bind(transport)
        let payload = try #require(files.dragPayload(.local, entries: [entry("a.txt")], host: "poc"))

        func reason(_ context: FileDropEvaluator.Context) -> String? {
            if case .rejected(let message) = FileDropEvaluator.evaluate(context) { return message }
            return nil
        }
        #expect(reason(context(payload, files: files, targetSide: .local)) != nil)
        #expect(reason(context(payload, files: files, targetSide: .remote,
                               sourceDirectory: "/changed")) != nil)
        #expect(reason(context(payload, files: files, targetSide: .remote,
                               currentDirectory: "/after")) != nil)

        let otherPane = FileDragPayload(paneID: UUID(), sessionID: transport.terminal,
            revision: transport.revision, side: .local, directory: "/src", destination: "/dest", names: ["a.txt"], host: "poc")
        #expect(reason(context(otherPane, files: files, targetSide: .remote)) != nil)

        let newConnection = FileDragPayload(paneID: files.paneID, sessionID: UUID(),
            revision: UUID(), side: .local, directory: "/src", destination: "/dest", names: ["a.txt"], host: "poc")
        #expect(reason(context(newConnection, files: files, targetSide: .remote)) != nil)

        let symlink = FileDragPayload(paneID: files.paneID, sessionID: transport.terminal,
            revision: transport.revision, side: .local, directory: "/src", destination: "/dest",
            names: ["link"], host: "poc")
        #expect(reason(context(symlink, files: files, targetSide: .remote,
                               sourceEntries: [entry("link", kind: .symlink)])) != nil)

        let missing = FileDragPayload(paneID: files.paneID, sessionID: transport.terminal,
            revision: transport.revision, side: .local, directory: "/src", destination: "/dest",
            names: ["gone.txt"], host: "poc")
        #expect(reason(context(missing, files: files, targetSide: .remote)) != nil)

        var busy = context(payload, files: files, targetSide: .remote)
        busy.running = true
        #expect(reason(busy) != nil)
        files.disconnect()
        var stale = context(payload, files: files, targetSide: .remote)
        stale.targetSessionID = transport.terminal
        stale.targetRevision = transport.revision
        #expect(reason(stale) != nil)
    }

    @Test func dragFreezesBothPathsBeforeAsyncProviderDelivery() async throws {
        let files = TerminalFiles()
        let transport = M02Transport()
        files.bind(transport)
        for side in [FileSide.local, .remote] {
            let source = files.browser(side), target = files.browser(side.other)
            source.load("/src") { FileListing(path: $0, entries: [entry("same.txt", size: 10)]) }
            target.load("/dst") { FileListing(path: $0, entries: [entry("same.txt", size: 20)]) }
            try await settle(source)
            try await settle(target)
            let payload = try #require(files.dragPayload(side, entries: source.entries, host: "poc"))
            let plan = try files.planDrop(payload, targetSide: side.other)
            #expect(plan.direction == side)
            #expect(plan.source == "/src" && plan.destination == "/dst")
            #expect(plan.entries.first?.size == 10 && plan.replacing.count == 1)
            target.load("/other") { FileListing(path: $0, entries: []) }
            try await settle(target)
            #expect(throws: DaemonError.self) {
                try files.planDrop(payload, targetSide: side.other)
            }
        }
        #expect(transport.requests.isEmpty)
    }

    @Test func droppedSelectionUsesExistingPlanAndCancelWritesNothing() async throws {
        let transport = M02Transport()
        let files = TerminalFiles()
        files.bind(transport)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let src = root.appendingPathComponent("src")
        let dst = root.appendingPathComponent("dst")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["中文 文件.txt", "zero.txt", "same.txt", "重名 目录"] {
            if name == "重名 目录" {
                try FileManager.default.createDirectory(at: src.appendingPathComponent(name),
                                                        withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: dst.appendingPathComponent(name),
                                                        withIntermediateDirectories: false)
            } else {
                let data = name == "zero.txt" ? Data() : Data("payload-\(name)".utf8)
                try data.write(to: src.appendingPathComponent(name))
                if name == "same.txt" {
                    try Data("original".utf8).write(to: dst.appendingPathComponent(name))
                }
            }
        }
        transport.listHandler = { path in
            if path == src.path {
                return try FileListing(path: path, entries: LocalFiles.list(path).entries)
            }
            if path == dst.path {
                return try FileListing(path: path, entries: LocalFiles.list(path).entries)
            }
            return FileListing(path: path, entries: [])
        }
        files.local.load(src.path) { try await transport.list($0) }
        files.remote.load(dst.path) { try await transport.list($0) }
        try await settle(files.local)
        try await settle(files.remote)
        // A stale payload from a previous directory is refused without dispatch.
        let stale = FileDragPayload(paneID: files.paneID, sessionID: transport.terminal,
            revision: transport.revision, side: .local, directory: "/old-directory", destination: dst.path,
            names: ["same.txt"], host: "poc")
        #expect(throws: DaemonError.self) {
            try files.planDrop(stale, targetSide: .remote)
        }
        #expect(transport.requests.isEmpty)

        // Multi-selection from the live listing produces one plan through the
        // existing conflict semantics; cancelling the confirmation writes zero.
        files.local.selection = Set(files.local.entries.map(\.id))
        let live = try #require(files.dragPayload(.local, entries: files.local.selected, host: "poc"))
        #expect(throws: DaemonError.self) {
            try files.planDrop(live, targetSide: .remote)
        }
        // Directory name collision is refused by the existing plan gate.
        #expect(transport.requests.isEmpty)

        files.local.selection = Set([entry("same.txt").id, entry("zero.txt").id])
        let regular = try #require(files.dragPayload(.local, entries: files.local.selected, host: "poc"))
        let plan = try files.planDrop(regular, targetSide: .remote)
        #expect(plan.entries.map(\.name).sorted() == ["same.txt", "zero.txt"])
        #expect(plan.replacing == Set([entry("same.txt").id]))
        #expect(transport.requests.isEmpty, "覆盖确认前与取消后都必须零写入")
    }
}
