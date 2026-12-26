import AppKit
import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct LocalEditorTests {
    private struct Fixture {
        let directory: URL
        let url: URL

        init(_ initial: Data = Data("original\n".utf8)) throws {
            directory = URL(fileURLWithPath: "/private/tmp/a2s-edit-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            url = directory.appendingPathComponent("记录.txt")
            try initial.write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        @MainActor func open(onSave: @escaping @MainActor (URL) -> Void = { _ in }) async -> RemoteDraftModel {
            let target = LocalEditorTarget(paneID: UUID(), originTitle: "Test pane", url: url)
            let model = RemoteDraftModel(localTarget: target, originAlive: { true },
                                         onClose: { _ in }, onLocalSave: onSave)
            model.startLoad()
            await model.waitForLoadForTest()
            return model
        }
    }

    @Test func saveVerifiesChineseBOMAndCRLFPreservingPermissionsAndMetadata() async throws {
        let fixture = try Fixture(Data([0xef, 0xbb, 0xbf]) + Data("原文\r\n".utf8))
        defer { fixture.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fixture.url.path)
        let attribute = "com.agent2ssh.editor-test"
        let marker: UInt8 = 0x61
        try #require(setxattr(fixture.url.path, attribute, [marker], 1, 0, 0) == 0)
        var refreshes: [URL] = []
        let model = await fixture.open { refreshes.append($0) }
        #expect(model.fileSide == .local)
        #expect(model.remoteTarget == nil)
        #expect(model.path == fixture.url.path)
        #expect(model.encoding.hasBOM)
        #expect(model.lineEndingLabel == "CRLF")

        let newText = "更新后的中文\r\n第二行\r\n"
        model.updateText(newText)
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        let expected = Data([0xef, 0xbb, 0xbf]) + Data(newText.utf8)
        #expect(try Data(contentsOf: fixture.url) == expected)
        #expect(try FileManager.default.attributesOfItem(atPath: fixture.url.path)[.posixPermissions] as? Int == 0o640)
        var found: UInt8 = 0
        #expect(getxattr(fixture.url.path, attribute, &found, 1, 0, 0) == 1)
        #expect(found == marker)
        #expect(!model.isDirty)
        #expect(model.lastSavedAt != nil)
        #expect(refreshes == [fixture.directory])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path) == ["记录.txt"])

        model.updateText("再保存\r\n")
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(!model.isDirty, "the next save uses the inode published by the first save")
        #expect(try Data(contentsOf: fixture.url) == Data([0xef, 0xbb, 0xbf]) + Data("再保存\r\n".utf8))
    }

    @Test func emptyFileCanBeSavedAndQuitCancelKeepsDraft() async throws {
        let fixture = try Fixture(Data())
        defer { fixture.remove() }
        let model = await fixture.open()
        #expect(model.loaded && model.isTextEditable)
        #expect(model.currentByteCount == 0)
        model.updateText("中文")
        #expect(!model.requestClose())
        #expect(model.closeConfirmationPending)
        model.cancelClose()
        #expect(model.text == "中文" && model.isDirty)
        #expect(try Data(contentsOf: fixture.url).isEmpty)

        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(try Data(contentsOf: fixture.url) == Data("中文".utf8))
        model.updateText("")
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        #expect(try Data(contentsOf: fixture.url).isEmpty)
        #expect(!model.isDirty)
    }

    @Test func undoReturnsLocalDraftToCleanWithoutWriting() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = await fixture.open()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = RemoteEditorTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.isRichText = false
        view.allowsUndo = true
        view.string = model.text
        window.contentView?.addSubview(view)
        model.textView = view
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        view.insertText("临时", replacementRange: NSRange(location: 0, length: 0))
        undo.endUndoGrouping()
        model.updateText(view.string)
        #expect(model.isDirty)
        model.undo()
        #expect(!model.isDirty)
        #expect(try Data(contentsOf: fixture.url) == Data("original\n".utf8))
        model.redo()
        #expect(model.text == "临时original\n" && model.isDirty)
    }

    @Test func inPlaceChangeRequiresExplicitDiffRebaseAndPreservesDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = await fixture.open()
        model.updateText("draft\n")
        let outside = Data("external edit\n".utf8)
        try outside.write(to: fixture.url)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(model.text == "draft\n" && model.isDirty)
        #expect(try Data(contentsOf: fixture.url) == outside)

        model.requestReload()
        #expect(model.reloadConfirmationPending)
        model.cancelReload()
        #expect(model.text == "draft\n")
        model.showDiff()
        await model.waitForDiffForTest()
        #expect(model.diffRemoteText == "external edit\n")
        #expect(model.canAdoptDiffBaseline)
        model.adoptRemoteBaselineKeepingDraft()
        #expect(model.text == "draft\n")
        #expect(try Data(contentsOf: fixture.url) == outside)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(try Data(contentsOf: fixture.url) == Data("draft\n".utf8))
        #expect(!model.isDirty)
    }

    @Test func sameBytesOnReplacedInodeStillConflict() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = await fixture.open()
        let original = try Data(contentsOf: fixture.url)
        try original.write(to: fixture.url, options: .atomic)
        model.updateText("would overwrite replacement")
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(model.isDirty)
        #expect(try Data(contentsOf: fixture.url) == original)
        model.showDiff()
        await model.waitForDiffForTest()
        #expect(!model.canAdoptDiffBaseline)
    }

    @Test func deletionAndSymlinkOrDirectoryReplacementNeverRedirectSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = await fixture.open()
        model.updateText("keep draft")
        try FileManager.default.removeItem(at: fixture.url)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(!FileManager.default.fileExists(atPath: fixture.url.path))
        #expect(model.statusDetail == LocalEditorFileError.missing.localizedDescription)
        let outside = fixture.directory.appendingPathComponent("other.txt")
        try Data("do not edit".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: fixture.url, withDestinationURL: outside)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.statusDetail == LocalEditorFileError.specialFile.localizedDescription)
        #expect(try Data(contentsOf: outside) == Data("do not edit".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.url.path) == outside.path)
        let link = await fixture.open()
        #expect(link.openFailure == .specialFile)

        try FileManager.default.removeItem(at: fixture.url)
        try FileManager.default.createDirectory(at: fixture.url, withIntermediateDirectories: false)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.statusDetail == LocalEditorFileError.specialFile.localizedDescription)
        #expect(model.text == "keep draft" && model.isDirty)
        let folder = await fixture.open()
        #expect(folder.openFailure == .specialFile)
    }

    @Test func parentDirectoryReplacementNeverRedirectsSave() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let moved = fixture.directory.appendingPathExtension("moved")
        defer { try? FileManager.default.removeItem(at: moved) }
        let model = await fixture.open()
        model.updateText("keep draft")
        try FileManager.default.moveItem(at: fixture.directory, to: moved)
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: false)
        let outside = Data("new directory file".utf8)
        try outside.write(to: fixture.url)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .conflict)
        #expect(model.isDirty)
        #expect(try Data(contentsOf: fixture.url) == outside)
        #expect(try Data(contentsOf: moved.appendingPathComponent(fixture.url.lastPathComponent))
            == Data("original\n".utf8))
    }

    @Test func permissionDeniedLeavesContentAndKeepsDraft() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = await fixture.open()
        model.updateText("draft")
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.url.path)
        model.requestSave()
        await model.waitForWriteForTest()
        #expect(model.savePhase == .failed)
        #expect(model.statusDetail == LocalEditorFileError.noPermission.localizedDescription)
        #expect(model.isDirty)
        #expect(try Data(contentsOf: fixture.url) == Data("original\n".utf8))
        let readonly = await fixture.open()
        #expect(readonly.loaded && readonly.isReadOnly)
        #expect(!readonly.isTextEditable)
        readonly.updateText("ignored")
        #expect(!readonly.isDirty && readonly.text == "original\n")
    }

    @Test func rejectsBinaryInvalidUTF8AndOversizedDataWithoutOpeningADraft() async throws {
        let fixture = try Fixture(Data([0x61, 0x00]))
        defer { fixture.remove() }
        let binary = await fixture.open()
        #expect(binary.openFailure == .binary)
        try Data([0xff]).write(to: fixture.url)
        let invalid = await fixture.open()
        #expect(invalid.openFailure == .nonUTF8)
        try Data(repeating: 0x61, count: RemoteEditorLimits.maxBytes + 1).write(to: fixture.url)
        let oversized = await fixture.open()
        #expect(oversized.openFailure == .tooLarge)
        #expect(!oversized.canSave)
    }

    private func waitForListing(_ browser: FileBrowser) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while browser.loading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(browser.settled)
    }

    @Test func offlineVisibilityShortcutAndFileRefreshFollowFrozenDirectory() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = Workspace()
        let origin = workspace.tabs.insert(Host(name: "origin", host: "127.0.0.1"))
        let other = workspace.tabs.insert(Host(name: "other", host: "127.0.0.1"))
        let layout = testLayoutPreferences()
        let listing = try LocalFiles.list(fixture.directory.path)
        let entry = try #require(listing.entries.first)
        let store = workspace.remoteEditors

        origin.files.local.load(listing.path) { _ in listing }
        let otherDirectory = "/private/tmp"
        other.files.local.load(otherDirectory) { _ in FileListing(path: otherDirectory, entries: []) }
        try await waitForListing(origin.files.local)
        try await waitForListing(other.files.local)
        let model = try #require(store.openLocalEditor(session: origin, directory: listing.path, entry: entry))
        await model.waitForLoadForTest()
        model.updateText("saved after switching panes")
        layout.set(.files, shown: true)
        #expect(!workspace.supportsTerminalFiles)
        #expect(store.visibleDraft(in: layout) === model)
        layout.set(.files, shown: false)
        #expect(!store.closeActiveFromShortcut(in: layout))
        #expect(TerminalClosePrompt.summarize(workspace).editorDirtyDrafts == 1)
        workspace.tabs.displayed = false
        #expect(store.visibleDraft(in: layout) == nil)
        workspace.tabs.displayed = true
        model.performPrimaryAction()
        await model.waitForWriteForTest()
        try await waitForListing(origin.files.local)
        #expect(origin.files.local.entries.first?.size == UInt64(model.text.utf8.count))
        #expect(other.files.local.path == otherDirectory && other.files.local.entries.isEmpty)

        model.updateText("pending after last tab")
        workspace.removeTerminal(origin)
        workspace.removeTerminal(other)
        #expect(store.visibleDraft(in: layout) === model)
        #expect(store.closeActiveFromShortcut(in: layout))
        #expect(model.closeConfirmationPending)
        model.cancelClose()
        #expect(model.text == "pending after last tab")
    }
}
