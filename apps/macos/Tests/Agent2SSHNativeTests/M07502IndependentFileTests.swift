import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M07502IndependentFileTests {
    private let file = FileEntry(name: "report.txt", kind: .regular, size: 2, modifiedUnix: nil)
    private let folder = FileEntry(name: "tree", kind: .directory, size: nil, modifiedUnix: nil)

    @Test func swappingLoadedEndpointsKeepsTheBrowsedPathsAndInvalidatesOldIntent() async throws {
        let (left, right) = try await panes()
        left.navigate(to: "/local/logs")
        right.navigate(to: "/remote/incoming")
        try await ready(left, right)
        left.browser.selection = [file.id]
        right.setFilter("tree")
        right.browser.selection = [folder.id]
        let before = try #require(IndependentFileTransferIntent(from: left, to: right))
        let leftID = left.id, rightID = right.id
        let oldLeft = left.currentLocation, oldRight = right.currentLocation

        #expect(left.swapEndpoints(with: right))
        #expect(left.id == leftID && right.id == rightID)
        #expect(left.endpoint?.route?.host.name == "alpha" && right.choice == .local)
        #expect(left.directory == "/remote/incoming" && right.directory == "/local/logs")
        #expect(left.browser.filter == "tree" && right.browser.filter.isEmpty)
        #expect(left.selectedEntries.map(\.id) == [folder.id] && right.selectedEntries.map(\.id) == [file.id])
        #expect(left.currentLocation != oldRight && right.currentLocation != oldLeft)
        #expect(!before.isCurrent(from: left, to: right))
        #expect(!before.isCurrent(from: right, to: left))
        let after = try #require(IndependentFileTransferIntent(from: right, to: left))
        #expect(after.source.endpoint.route == nil && after.destination.route?.host.name == "alpha")
        #expect(after.source.directory == "/local/logs" && after.destinationDirectory == "/remote/incoming")
    }

    @Test func equalPathStringsKeepDistinctHostEndpointsAndBlockASameHostSelfCopy() async throws {
        let (left, right) = try await panes(leftHost: "beta")
        #expect(left.directory == right.directory)
        left.browser.selection = [file.id]
        let distinctHosts = try #require(IndependentFileTransferIntent(from: left, to: right))
        #expect(distinctHosts.source.endpoint.route?.host.name == "beta")
        #expect(distinctHosts.destination.route?.host.name == "alpha")
        #expect(left.swapEndpoints(with: right))
        #expect(left.endpoint?.route?.host.name == "alpha" && right.endpoint?.route?.host.name == "beta")
        #expect(!distinctHosts.isCurrent(from: left, to: right))

        left.select(.host("beta"))
        try await ready(left, right)
        left.browser.selection = [folder.id]
        #expect(block(from: left, to: right) == .sameHostPath(L("源和目标是同一个目录。")))
        right.navigate(to: "/shared/tree/sub")
        try await ready(left, right)
        #expect(block(from: left, to: right) == .sameHostPath(L("不能将目录复制到自身或其子目录。")))
    }

    @Test func draftNavigationAndFailedListingsNeverReuseTheListedDestination() async throws {
        let (left, right) = try await panes()
        left.browser.selection = [file.id]
        let initial = try #require(IndependentFileTransferIntent(from: left, to: right))
        right.setDraft("/different")
        #expect(block(from: left, to: right) == .destinationDirectory(.draft))
        #expect(!left.swapEndpoints(with: right))
        #expect(left.choice == .local && right.choice == .host("alpha"))
        #expect(right.listedLocation?.directory == Data("/shared".utf8))
        right.setDraft(right.directory)
        #expect(!initial.isCurrent(from: left, to: right))
        let beforeFailure = try #require(IndependentFileTransferIntent(from: left, to: right))

        right.navigate(to: "/missing")
        #expect(block(from: left, to: right) == .destinationDirectory(.loading))
        try await independentFilesUntil { right.directoryFailure != nil }
        #expect(block(from: left, to: right) == .destinationDirectory(.failure(L("目录不存在"))))
        #expect(right.directory == "/shared" && right.currentLocation == nil)
        #expect(!beforeFailure.isCurrent(from: left, to: right))
        right.clearFilters()
        #expect(block(from: left, to: right) == .destinationDirectory(.failure(L("目录不存在"))))

        right.returnToListedDirectory()
        try await ready(left, right)
        #expect(!beforeFailure.isCurrent(from: left, to: right))
        #expect(IndependentFileTransferIntent(from: left, to: right)?.destinationDirectory == "/shared")
    }

    @Test func forwardHistoryAndAncestorsStayOnTheInitiatingPane() async throws {
        let (left, right) = try await panes()
        let rightLocation = right.currentLocation
        let nested = "/work/目录/sub"
        left.navigate(to: nested)
        try await ready(left, right)
        #expect(left.browser.directoryAncestors == ["/", "/work", "/work/目录"])
        left.back()
        try await ready(left, right)
        #expect(left.directory == "/shared")
        #expect(left.browser.forwardHistory.last == nested)
        left.forward()
        try await ready(left, right)
        #expect(left.directory == nested && left.browser.forwardHistory.isEmpty)
        #expect(right.currentLocation == rightLocation)
    }

    @Test func rightClickAndDragFreezeTheActionRowsAndRejectAChangedTarget() async throws {
        let (left, right) = try await panes()
        left.browser.selection = [file.id, folder.id]
        let drag = IndependentFileDragSession()
        let entries = left.visibleEntries
        let clicked = try #require(entries.firstIndex { $0.id == file.id })
        let table = IndependentFileTable(model: left, other: right, drag: drag, id: "fixture",
                                         entries: entries, selection: left.browser.selection,
                                         location: left.currentLocation)
        let coordinator = table.makeCoordinator()
        let clickedMenu = try #require(coordinator.rowMenu(row: clicked, selection: []))
        let clickedIntent = try #require(clickedMenu.items.first?.representedObject as? IndependentFileTransferIntent)
        #expect(clickedIntent.source.entries.map(\.id) == [file.id])
        let multiMenu = try #require(coordinator.rowMenu(row: clicked, selection: IndexSet(entries.indices)))
        let multiIntent = try #require(multiMenu.items.first?.representedObject as? IndependentFileTransferIntent)
        #expect(Set(multiIntent.source.entries.map(\.id)) == [file.id, folder.id])

        let token = try #require(drag.start(entry: file, from: left, to: right))
        #expect(drag.itemCount(token, from: left, to: right) == 2)
        #expect(drag.itemCount(token, from: right, to: left) == nil)
        right.setFilter("tree")
        right.setFilter("")
        #expect(!clickedIntent.isCurrent(from: left, to: right))
        #expect(!multiIntent.isCurrent(from: left, to: right))
        #expect(drag.itemCount(token, from: left, to: right) == nil)
        #expect(drag.take(token, from: left, to: right) == nil)

        let fresh = try #require(drag.start(entries: [file], from: left, to: right))
        right.select(.host("beta"))
        try await ready(left, right)
        #expect(right.directory == "/shared")
        #expect(drag.take(fresh, from: left, to: right) == nil)
        #expect(IndependentFileTransferIntent(from: left, to: right)?.destination.route?.host.name == "beta")
    }

    private func block(from: IndependentFilePaneModel, to: IndependentFilePaneModel)
        -> IndependentFileTransferIntent.Block? {
        if case let .failure(reason) = IndependentFileTransferIntent.availability(from: from, to: to) {
            return reason
        }
        return nil
    }

    private func panes(leftHost: String? = nil) async throws -> (IndependentFilePaneModel, IndependentFilePaneModel) {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [Host(name: "alpha", host: "127.0.0.1"), Host(name: "beta", host: "127.0.0.2")],
                              capabilities: ["sftp.metadata", "sftp.file_ops", ManagedFilePlanner.remoteTreeCapability,
                                             ManagedFileCopyLocation.sameHostCapability])
        let left = IndependentFilePaneModel(workspace: workspace, localPath: "/shared", readDirectory: listing)
        let right = IndependentFilePaneModel(workspace: workspace, host: .init(workspace: workspace, alias: "alpha"),
                                             readDirectory: listing)
        if let leftHost { left.select(.host(leftHost)) } else { left.synchronize() }
        right.synchronize()
        try await ready(left, right)
        return (left, right)
    }

    private func ready(_ left: IndependentFilePaneModel, _ right: IndependentFilePaneModel) async throws {
        try await independentFilesUntil { left.currentLocation != nil && right.currentLocation != nil }
    }

    private func listing(_ workspace: Workspace, _ endpoint: ManagedFileEndpoint, _ path: String,
                         _ revision: UUID?) async throws -> FileListing {
        if path == "/missing" { throw POSIXError(.ENOENT) }
        return FileListing(path: path == "." ? "/shared" : path, entries: [file, folder])
    }
}
