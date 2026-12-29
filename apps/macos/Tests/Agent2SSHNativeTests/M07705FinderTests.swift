import AppKit
import Testing
@testable import Agent2SSHNative

@MainActor
struct M07705FinderTests {
    @Test func eachLocalPaneRevealsOnlyItsOwnVisibleSelection() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let leftDirectory = root.appending(path: "left", directoryHint: .isDirectory)
        let rightDirectory = root.appending(path: "right", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: leftDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: rightDirectory, withIntermediateDirectories: false)
        let leftFile = try createFile("report.txt", in: leftDirectory)
        let rightFile = try createFile("report.txt", in: rightDirectory)
        let folder = leftDirectory.appending(path: "folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        let workspace = Workspace()
        let left = IndependentFilePaneModel(workspace: workspace, localPath: leftDirectory.path)
        let right = IndependentFilePaneModel(workspace: workspace, localPath: rightDirectory.path)
        left.synchronize()
        right.synchronize()
        try await independentFilesUntil { left.currentLocation != nil && right.currentLocation != nil }
        #expect(selection(in: left) == nil)

        left.browser.selection = Set(left.visibleEntries.map(\.id))
        right.browser.selection = Set(right.visibleEntries.map(\.id))
        let leftSelection = try #require(selection(in: left))
        let rightSelection = try #require(selection(in: right))
        var revealed: [[URL]] = []
        #expect(leftSelection.reveal(in: left) { revealed.append($0) } == .requested(2))
        #expect(rightSelection.reveal(in: right) { revealed.append($0) } == .requested(1))
        #expect(leftSelection.reveal(in: right) { revealed.append($0) } == nil)
        #expect(revealed.map { Set($0.map { $0.resolvingSymlinksInPath().path }) } == [
            Set([leftFile, folder].map { $0.resolvingSymlinksInPath().path }),
            Set([rightFile.resolvingSymlinksInPath().path])
        ])

        let table = IndependentFileTable(model: left, other: right, drag: IndependentFileDragSession(),
                                         id: "independent-files-left", entries: left.visibleEntries,
                                         selection: left.browser.selection, location: left.currentLocation)
        let coordinator = table.makeCoordinator()
        let clicked = try #require(left.visibleEntries.firstIndex { $0.name == "report.txt" })
        let single = try finderMenuSelection(coordinator, row: clicked, selected: [])
        let multiple = try finderMenuSelection(coordinator, row: clicked, selected: IndexSet(left.visibleEntries.indices))
        #expect(single.reveal(in: left) { revealed.append($0) } == .requested(1))
        #expect(revealed.last?.map { $0.resolvingSymlinksInPath().path } == [leftFile.resolvingSymlinksInPath().path])
        #expect(multiple.reveal(in: left) { revealed.append($0) } == .requested(2))
        #expect(left.browser.selection.count == 2 && right.browser.selection.count == 1)
    }

    @Test func deletedOrHiddenItemsProduceFeedbackWithoutCallingFinder() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = try createFile("removed.txt", in: root)
        _ = try createFile("kept.txt", in: root)
        let pane = IndependentFilePaneModel(workspace: Workspace(), localPath: root.path)
        pane.synchronize()
        try await independentFilesUntil { pane.currentLocation != nil }
        pane.browser.selection = Set(pane.visibleEntries.map(\.id))
        let chosen = try #require(selection(in: pane))
        try FileManager.default.removeItem(at: removed)
        var calls = 0
        let result = chosen.reveal(in: pane) { _ in calls += 1 }
        #expect(result == .unavailable("removed.txt"))
        #expect(result?.failed == true)
        #expect(result?.message.contains("removed.txt") == true)

        pane.setFilter("kept")
        #expect(chosen.reveal(in: pane) { _ in calls += 1 } == .selectionChanged)
        let fresh = try #require(selection(in: pane))
        pane.setDraft("/other")
        #expect(fresh.reveal(in: pane) { _ in calls += 1 } == .selectionChanged)
        #expect(calls == 0)
    }

    @Test func remoteEntriesWithAnExistingLocalPathHaveNoFinderAction() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try createFile("report.txt", in: root)
        let workspace = Workspace()
        workspace.seedForTest(hosts: [Host(name: "remote", host: "127.0.0.1")],
                              capabilities: ["sftp.metadata", "sftp.file_ops", ManagedFilePlanner.remoteTreeCapability])
        let remote = IndependentFilePaneModel(workspace: workspace, host: .init(workspace: workspace, alias: "remote"),
                                              readDirectory: { _, _, _, _ in try LocalFiles.list(root.path) })
        let local = IndependentFilePaneModel(workspace: workspace, localPath: root.path)
        remote.synchronize()
        local.synchronize()
        try await independentFilesUntil { local.currentLocation != nil && remote.currentLocation != nil }
        remote.browser.selection = Set(remote.visibleEntries.map(\.id))
        #expect(remote.directory == local.directory && remote.selectedEntries.count == 1)
        #expect(selection(in: remote) == nil)
        let table = IndependentFileTable(model: remote, other: local, drag: IndependentFileDragSession(),
                                         id: "independent-files-right", entries: remote.visibleEntries,
                                         selection: remote.browser.selection, location: remote.currentLocation)
        let menu = try #require(table.makeCoordinator().rowMenu(row: 0, selection: [0]))
        #expect(!menu.items.contains { $0.identifier?.rawValue == "independent-files-right-context-show-in-finder" })
    }

    @Test func shortcutYieldsToTheEditorAndOtherResponders() {
        #expect(IndependentFileFinderSelection.matchesShortcut(character: "r", modifiers: .command,
                                                               tableHasFocus: true, editorHasPriority: false))
        #expect(!IndependentFileFinderSelection.matchesShortcut(character: "r", modifiers: .command,
                                                                tableHasFocus: true, editorHasPriority: true))
        #expect(!IndependentFileFinderSelection.matchesShortcut(character: "r", modifiers: .command,
                                                                tableHasFocus: false, editorHasPriority: false))
        #expect(!IndependentFileFinderSelection.matchesShortcut(character: "r", modifiers: [.command, .shift],
                                                                tableHasFocus: true, editorHasPriority: false))
    }

    private func selection(in pane: IndependentFilePaneModel) -> IndependentFileFinderSelection? {
        IndependentFileFinderSelection(pane: pane, location: pane.currentLocation, entries: pane.selectedEntries)
    }

    private func finderMenuSelection(_ coordinator: IndependentFileTable.Coordinator, row: Int, selected: IndexSet)
        throws -> IndependentFileFinderSelection {
        let menu = try #require(coordinator.rowMenu(row: row, selection: selected))
        let item = try #require(menu.items.first { $0.identifier?.rawValue == "independent-files-left-context-show-in-finder" })
        return try #require(item.representedObject as? IndependentFileFinderSelection)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "m07705-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func createFile(_ name: String, in directory: URL) throws -> URL {
        let file = directory.appending(path: name, directoryHint: .notDirectory)
        try Data("fixture".utf8).write(to: file)
        return file
    }
}
