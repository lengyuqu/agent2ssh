import AppKit
import SwiftUI

/// Each service owns a single browser. A service change closes the previous
/// browser, so a selection never silently migrates to a new service.
@MainActor @Observable
final class IndependentFilesWindow: NSObject, NSWindowDelegate {
    @ObservationIgnored private var window: NSWindow?
    @ObservationIgnored private var placement: AuxiliaryWindowPlacement?
    @ObservationIgnored private var left: IndependentFilePaneModel?
    @ObservationIgnored private var right: IndependentFilePaneModel?
    private(set) var targetError: String?
    private(set) var paletteLocation: RemotePaletteFileLocation?
    private(set) var transfer: BrowserStreamTransfer?
    private(set) var editor: RemoteDraftModel?
    private(set) var openingEditor = false
    @ObservationIgnored private var editorPane: UUID?
    @ObservationIgnored private var editorLink: BrowserFileLink?
    @ObservationIgnored private var editorOpenTicket = UUID()

    func edit(workspace: Workspace, pane: IndependentFilePaneModel, location: IndependentFilePaneModel.Location,
              endpoint: ManagedFileEndpoint, entry: FileEntry) async throws {
        guard window != nil, editor == nil, !openingEditor,
              entry.kind == .regular, FilePath.validName(entry.name) else { return }
        let directory = pane.directory
        let path = FilePath.join(directory, entry.name)
        guard path.hasPrefix("/") else { throw IndependentFileAPI.directoryChanged }
        let ticket = editorOpenTicket
        openingEditor = true
        editorPane = pane.id
        defer {
            if editorOpenTicket == ticket {
                openingEditor = false
                if editor == nil {
                    editorLink?.close()
                    editorLink = nil
                    editorPane = nil
                }
            }
        }

        if let route = endpoint.route {
            guard let revision = location.binding.revision else { throw IndependentFileAPI.unavailable }
            let link: BrowserFileLink?
            let attachment: UUID?
            if workspace.remoteServiceName != nil {
                let connection = BrowserFileLink()
                editorLink = connection
                let api = try await connection.open(workspace: workspace, route: route, revision: revision)
                link = connection
                attachment = api.terminal
            } else {
                link = nil
                attachment = nil
            }
            guard window != nil, editorOpenTicket == ticket, pane.currentLocation == location,
                  pane.selectedFile?.id == entry.id else { throw IndependentFileAPI.directoryChanged }
            let target = RemoteEditorTarget(paneID: pane.id, attachmentID: attachment,
                originTitle: L("文件管理"), host: route.host.name, path: path, name: entry.name,
                revision: revision, route: route, daemonInstanceID: workspace.daemonHealth?.instanceId,
                serviceBinding: location.binding.serviceBinding)
            editor = workspace.remoteEditors.openBrowserDraft(remote: target) { [weak self, weak pane, weak link] in
                guard let self, let pane, self.window != nil, self.editorOpenTicket == ticket,
                      pane.binding == location.binding else { return false }
                return attachment == nil || link?.isConnected == true
            }
        } else {
            let target = LocalEditorTarget(paneID: pane.id, originTitle: L("文件管理"),
                                           url: URL(fileURLWithPath: path))
            editor = workspace.remoteEditors.openBrowserDraft(local: target, originAlive: { [weak self] in
                self?.window != nil
            }, refresh: { [weak pane] savedDirectory in
                if pane?.currentLocation == location, Data(savedDirectory.path.utf8) == location.directory {
                    pane?.refresh()
                }
            })
        }
    }

    func invalidateEditorLink(paneID: UUID) {
        guard editorPane == paneID else { return }
        editorOpenTicket = UUID()
        openingEditor = false
        editorLink?.close()
        editorLink = nil
        editorPane = nil
    }

    func editorDidClose(_ id: UUID) {
        guard editor?.id == id else { return }
        if let pane = editorPane { invalidateEditorLink(paneID: pane) }
        editor = nil
    }

    func revealEditor(_ draft: RemoteDraftModel, workspace: Workspace) {
        guard editor == nil || editor?.id == draft.id else { return }
        editor = draft
        open(workspace)
        draft.focusText()
    }

    /// Only the visible destination on this workspace is refreshed. The
    /// source selection and another directory opened meanwhile stay intact.
    private(set) var completedBatch = UUID()
    @ObservationIgnored private var completedLocation: (Data, RemoteEditorRoutePayload?)?

    func completed(_ plan: ManagedFileBatchPlan) {
        guard window != nil else { return }
        completedLocation = (Data(plan.destinationDirectory.utf8), plan.destination.route.map(RemoteEditorRoutePayload.init))
        completedBatch = UUID()
    }

    func refreshDestination(_ pane: IndependentFilePaneModel) {
        guard let (path, route) = completedLocation, !pane.busy,
              pane.currentLocation != nil, let endpoint = pane.endpoint,
              Data(pane.directory.utf8) == path,
              endpoint.route.map(RemoteEditorRoutePayload.init) == route else { return }
        pane.refresh()
    }
    var transferring: Bool { transfer?.files.transferring == true }

    func open(_ workspace: Workspace) {
        guard workspace.fileBrowser === self else { return }
        if let window { window.makeKeyAndOrderFront(nil); return }
        show(workspace, target: IndependentFileHostTarget.selected(in: workspace))
    }

    func open(_ workspace: Workspace, host: String) {
        open(workspace, target: IndependentFileHostTarget(workspace: workspace, alias: host))
    }

    func openFromPalette(_ workspace: Workspace, host: String, path: String?,
                         transfer: RemotePaletteFileLocation.Transfer?) {
        guard workspace.fileBrowser === self, workspace.isPresentedService else { return }
        let target = IndependentFileHostTarget(workspace: workspace, alias: host)
        if let issue = targetIssue(target, workspace: workspace) {
            refuse(issue, workspace: workspace)
            return
        }
        if window != nil, self.transfer != nil || editor != nil || openingEditor
            || right?.busy == true || left?.busy == true || workspace.sharedFiles.hasBrowserBatchPreview
            || NativeKeyboardInput.hasMarkedText(window?.firstResponder) {
            refuse(L("请先处理当前文件草稿，再使用命令面板导航。"), workspace: workspace)
            return
        }
        if transfer != nil, let left, left.choice != .local {
            guard selectEndpoint(.local, host: nil, in: left) else { return }
        }
        open(workspace, target: target)
        guard right?.hostTarget == target else { return }
        if path != nil || transfer != nil {
            paletteLocation = .init(target: target, path: path, transfer: transfer, scope: RemotePaletteScope(workspace))
        } else {
            paletteLocation = nil
        }
    }

    func clearPaletteLocation() { paletteLocation = nil }

    func open(_ workspace: Workspace, target: IndependentFileHostTarget) {
        guard workspace.fileBrowser === self else { return }
        if let issue = targetIssue(target, workspace: workspace) {
            refuse(issue, workspace: workspace)
            window?.makeKeyAndOrderFront(nil)
            return
        }
        if let window, let right {
            let accepted = selectEndpoint(.host(target.alias), host: target, in: right)
            window.makeKeyAndOrderFront(nil)
            if !accepted { return }
        } else {
            show(workspace, target: target)
        }
        workspace.selected = target.alias
    }

    @discardableResult
    func selectEndpoint(_ choice: IndependentFilePaneModel.EndpointChoice, host: IndependentFileHostTarget?,
                        in pane: IndependentFilePaneModel) -> Bool {
        let workspace = pane.workspace
        guard (pane === left || pane === right), workspace.fileBrowser === self else { return false }
        if case let .host(alias) = choice {
            guard let host, host.alias == alias else {
                return refuse(IndependentFileHostTarget(workspace: workspace, alias: alias).unavailableMessage,
                              workspace: workspace)
            }
            if let issue = targetIssue(host, workspace: workspace) {
                return refuse(issue, workspace: workspace)
            }
        }
        if pane.choice == choice, pane.hostTarget == host {
            targetError = nil
            return true
        }
        guard canChangeEndpoints(workspace) else { return false }
        if let host { pane.selectHost(host) }
        else { pane.selectLocal() }
        targetError = nil
        return true
    }

    @discardableResult
    func swapEndpoints(left: IndependentFilePaneModel, right: IndependentFilePaneModel) -> Bool {
        let workspace = left.workspace
        guard left === self.left, right === self.right, workspace.fileBrowser === self else { return false }
        if let issue = left.swapIssue(with: right) { return refuse(issue.message, workspace: workspace) }
        guard canChangeEndpoints(workspace), left.swapEndpoints(with: right) else { return false }
        paletteLocation = nil
        targetError = nil
        return true
    }

    private func canChangeEndpoints(_ workspace: Workspace) -> Bool {
        if transfer != nil || workspace.sharedFiles.hasBrowserBatchPreview ||
            workspace.managedFileBatches.runs.contains(where: { $0.running || $0.activeCount > 0 }) {
            return refuse(L("请先处理文件传输或传输预览，再切换文件端点。"), workspace: workspace)
        }
        if left?.busy == true || right?.busy == true || openingEditor {
            return refuse(L("请等待当前文件操作完成，再切换文件端点。"), workspace: workspace)
        }
        if let editor {
            guard !editor.needsRecoveryDecision, !editor.isSaving, editor.requestClose() else {
                editor.focusText()
                return refuse(L("请先保存或关闭当前文件草稿，再切换文件端点。"), workspace: workspace)
            }
        }
        return true
    }

    private func targetIssue(_ target: IndependentFileHostTarget, workspace: Workspace) -> String? {
        guard target.resolve(in: workspace) != nil else { return target.unavailableMessage }
        guard workspace.isPresentedService,
              IndependentFileAPI.listingAvailable(workspace) else {
            return IndependentFileAPI.unavailable.localizedDescription
        }
        return nil
    }

    @discardableResult
    private func refuse(_ issue: String, workspace: Workspace) -> Bool {
        if window != nil { targetError = issue }
        if window == nil || transfer != nil { workspace.noteError(issue) }
        return false
    }

    private func show(_ workspace: Workspace, target: IndependentFileHostTarget?) {
        let left = IndependentFilePaneModel(workspace: workspace)
        let right = IndependentFilePaneModel(workspace: workspace, host: target)
        self.left = left
        self.right = right
        targetError = nil
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("文件管理") + " · " + (workspace.remoteServiceName ?? L("本机服务"))
        window.minSize = NSSize(width: 820, height: 470)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserContent(workspace: workspace, left: left, right: right).nativeAppTheme())
        window.delegate = self
        self.window = window
        placement = AuxiliaryWindowPlacement(window: window, kind: .files)
        window.makeKeyAndOrderFront(nil)
    }

    func preview(workspace: Workspace, source: ManagedFileBatchSource, destination: ManagedFileEndpoint,
                 path: String, refresh: @escaping () -> Void) throws {
        guard (source.endpoint.route == nil) != (destination.route == nil),
              let route = source.endpoint.route ?? destination.route else { throw DirectoryQueueIssue.stale }
        let plan = FileTransferPlan(direction: source.endpoint.route == nil ? .local : .remote,
                                    source: source.directory, destination: path, entries: source.entries,
                                    replacing: [], sourceRoots: source.sourceRoots)
        try attach(workspace: workspace, route: route, revision: source.revision, plan: plan, refresh: refresh)
    }

    func inspect(workspace: Workspace, queue: SavedDirectoryQueue, refresh: @escaping () -> Void) throws {
        guard case let .terminal(saved) = queue.record.plan,
              let revision = workspace.hostRevision, let route = workspace.sharedHostRoute(saved.host),
              FileDraftRecord.routeSHA256(route) == saved.routeDigest else { throw DirectoryQueueIssue.stale }
        try attach(workspace: workspace, route: route, revision: revision, plan: nil, refresh: refresh)
    }

    private func attach(workspace: Workspace, route: SharedHostRoute, revision: UUID, plan: FileTransferPlan?,
                        refresh: @escaping () -> Void) throws {
        guard transfer == nil, workspace.remoteServiceName != nil, workspace.available,
              revision == workspace.hostRevision, workspace.matchesDirectoryQueueProfile,
              workspace.sharedHostRoute(route.host.name).map(RemoteEditorRoutePayload.init) == RemoteEditorRoutePayload(route: route),
              workspace.supportsShared("sftp.browser.attach"),
              workspace.supportsShared("sftp.terminal.client_directory"),
              workspace.browserRecoveryScope != nil else {
            throw DaemonError(message: L("此服务未就绪或不支持独立文件传输，请核对服务和主机后重试。"))
        }
        let item = BrowserStreamTransfer(host: route.host.name, plan: plan, refresh: refresh)
        let name = route.host.name
        item.files.bindDirectoryRecovery(workspace.directoryQueueRecovery, host: name,
            routeDigest: FileDraftRecord.routeSHA256(route), instance: workspace.directoryQueueInstance) { [weak workspace] in
                guard let workspace, workspace.hostRevision == revision, workspace.matchesDirectoryQueueProfile,
                      let refreshed = workspace.sharedHostRoute(name) else { throw DirectoryQueueIssue.stale }
                try await workspace.verifySharedHostRoutes([refreshed], revision: revision, strict: true)
                return FileDraftRecord.routeSHA256(refreshed)
            }
        transfer = item
        item.connect(workspace: workspace, revision: revision, route: route)
    }

    func dismiss() {
        let item = transfer
        transfer = nil
        item?.stop()
    }

    func prepareToLeave(_ workspace: Workspace) -> Bool {
        guard let editor, editor.needsRecoveryDecision || editor.isSaving else { return true }
        revealEditor(editor, workspace: workspace)
        if editor.diffPresented { editor.dismissDiff() }
        return editor.requestClose()
    }

    func close() {
        dismiss()
        if let editor, !editor.needsRecoveryDecision, !editor.isSaving { _ = editor.requestClose() }
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard transfer == nil else { return false }
        if let editor {
            if editor.diffPresented { editor.dismissDiff() }
            if !editor.requestClose() { return false }
        }
        return true
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { placement?.finishFullScreenTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { placement?.finishFullScreenTransition() }

    func windowWillClose(_ notification: Notification) {
        placement?.close()
        placement = nil
        if let pane = editorPane { invalidateEditorLink(paneID: pane) }
        dismiss()
        completedLocation = nil
        window?.contentView = nil
        window = nil
        left = nil
        right = nil
        targetError = nil
        paletteLocation = nil
    }
}

struct RemotePaletteFileLocation: Equatable {
    enum Transfer: Equatable { case upload, download }
    let target: IndependentFileHostTarget
    let path: String?
    let transfer: Transfer?
    let scope: RemotePaletteScope

    var directory: String? {
        path.map { transfer == .download ? FilePath.parent($0) : $0 }
    }

    @MainActor
    func isCurrent(_ pane: IndependentFilePaneModel) -> Bool {
        scope.matches(pane.workspace) && pane.hostTarget == target && target.resolve(in: pane.workspace) != nil
    }

    @MainActor
    func intent(left: IndependentFilePaneModel, right: IndependentFilePaneModel) -> IndependentFileTransferIntent? {
        guard isCurrent(right), left.choice == .local, let transfer else { return nil }
        if let directory, !right.directory.utf8.elementsEqual(directory.utf8) { return nil }
        switch transfer {
        case .upload:
            return IndependentFileTransferIntent(from: left, to: right, includingAppended: true)
        case .download:
            let matches = path.map { path in
                right.visibleEntries.filter { FilePath.join(right.directory, $0.name).utf8.elementsEqual(path.utf8) }
            }
            if let matches, matches.count != 1 { return nil }
            return IndependentFileTransferIntent(from: right, to: left, entries: matches)
        }
    }
}

private struct BrowserContent: View {
    let workspace: Workspace
    let left: IndependentFilePaneModel
    let right: IndependentFilePaneModel

    var body: some View {
        let owner = workspace.fileBrowser
        VStack(spacing: 0) {
            if let issue = owner.targetError {
                Text(issue).font(.callout).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                    .accessibilityIdentifier("independent-files-target-error")
            }
            ZStack {
                IndependentFilesView(workspace: workspace, left: left, right: right)
                    .opacity(owner.editor == nil ? 1 : 0)
                    .allowsHitTesting(owner.editor == nil)
                    .accessibilityHidden(owner.editor != nil)
                if let editor = owner.editor {
                    RemoteEditorView(model: editor, previewAllowed: false, onPreview: nil, onDownload: nil,
                                     recoveryStore: workspace.remoteEditors)
                        .id(editor.id)
                        .accessibilityIdentifier("independent-file-editor")
                }
            }
        }
            .sheet(item: Binding(get: { owner.transfer }, set: { if $0 == nil { owner.dismiss() } })) { transfer in
                BrowserStreamSheet(transfer: transfer, owner: owner)
                    .interactiveDismissDisabled()
            }
    }
}

/// The WebSocket carries only the attachment identity and its lifetime.
/// Bytes use the same bounded SFTP APIs as the terminal file panel.
@MainActor @Observable
final class BrowserStreamTransfer: Identifiable {
    let id = UUID()
    let files = TerminalFiles()
    let host: String
    let plan: FileTransferPlan?
    private(set) var problem: String?
    @ObservationIgnored private let refresh: () -> Void
    @ObservationIgnored private var listener: Task<Void, Never>?
    private let link = BrowserFileLink()

    init(host: String, plan: FileTransferPlan?, refresh: @escaping () -> Void) {
        self.host = host
        self.plan = plan
        self.refresh = refresh
    }

    func connect(workspace: Workspace, revision: UUID, route: SharedHostRoute) {
        guard listener == nil else { return }
        link.onDisconnect = { [weak self] in
            self?.problem = L("独立文件连接已中断，请重新核对服务和目录。")
            self?.files.disconnect()
        }
        listener = Task { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            do {
                let api = try await link.open(workspace: workspace, route: route, revision: revision)
                guard api.supportsDirectoryCopy, let key = link.hostKey else {
                    throw FileDraftRecoveryError.unavailable
                }
                try Task.checkCancellation()
                files.bind(api, hostKey: key)
                if let plan { files.previewBrowserTransfer(plan, host: host) }
            } catch {
                if !Task.isCancelled {
                    problem = L("独立文件连接已中断，请重新核对服务和目录。") + " " + error.localizedDescription
                    files.disconnect()
                    link.close()
                }
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        link.close()
        files.disconnect()
        refresh()
    }
}

private struct BrowserStreamSheet: View {
    let transfer: BrowserStreamTransfer
    let owner: IndependentFilesWindow

    var body: some View {
        let files = transfer.files
        VStack(alignment: .leading, spacing: 10) {
            Text("SFTP · " + transfer.host).font(.title3)
            if let plan = transfer.plan {
                TransferQueuePlanPaths(plan: plan, host: transfer.host, identifier: "browser-stream-paths")
            } else if files.connected {
                TerminalDirectoryRecoveryView(files: files)
            }
            if let issue = transfer.problem { Text(issue).foregroundStyle(.orange) }
            if let preview = files.directoryPreview {
                DirectoryTransferPreviewView(preview: preview, confirm: files.confirmDirectoryTransfer,
                                             cancel: { files.cancelDirectoryPreview(); owner.dismiss() })
            } else {
                if let task = files.task {
                    let queue = TransferQueuePresentation(task: task, directoryRun: files.directoryRun)
                    TransferQueueHeading(queue: queue, stopping: files.stopping, identifier: "browser-stream-state")
                    TransferQueueRows(queue: queue, identifier: "browser-stream")
                        .id(task.id)
                        .frame(maxHeight: 260, alignment: .topLeading)
                }
                if let status = files.status { Text(status).textSelection(.enabled) }
                if files.task == nil {
                    if let progress = files.progress, let total = progress.total, total > 0 {
                        ProgressView(value: Double(min(progress.bytes, total)), total: Double(total))
                    } else if files.running || (transfer.problem == nil && !files.connected) {
                        ProgressView().controlSize(.small)
                    }
                }
                HStack {
                    if files.canContinueDirectory {
                        Button(L("核对并继续")) { files.continueDirectoryTransfer() }
                            .accessibilityIdentifier("browser-stream-continue")
                    }
                    Spacer()
                    if files.transferring {
                        Button(files.stopping ? L("正在取消…") : L("取消传输")) { files.cancelTransfer() }
                            .disabled(files.stopping)
                            .accessibilityIdentifier("browser-stream-cancel")
                    } else {
                        Button(L("关闭")) { owner.dismiss() }.accessibilityIdentifier("browser-stream-close")
                    }
                }
            }
        }
        .padding(16).frame(width: 620)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("independent-stream-transfer")
    }
}
