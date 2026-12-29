import AppKit
import Testing
@testable import Agent2SSHNative

@MainActor
struct M07806FilePresentationTests {
    @Test func narrowCellKeepsACompleteAccessibleNameAndRestoresMetadataOnResize() throws {
        let entry = FileEntry(name: "a-very-long-unicode-目录-name-with-an-important-extension.tar.gz",
                              kind: .regular, size: 8_000, modifiedUnix: 1_700_000_000)
        let row = FileRowPresentation(entry: entry)
        let cell = IndependentFileTableCell()
        cell.configure(entry: entry, paneID: "fixture", interactive: true)
        let name = try #require(cell.textField)
        cell.setFrameSize(NSSize(width: 480, height: 24))
        let stack = try #require(cell.subviews.first as? NSStackView)
        let columns = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.dropFirst()
        #expect(name.stringValue == entry.name)
        #expect(name.lineBreakMode == .byTruncatingMiddle)
        #expect(cell.toolTip == row.help)
        #expect(name.accessibilityHelp() == row.detail)

        cell.setFrameSize(NSSize(width: 270, height: 24))
        #expect(columns.allSatisfy { $0.isHidden })
        cell.setFrameSize(NSSize(width: 340, height: 24))
        #expect(columns.map(\.isHidden) == [false, true])
        cell.setFrameSize(NSSize(width: 480, height: 24))
        #expect(columns.map(\.isHidden) == [false, false])
        #expect(columns.map(\.alignment) == [.right, .right])
    }

    @Test func cellReuseRefreshesDirectoryAndInactiveSelectionStyling() throws {
        let cell = IndependentFileTableCell()
        let original = FileEntry(name: "archive.zip", kind: .regular, size: 800, modifiedUnix: 1)
        let directory = FileEntry(name: "archive.zip", kind: .directory, size: 800, modifiedUnix: nil)
        let row = FileRowPresentation(entry: directory)
        let name = try #require(cell.textField)
        cell.configure(entry: original, paneID: "fixture", interactive: true)
        cell.backgroundStyle = .emphasized
        #expect(name.textColor == .alternateSelectedControlTextColor)
        #expect(cell.imageView?.contentTintColor == .alternateSelectedControlTextColor)

        cell.configure(entry: directory, paneID: "fixture", interactive: false)
        cell.backgroundStyle = .normal
        #expect(name.textColor == .secondaryLabelColor)
        #expect(cell.imageView?.contentTintColor == .secondaryLabelColor)
        #expect(row.symbol == "folder.fill" && row.size == nil && row.modified == nil)
        #expect(cell.toolTip == row.help)
        #expect(!FileRowPresentation.sameRow(original, directory))

        cell.setInteractive(true)
        #expect(name.textColor == .labelColor)
        #expect(cell.imageView?.contentTintColor == .controlAccentColor)
    }

    @Test func metadataStaysAtTheTrailingEdgeAcrossFilenameLengths() throws {
        for width in [CGFloat(360), CGFloat(520)] {
            let cell = IndependentFileTableCell()
            cell.setFrameSize(NSSize(width: width, height: 24))
            let stack = try #require(cell.subviews.first as? NSStackView)
            var positions: [CGFloat] = []
            for name in ["a", String(repeating: "很长的文件名", count: 9) + ".json"] {
                cell.configure(entry: FileEntry(name: name, kind: .regular, size: 123,
                                               modifiedUnix: 1_700_000_000), paneID: "fixture", interactive: true)
                cell.layoutSubtreeIfNeeded()
                let text = stack.arrangedSubviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
                let last = try #require(text.last)
                // NSTextField's frame extends past the trailing alignment
                // anchor to leave room for its text cell inset.
                let aligned = last.alignmentRect(forFrame: last.frame)
                let right = cell.convert(aligned, from: stack).maxX
                #expect(abs(right - (width - 6)) <= 1)
                let size = try #require(text.dropFirst().first)
                positions.append(size.frame.maxX)
            }
            #expect(abs(positions[0] - positions[1]) <= 1)
        }
    }

    @Test func resizedSplitOnlyDropsMetadataOnTheNarrowSide() {
        let panel = FileColumnBudget(width: 1_240)
        let narrow = FileRowPresentation.terminalColumns(panel: panel, paneWidth: 240)
        let wide = FileRowPresentation.terminalColumns(panel: panel, paneWidth: 990)
        #expect(!narrow.showsSize && !narrow.showsModified && !narrow.showsType)
        #expect(wide.showsSize && wide.showsModified && wide.showsType)

        let smallPanel = FileRowPresentation.terminalColumns(panel: FileColumnBudget(width: 650), paneWidth: 490)
        #expect(smallPanel.showsSize && !smallPanel.showsModified && !smallPanel.showsType)
    }

    @Test func remoteDraftDisablesTheOriginalSelectionAndPreservesByteDistinctRows() async throws {
        let composed = FileEntry(name: "caf\u{00E9}.txt", kind: .regular, size: 5, modifiedUnix: nil)
        let decomposed = FileEntry(name: "cafe\u{0301}.txt", kind: .regular, size: 5, modifiedUnix: nil)
        let directory = FileEntry(name: "folder", kind: .directory, size: nil, modifiedUnix: nil)
        #expect(!FileRowPresentation.sameRow(composed, decomposed))
        let entries = [composed, decomposed, directory]

        let workspace = Workspace()
        let host = Host(name: "alpha", host: "127.0.0.1")
        workspace.seedForTest(hosts: [host], capabilities: ["sftp.metadata", "sftp.file_ops",
                                                            ManagedFilePlanner.remoteTreeCapability])
        let local = IndependentFilePaneModel(workspace: workspace, localPath: "/local") { _, _, _, _ in
            FileListing(path: "/local", entries: entries)
        }
        let remote = IndependentFilePaneModel(workspace: workspace,
            host: .init(workspace: workspace, alias: host.name)) { _, _, _, _ in
            FileListing(path: "/remote", entries: entries)
        }
        local.synchronize()
        remote.synchronize()
        try await independentFilesUntil { local.currentLocation != nil && remote.currentLocation != nil }

        let originalSelection = Set(entries.map(\.id))
        remote.browser.selection = originalSelection
        let coordinator = IndependentFileTable(model: remote, other: local, drag: IndependentFileDragSession(),
            id: "fixture", entries: entries, selection: originalSelection,
            location: remote.currentLocation).makeCoordinator()
        let selection = IndexSet(entries.indices)
        let menu = try #require(coordinator.rowMenu(row: 0, selection: selection))
        let intent = try #require(menu.items.first?.representedObject as? IndependentFileTransferIntent)
        #expect(Set(intent.source.entries.map(\.id)) == originalSelection)
        #expect(intent.source.entries.count == 3)

        remote.setDraft("/another")
        #expect(coordinator.rowMenu(row: 0, selection: selection) == nil)
        #expect(!coordinator.activate(row: 2))
        #expect(!intent.isCurrent(from: remote, to: local))
    }
}
