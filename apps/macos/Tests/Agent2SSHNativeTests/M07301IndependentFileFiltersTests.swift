import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M07301IndependentFileFiltersTests {
    private let entries = [
        FileEntry(name: "docs", kind: .directory, size: nil, modifiedUnix: nil),
        FileEntry(name: "notes.txt", kind: .regular, size: nil, modifiedUnix: nil),
        FileEntry(name: ".hidden", kind: .regular, size: nil, modifiedUnix: nil)
    ]

    @Test func clearingCombinedFiltersAfterEndpointSwitchOnlyRestoresThatPane() async throws {
        let workspace = Workspace()
        let alpha = Host(name: "alpha", host: "127.0.0.1")
        let beta = Host(name: "beta", host: "127.0.0.2")
        workspace.seedForTest(hosts: [alpha, beta],
                              capabilities: ["sftp.metadata", "sftp.file_ops", "sftp.managed_exchange_tree"])
        let left = IndependentFilePaneModel(workspace: workspace, localPath: "/left", readDirectory: listing)
        let right = IndependentFilePaneModel(workspace: workspace, localPath: "/right", readDirectory: listing)
        left.synchronize()
        right.select(.host(beta.name))
        try await independentFilesUntil { left.currentLocation != nil && right.currentLocation != nil }

        left.browser.filter = "hidden"
        left.typeFilter = .directories
        left.browser.sort = FileSort(key: .size, direction: .descending)
        right.browser.filter = "notes"
        right.typeFilter = .files
        right.browser.showHidden = true

        left.select(.host(alpha.name))
        right.selectLocal()
        try await independentFilesUntil { left.currentLocation != nil && right.currentLocation != nil }
        #expect(left.directory == "/alpha" && right.directory == "/right")
        #expect(left.browser.filter == "hidden" && left.typeFilter == .directories && !left.browser.showHidden)
        #expect(left.emptyListing == .filtered)
        #expect(left.canClearFilters)

        left.clearFilters()
        #expect(left.browser.filter.isEmpty && left.typeFilter == .all && left.browser.showHidden)
        #expect(left.browser.sort == FileSort(key: .size, direction: .descending))
        #expect(left.visibleEntries.map(\.id) == left.browser.ordered.map(\.id))
        #expect(left.visibleEntries.count == entries.count)
        #expect(left.emptyListing == nil && !left.canClearFilters)
        #expect(right.browser.filter == "notes" && right.typeFilter == .files && right.browser.showHidden)
        #expect(right.visibleEntries.map(\.name) == ["notes.txt"])
    }

    @Test func aHiddenOnlyFolderCanBeRecoveredAndARealEmptyFolderHasItsOwnState() async throws {
        let pane = IndependentFilePaneModel(workspace: Workspace(), localPath: "/hidden-only", readDirectory: listing)
        pane.synchronize()
        try await independentFilesUntil { pane.currentLocation != nil }

        #expect(pane.emptyListing == .filtered)
        #expect(pane.canClearFilters)
        pane.clearFilters()
        #expect(pane.visibleEntries.map(\.name) == [".hidden"])
        #expect(pane.emptyListing == nil)

        pane.navigate(to: "/empty")
        try await independentFilesUntil { pane.directory == "/empty" && pane.currentLocation != nil }
        pane.browser.filter = "anything"
        #expect(pane.emptyListing == .directory)
        pane.clearFilters()
        #expect(pane.emptyListing == .directory)
    }

    @Test func clearingFiltersDoesNotReselectHiddenRowsOrUnlockFailedDirectories() async throws {
        let workspace = Workspace()
        let pane = IndependentFilePaneModel(workspace: workspace, localPath: "/files", readDirectory: listing)
        let other = IndependentFilePaneModel(workspace: workspace, localPath: "/other", readDirectory: listing)
        pane.synchronize()
        try await independentFilesUntil { pane.currentLocation != nil }
        pane.browser.selection = [Data("notes.txt".utf8)]
        pane.browser.filter = "docs"
        #expect(pane.selectedEntries.isEmpty)
        pane.clearFilters()
        #expect(pane.visibleEntries.count == entries.count)
        #expect(pane.browser.selection.isEmpty)
        #expect(pane.prepareChange(.delete) == nil)

        let previousTable = IndependentFileTable(model: pane, other: other, drag: IndependentFileDragSession(),
            id: "fixture", entries: pane.visibleEntries, selection: [], location: pane.currentLocation).makeCoordinator()
        let firstFolder = pane.visibleEntries.firstIndex { $0.isDirectory }
        let folderIndex = try #require(firstFolder)
        pane.navigate(to: "/missing")
        try await independentFilesUntil { pane.directoryFailure != nil }
        pane.browser.filter = "unmatched"
        #expect(pane.emptyListing == nil)
        pane.clearFilters()
        #expect(pane.visibleEntries.count == entries.count)
        #expect(pane.emptyListing == nil)
        #expect(pane.currentLocation == nil && pane.directoryFailure?.input == "/missing")
        #expect(pane.prepareChange(.mkdir) == nil)
        #expect(!previousTable.activate(row: folderIndex))

        pane.returnToListedDirectory()
        try await independentFilesUntil { pane.currentLocation != nil }
        #expect(!previousTable.activate(row: folderIndex))
        let recoveredTable = IndependentFileTable(model: pane, other: other, drag: IndependentFileDragSession(),
            id: "fixture", entries: pane.visibleEntries, selection: [], location: pane.currentLocation).makeCoordinator()
        #expect(recoveredTable.activate(row: folderIndex))
        try await independentFilesUntil { pane.directory == "/files/docs" && pane.currentLocation != nil }
    }

    private func listing(_ workspace: Workspace, _ endpoint: ManagedFileEndpoint, _ path: String,
                         _ revision: UUID?) async throws -> FileListing {
        if let host = endpoint.route?.host.name { return FileListing(path: "/" + host, entries: entries) }
        switch path {
        case "/missing": throw POSIXError(.ENOENT)
        case "/empty": return FileListing(path: path, entries: [])
        case "/hidden-only": return FileListing(path: path, entries: entries.filter { $0.name.hasPrefix(".") })
        default: return FileListing(path: path, entries: entries)
        }
    }
}
