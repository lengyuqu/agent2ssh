import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M1102FileActionsLiveTests {
    private nonisolated static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M11_02_FIXTURE"]

    @Test(.enabled(if: M1102FileActionsLiveTests.fixture != nil))
    func textEditingAndPermissionsUseTheFrozenFileOnlyRoute() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture))
        try #require(root.path.hasPrefix("/private/tmp/a5-"))
        let local = Workspace()
        local.start()
        defer { local.stop() }
        try await independentFilesUntil { local.available && local.sharedHostRoute("poc") != nil }
        let registry = try await #require(DaemonManagementCLI.bundled()).registry()
        let registered = try await local.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { registered.stop() }
        let restricted = try await local.remoteWorkspace(alias: "qa-restricted", registry: registry.revision)
        defer { restricted.stop() }

        try await exerciseLocalEditor(workspace: local, root: root)
        try await exercise(workspace: local, directory: root.appending(path: "local/files"))
        try await exercise(workspace: registered, directory: root.appending(path: "peer/files"))
        let denied = IndependentFilePaneModel(workspace: restricted)
        denied.select(.host("poc"))
        #expect(!IndependentFileAPI.listingAvailable(restricted))
        #expect(denied.permissionTarget == nil && !denied.canEdit)
        #expect(local.tabs.live.isEmpty && registered.tabs.live.isEmpty && restricted.tabs.live.isEmpty)
    }

    private func exerciseLocalEditor(workspace: Workspace, root: URL) async throws {
        let url = root.appending(path: "local-mac.txt")
        try "mac before\n".write(to: url, atomically: true, encoding: .utf8)
        let target = LocalEditorTarget(paneID: UUID(), originTitle: "M11 this Mac", url: url)
        let draft = try #require(workspace.remoteEditors.openBrowserDraft(local: target, originAlive: { true },
                                                                            refresh: { _ in }))
        await draft.waitForLoadForTest()
        try #require(draft.loaded)
        #expect(workspace.remoteEditors.activeDraftID == nil)
        draft.updateText("mac after\n")
        #expect(workspace.remoteEditors.dirtyDraftCount == 1)
        draft.requestSave()
        await draft.waitForWriteForTest()
        #expect(try String(contentsOf: url, encoding: .utf8) == "mac after\n")
        #expect(draft.requestClose())
    }

    private func exercise(workspace: Workspace, directory: URL) async throws {
        let textFile = directory.appending(path: "m11-editor.txt")
        let modeFile = directory.appending(path: "m11-mode.txt")
        let pane = IndependentFilePaneModel(workspace: workspace)
        pane.select(.host("poc"))
        pane.navigate(to: directory.path)
        try await independentFilesUntil { pane.currentLocation != nil }
        pane.browser.selection = [Data(modeFile.lastPathComponent.utf8)]

        let permissions = pane.permissions
        let initial = try mode(modeFile)
        permissions.open(in: pane)
        try await independentFilesUntil {
            permissions.error != nil || permissions.advanced.notice != nil || !permissions.advanced.stats.isEmpty
        }
        try #require(permissions.advanced.stats.first?.metadata.mode == initial,
                     "\(permissions.error ?? permissions.advanced.notice ?? "")")
        permissions.advanced.mode = "0640"
        permissions.preview(in: pane)
        #expect(permissions.previewMode == 0o640)
        permissions.cancelPreview()
        #expect(try mode(modeFile) == initial)

        permissions.preview(in: pane)
        permissions.commit(in: pane)
        try await independentFilesUntil {
            permissions.advanced.stats.first?.metadata.mode == 0o640
                || (!permissions.advanced.busy && permissions.advanced.notice != nil)
        }
        try #require(permissions.advanced.stats.first?.metadata.mode == 0o640,
                     "\(permissions.advanced.notice ?? "")")
        #expect(try mode(modeFile) == 0o640)

        permissions.advanced.mode = "0600"
        permissions.preview(in: pane)
        pane.browser.selection.removeAll()
        permissions.commit(in: pane)
        #expect(try mode(modeFile) == 0o640)
        permissions.invalidate(ifChanged: pane)
        #expect(!permissions.presented)

        let route = try #require(pane.endpoint?.route)
        let revision = try #require(workspace.hostRevision)
        let link = BrowserFileLink()
        defer { link.close() }
        let api: TerminalFileAPI? = if workspace.remoteServiceName != nil {
            try await link.open(workspace: workspace, route: route, revision: revision)
        } else {
            nil
        }
        let target = RemoteEditorTarget(paneID: pane.id, attachmentID: api?.terminal,
            originTitle: "M11 independent", host: route.host.name, path: textFile.path,
            name: textFile.lastPathComponent, revision: revision, route: route,
            daemonInstanceID: workspace.daemonHealth?.instanceId, serviceBinding: workspace.remoteFileServiceBinding)
        var current = true
        let draft = try #require(workspace.remoteEditors.openBrowserDraft(remote: target) {
            current && (api == nil || link.isConnected)
        })
        await draft.waitForLoadForTest()
        try #require(draft.loaded, "\(draft.statusMessage ?? "")")
        #expect(draft.text == "original\n")
        draft.updateText("saved through independent editor\n")
        draft.requestSave()
        await draft.waitForWriteForTest()
        #expect(try String(contentsOf: textFile, encoding: .utf8) == "saved through independent editor\n")
        try "external changes\n".write(to: textFile, atomically: false, encoding: .utf8)
        draft.updateText("do not overwrite external changes\n")
        draft.requestSave()
        await draft.waitForWriteForTest()
        #expect(draft.savePhase == .conflict)
        #expect(try String(contentsOf: textFile, encoding: .utf8) == "external changes\n")
        #expect(!draft.requestClose() && draft.closeConfirmationPending)
        current = false
        #expect(!draft.canSave)
        draft.confirmDiscardAndClose()
        #expect(workspace.remoteEditors.drafts[draft.id] == nil)
    }

    private func mode(_ path: URL) throws -> UInt32 {
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        return try #require((attributes[.posixPermissions] as? NSNumber)?.uint32Value)
    }
}
