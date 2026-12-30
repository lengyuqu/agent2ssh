import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct L2LocalFilesTests {
    private func directory() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/a2s-local-files-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    private func wait(_ files: TerminalFiles) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        while (files.local.loading || files.preview.loading) && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!files.local.loading && !files.preview.loading)
    }

    @Test func zeroHostsOpensLocalOnlyAndRetainedActionRechecksServiceAndPane() throws {
        let workspace = Workspace()
        workspace.seedForTest(online: false)
        let pane = try #require(workspace.tabs.openLocal())
        let panel = TerminalFilePanelAction(workspace: workspace, layout: testLayoutPreferences())
        #expect(workspace.hosts.isEmpty && !workspace.supportsTerminalFiles)
        #expect(panel.localBrowser && panel.canToggle && !panel.isOpen)
        #expect(pane.files.local.path == (ProcessInfo.processInfo.environment["HOME"]
                                         ?? FileManager.default.homeDirectoryForCurrentUser.path))
        panel.toggle()
        #expect(panel.isOpen && !pane.canUseFiles && !pane.files.connected)
        workspace.tabs.insert(Agent2SSHNative.Host(name: "local", host: "192.0.2.10"))
        #expect(!panel.localBrowser && !panel.canToggle && !panel.isOpen)
        workspace.tabs.activate(pane)
        panel.toggle()
        #expect(!panel.isOpen)
        let owner = RemoteWorkflowStore()
        workspace.seedRegisteredPresentationForTest(alias: "other", workflow: owner,
                                                     settingsAllowed: true, trustedTransport: true)
        #expect(!panel.localBrowser && !panel.canToggle)
    }

    @Test func directoryHintIsExplicitAndRejectsStaleForeignMissingAndUnreadablePaths() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("临时 目录", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let files = TerminalFiles()
        files.locateLocalDirectory(root, current: root)
        try await wait(files)
        try #require(files.local.isSettled(at: root.path))
        files.local.selection = Set(files.local.entries.map(\.id))
        let selection = files.local.selection
        files.locateLocalDirectory(nil, current: nil)
        files.locateLocalDirectory(child, current: root)
        let foreign = try #require(URL(string: "file://other.invalid/tmp"))
        files.locateLocalDirectory(foreign, current: foreign)
        #expect(!files.local.loading && files.status != nil)
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        files.locateLocalDirectory(missing, current: missing)
        try await wait(files)
        #expect(files.local.error != nil && files.local.path == root.path && files.local.selection == selection)
        #expect(files.local.draft == root.path && files.local.history.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: child.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path) }
        files.locateLocalDirectory(child, current: child)
        try await wait(files)
        #expect(files.local.error != nil && files.local.path == root.path && files.local.selection == selection)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: child.path)
        files.locateLocalDirectory(child, current: child)
        try await wait(files)
        #expect(files.local.isSettled(at: child.path) && files.local.entries.isEmpty)
        #expect(files.local.history == [root.path] && files.local.selection.isEmpty)
        files.goBack(.local)
        try await wait(files)
        #expect(files.local.isSettled(at: root.path) && files.local.forwardHistory == [child.path])
    }

    @Test func navigationPreservesDraftAndSelectionPerPaneAndReopenGetsFreshState() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let tabs = TerminalTabs()
        let first = try #require(tabs.openLocal())
        let second = try #require(tabs.openLocal(split: .right))
        let files = first.files
        files.navigate(.local, child.path)
        files.navigate(.local, root.path)
        files.local.draft = "/unfinished path"
        second.files.navigate(.local, child.path)
        try await wait(files)
        try await wait(second.files)
        #expect(files.local.path == root.path && !files.local.settled && files.local.history.isEmpty)
        files.local.returnToListedDirectory()
        files.local.selection = Set(files.local.entries.map(\.id))
        tabs.activate(first)
        files.loadLocalInitial()
        tabs.activate(second)
        #expect(second.files.local.isSettled(at: child.path) && second.files.local.selection.isEmpty)
        tabs.activate(first)
        #expect(files.local.selected.map(\.name) == ["child"])
        files.local.draft = child.appendingPathComponent("absent").path
        files.submitPath(.local)
        try await wait(files)
        #expect(!files.local.settled && files.local.error != nil && files.local.path == root.path)
        first.close()
        let replacement = try #require(tabs.openLocal(reopening: first))
        #expect(replacement.files !== files && !replacement.files.local.hasListing)
    }

    @Test func visibleFolderCoalescesCreatesRewritesAndDeletesWithoutLosingUserState() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = TerminalFiles()
        files.loadLocalInitial(root)
        try await wait(files)
        try #require(files.local.isSettled(at: root.path))
        let watch = Task { await LocalDirectoryObservation.watch(files, path: root.path) }
        defer { watch.cancel() }
        func until(_ step: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while !condition() {
                guard ContinuousClock.now < deadline else {
                    throw DaemonError(message: "No \(step) update after \(files.local.sortComputations) reads")
                }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        files.local.filter = "artifact"
        let url = root.appendingPathComponent("artifact.txt")
        try Data([1]).write(to: url)
        try await until("creation") { files.local.visible.first?.size == 1 && !files.local.loading }
        let id = try #require(files.local.visible.first?.id)
        files.local.selection = [id]
        try Data([2, 3, 4, 5]).write(to: url)
        try await until("rewrite") { files.local.visible.first?.size == 4 && !files.local.loading }
        #expect(files.local.selection == [id] && files.local.filter == "artifact")
        try FileManager.default.removeItem(at: url)
        try await until("deletion") { files.local.visible.isEmpty && !files.local.loading }
        #expect(files.local.selection.isEmpty)
    }

    @Test func localPreviewAndEditorReadWriteWithoutAnAttachment() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = root.appendingPathComponent("文 件.txt")
        try Data("原文".utf8).write(to: text)
        try Data().write(to: root.appendingPathComponent(".hidden"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: text)
        let workspace = Workspace()
        let sibling = workspace.tabs.insert(Agent2SSHNative.Host(name: "local", host: "192.0.2.11"))
        let transport = SiblingTransport()
        sibling.files.bind(transport)
        let pane = try #require(workspace.tabs.openLocal())
        let files = pane.files
        files.navigate(.local, root.path)
        try await wait(files)
        #expect(files.local.visible.count == 2 && files.local.entries.count == 3)
        #expect(files.local.entries.first { $0.name == "alias" }?.kind == .symlink)
        files.local.showHidden = true
        #expect(files.local.visible.count == 3)
        files.local.filter = "文 件"
        let entry = try #require(files.local.visible.first)
        let preview = try #require(files.previewFile(.local, entry: entry))
        try await wait(files)
        #expect(preview.terminal == nil && files.preview.content == .text("原文"))
        files.preview.close()
        let model = try #require(workspace.remoteEditors.openLocalEditor(session: pane, directory: root.path, entry: entry))
        await model.waitForLoadForTest()
        model.updateText("修改")
        #expect(!model.requestClose())
        model.cancelClose()
        #expect(model.isDirty && model.text == "修改")
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        try await wait(files)
        #expect(try Data(contentsOf: text) == Data("修改".utf8))
        #expect(files.sessionID == nil && !files.remote.hasListing && !files.remote.loading)
        #expect(await transport.calls == 0)
        #expect(sibling.files.connected && !sibling.files.remote.hasListing)
    }
}

private actor SiblingTransport: TerminalFileTransport {
    let revision = UUID()
    let terminal = UUID()
    let capabilities: Set<String> = ["sftp.terminal"]
    let supportsPreview = true
    let supportsResume = false
    private(set) var calls = 0

    func list(_ path: String) async throws -> FileListing { calls += 1; throw POSIXError(.ENOSYS) }
    func run(_ request: FileRequest) async throws -> FileResult { calls += 1; throw POSIXError(.ENOSYS) }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { calls += 1; throw POSIXError(.ENOSYS) }
    func progress(_ id: UUID) async throws -> FileProgress { calls += 1; throw POSIXError(.ENOSYS) }
    func cancel(_ id: UUID) async throws { calls += 1 }
}
