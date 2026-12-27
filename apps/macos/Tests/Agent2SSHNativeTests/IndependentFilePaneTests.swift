import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct IndependentFilePaneTests {
    @Test func panesKeepSeparatePathsFiltersAndSelections() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appending(path: "subfolder")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        for name in ["hello.txt", "other.txt", ".hidden"] { try Data(name.utf8).write(to: root.appending(path: name)) }
        let workspace = Workspace()
        let left = IndependentFilePaneModel(workspace: workspace, localPath: root.path)
        let right = IndependentFilePaneModel(workspace: workspace, localPath: root.path)
        left.synchronize()
        right.synchronize()
        try await independentFilesUntil { left.currentLocation != nil && right.currentLocation != nil }
        left.browser.selection = Set(["hello.txt", "other.txt"].map { Data($0.utf8) })
        let selectedIDs = left.browser.selection
        #expect(left.selectedEntries.count == 2)
        #expect(!left.browser.visible.contains { $0.name == ".hidden" })
        left.browser.filter = "hello"
        left.browser.sort = FileSort(key: .size, direction: .descending)
        #expect(left.selectedEntries.map(\.name) == ["hello.txt"])
        #expect(right.browser.filter.isEmpty && right.browser.sort == .default && right.selectedEntries.isEmpty)

        left.refresh()
        try await independentFilesUntil { left.currentLocation != nil }
        #expect(left.browser.selection == selectedIDs)
        left.openPreview()
        try await independentFilesUntil { left.preview.content != nil }
        #expect(left.preview.content == .text("hello.txt"))
        left.navigate(to: child.path)
        try await independentFilesUntil { left.currentLocation != nil && left.directory.hasSuffix("/subfolder") }
        #expect(left.selectedEntries.isEmpty)
        #expect(left.preview.request == nil)
        #expect(right.directory == root.path)
        left.back()
        try await independentFilesUntil { left.currentLocation != nil && left.directory == root.path }
        #expect(left.browser.filter == "hello" && left.browser.selection.isEmpty)
    }

    @Test func confirmationStopsAtChangedDirectoryAndChangedFile() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appending(path: "old")
        try Data("first".utf8).write(to: path)
        let model = IndependentFilePaneModel(workspace: Workspace(), localPath: root.path)
        model.synchronize()
        try await independentFilesUntil { model.currentLocation != nil }
        model.browser.selection = [Data("old".utf8)]
        let expired = try #require(model.prepareChange(.rename))
        model.refresh()
        try await independentFilesUntil { model.currentLocation != nil }
        await model.perform(expired, name: "new")
        #expect(model.error == L("文件端点、目录或选区已变化，请重新选择。"))
        let replaced = try #require(model.prepareChange(.delete))
        try Data("replaced by a different file".utf8).write(to: path, options: .atomic)
        await model.perform(replaced)
        #expect(model.error == IndependentFileAPI.directoryChanged.localizedDescription)
        #expect(FileManager.default.fileExists(atPath: path.path))
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "new").path))
    }

    @Test func localChangesWorkWithDaemonOffline() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = IndependentFilePaneModel(workspace: Workspace(), localPath: root.path)
        model.synchronize()
        try await independentFilesUntil { model.currentLocation != nil }
        await model.perform(try #require(model.prepareChange(.mkdir)), name: "資料 1")
        try await independentFilesUntil { model.currentLocation != nil }
        let selected = try #require(model.browser.visible.first)
        model.browser.selection = [selected.id]
        await model.perform(try #require(model.prepareChange(.rename)), name: "資料 2")
        try await independentFilesUntil { model.currentLocation != nil }
        #expect(model.browser.visible.map(\.name) == ["資料 2"])
        model.browser.selection = [Data("資料 2".utf8)]
        let confirmed = try #require(model.prepareChange(.delete))
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "資料 2").path))
        await model.perform(confirmed)
        try await independentFilesUntil { model.currentLocation != nil }
        #expect(model.browser.visible.isEmpty)
    }

    @Test func appendedFilesKeepPhysicalPathsAndPlanVisibleNameConflicts() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directories = ["first", "second", "destination"].map { root.appending(path: $0) }
        for directory in directories {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let first = directories[0].appending(path: "same.txt")
        let second = directories[1].appending(path: "same.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)

        let pane = IndependentFilePaneModel(workspace: Workspace(), localPath: directories[0].path)
        pane.synchronize()
        try await independentFilesUntil { pane.currentLocation != nil }
        let initialLocation = try #require(pane.currentLocation)
        pane.typeFilter = .directories
        #expect(pane.visibleEntries.isEmpty)
        pane.typeFilter = .files
        #expect(pane.visibleEntries.map(\.name) == ["same.txt"])
        await pane.appendLocalFiles([first], at: initialLocation)
        pane.navigate(to: directories[1].path)
        try await independentFilesUntil { pane.currentLocation?.directory != initialLocation.directory && pane.currentLocation != nil }
        await pane.appendLocalFiles([first, second], at: try #require(pane.currentLocation))
        let roots = pane.appendedFiles
        #expect(roots.map(\.path) == [first.path, second.path])

        let destination = directories[2].path
        let tree = try await DirectoryTransferPreview.buildTree(source: pane.directory, destination: destination,
            side: .local, selected: roots.map(\.entry), targetNames: .init(local: false), sourceRoots: roots,
            list: { _, path in try LocalFiles.list(path) }, fingerprint: { _, _ in "unused" })
        let conflict = try #require(tree.conflicts.first)
        #expect(tree.conflicts.count == 1)
        #expect(conflict.sourcePath == second.path && conflict.duplicateSource == first.path)
        #expect(conflict.options == [.skip, .keepBoth])
        #expect(try tree.resolve([:]).steps.map(\.source) == [first.path])
        let resolved = try tree.resolve([conflict.id: .keepBoth]).steps
        #expect(resolved.map(\.source) == [first.path, second.path])
        #expect(resolved.map(\.destination) == [destination + "/same.txt", destination + "/same (1).txt"])
    }

    private func makeDirectory() throws -> URL {
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let root = parent.appending(path: "a2s-file-pane-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}

@MainActor
func independentFilesUntil(_ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out waiting for the file pane") }
        try await Task.sleep(for: .milliseconds(30))
    }
}
