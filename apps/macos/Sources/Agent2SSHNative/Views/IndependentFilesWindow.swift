import AppKit
import SwiftUI

/// Each service owns a single browser. A service change closes the previous
/// browser, so a selection never silently migrates to a new service.
@MainActor @Observable
final class IndependentFilesWindow: NSObject, NSWindowDelegate {
    @ObservationIgnored private var window: NSWindow?
    private(set) var transfer: BrowserStreamTransfer?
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
        if let window { window.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = L("文件管理") + " · " + (workspace.remoteServiceName ?? L("本机服务"))
        window.minSize = NSSize(width: 820, height: 470)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserContent(workspace: workspace).nativeAppTheme())
        window.delegate = self
        self.window = window
        window.center()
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
              let scope = workspace.browserRecoveryScope else {
            throw DaemonError(message: L("此服务未就绪或不支持独立文件传输，请核对服务和主机后重试。"))
        }
        let (daemon, _) = try workspace.managementService(true, revision: revision)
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
        item.connect(daemon, revision: revision, route: RemoteEditorRoutePayload(route: route),
                     capabilities: workspace.hostCapabilities, scope: scope)
    }

    func dismiss() {
        let item = transfer
        transfer = nil
        item?.stop()
    }

    func close() {
        dismiss()
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { transfer == nil }

    func windowWillClose(_ notification: Notification) {
        dismiss()
        completedLocation = nil
        window?.contentView = nil
        window = nil
    }
}

private struct BrowserContent: View {
    let workspace: Workspace

    var body: some View {
        let owner = workspace.fileBrowser
        IndependentFilesView(workspace: workspace)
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
    @ObservationIgnored private var network: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?

    init(host: String, plan: FileTransferPlan?, refresh: @escaping () -> Void) {
        self.host = host
        self.plan = plan
        self.refresh = refresh
    }

    func connect(_ daemon: Daemon, revision: UUID, route: RemoteEditorRoutePayload,
                 capabilities: Set<String>, scope: StreamRecoveryScope) {
        guard listener == nil else { return }
        struct Reply: Decodable {
            let type: String
            let id: UUID?
            let host: String?
            let hostKey: String?
        }
        listener = Task { [weak self] in
            guard let self else { return }
            do {
                let request = try await daemon.fileAttachmentRequest(host: host, revision: revision, route: route)
                try Task.checkCancellation()
                let session = Daemon.session(requestTimeout: 30)
                network = session
                let ws = session.webSocketTask(with: request)
                socket = ws
                ws.resume()
                guard case let .string(text) = try await ws.receive() else { throw RemoteClientFile.invalidReply }
                let reply = try Daemon.decode(Reply.self, from: Data(text.utf8))
                guard reply.type == "files", let id = reply.id, reply.host == host, let key = reply.hostKey,
                      !key.isEmpty else { throw RemoteClientFile.invalidReply }
                try Task.checkCancellation()
                let api = TerminalFileAPI(daemon: daemon, revision: revision, terminal: id,
                    capabilities: capabilities, remoteHost: host, expectedRoute: route, recoveryScope: scope)
                guard api.supportsDirectoryCopy else { throw FileDraftRecoveryError.unavailable }
                files.bind(api, hostKey: key)
                if let plan { files.previewBrowserTransfer(plan, host: host) }
                _ = try await ws.receive()
                throw RemoteClientFile.invalidReply
            } catch {
                if !Task.isCancelled {
                    problem = L("独立文件连接已中断，请重新核对服务和目录。") + " " + error.localizedDescription
                    files.disconnect()
                    network?.invalidateAndCancel()
                }
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        socket?.cancel(with: .goingAway, reason: nil)
        network?.invalidateAndCancel()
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
                Text(plan.source + " → " + plan.destination).textSelection(.enabled)
            } else if files.connected {
                TerminalDirectoryRecoveryView(files: files)
            }
            if let issue = transfer.problem { Text(issue).foregroundStyle(.orange) }
            if let preview = files.directoryPreview {
                DirectoryTransferPreviewView(preview: preview, confirm: files.confirmDirectoryTransfer,
                                             cancel: { files.cancelDirectoryPreview(); owner.dismiss() })
            } else {
                if let task = files.task {
                    Text(task.stateLabel).accessibilityIdentifier("browser-stream-state")
                }
                if let status = files.status { Text(status).textSelection(.enabled) }
                if let progress = files.progress {
                    ProgressView(value: Double(progress.bytes), total: Double(max(1, progress.total ?? 0)))
                } else if files.running || (transfer.problem == nil && !files.connected) {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    if files.canContinueDirectory {
                        Button(L("核对并继续")) { files.continueDirectoryTransfer() }
                    }
                    Spacer()
                    if files.transferring {
                        Button(L("取消传输")) { files.cancelTransfer() }.disabled(files.stopping)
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
