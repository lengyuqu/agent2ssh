import AppKit
import SwiftUI

/// Registry-bound transfers use a file-only attachment, so closing the queue
/// window or switching terminal tabs does not stop the current copy.
@MainActor @Observable
final class BackgroundFileTransfers {
    private(set) var transfer: BrowserStreamTransfer?
    var parallel = false
    @ObservationIgnored private var window: NSWindow?

    static func available(_ workspace: Workspace) -> Bool {
        workspace.isPresentedService && workspace.remoteServiceName != nil &&
            workspace.supportsShared("sftp.browser.attach") &&
            workspace.supportsShared("sftp.terminal.client_directory") &&
            workspace.supportsShared(RemoteStreamFiles.capability) &&
            workspace.supportsShared(RemoteStreamFiles.recoveryCapability) &&
            workspace.browserRecoveryScope != nil && workspace.directoryQueueRecovery.profile != nil
    }

    var active: Bool {
        guard let transfer else { return false }
        return transfer.files.running || (!transfer.files.connected && transfer.problem == nil)
    }

    var canPrepare: Bool { !active && transfer?.files.directoryPreview == nil }

    func prepare(_ plan: FileTransferPlan, scope: RemoteTerminalFileScope, workspace: Workspace,
                 refresh: @escaping () -> Void) throws {
        guard Self.available(workspace), scope.isCurrent(in: workspace) else { throw DirectoryQueueIssue.stale }
        guard canPrepare else { throw DaemonError(message: L("请先完成或取消当前后台传输。")) }
        let item = BrowserStreamTransfer(host: scope.route.host.name, plan: plan, refresh: {})
        item.files.configureBackground(concurrency: parallel ? 3 : 1, targetIsCurrent: { [weak workspace] in
            guard let workspace else { return false }
            return scope.isCurrent(in: workspace) && workspace.matchesDirectoryQueueProfile
        }, refresh: refresh)
        item.files.bindDirectoryRecovery(workspace.directoryQueueRecovery, host: scope.route.host.name,
            routeDigest: FileDraftRecord.routeSHA256(scope.route), instance: workspace.directoryQueueInstance) { [weak workspace] in
                guard let workspace, scope.isCurrent(in: workspace),
                      workspace.matchesDirectoryQueueProfile else { throw DirectoryQueueIssue.stale }
                try await workspace.verifySharedHostRoutes([scope.route], revision: scope.revision, strict: true)
                guard scope.isCurrent(in: workspace) else { throw DirectoryQueueIssue.stale }
                return FileDraftRecord.routeSHA256(scope.route)
            }
        transfer?.stop()
        transfer = item
        show(workspace)
        item.connect(workspace: workspace, revision: scope.revision, route: scope.route)
    }

    func show(_ workspace: Workspace) {
        guard workspace.isPresentedService, transfer != nil else { return }
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 510),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = L("后台文件传输") + " · " + (workspace.remoteServiceName ?? "")
        window.identifier = NSUserInterfaceItemIdentifier("file-background-queue-window")
        window.setAccessibilityIdentifier("file-background-queue-window")
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 440, height: 380)
        window.contentView = NSHostingView(rootView: BackgroundFileQueue(owner: self, workspace: workspace).nativeAppTheme())
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func discardPreview() {
        guard let transfer, !transfer.files.running, transfer.files.directoryPreview != nil else { return }
        // Preserve the current preview and its conflict choices when the user
        // only hides the window. This action explicitly ends the preview.
        transfer.files.cancelDirectoryPreview()
        stop()
    }

    func stop() {
        transfer?.stop()
        transfer = nil
        let previous = window
        window = nil
        previous?.contentView = nil
        previous?.close()
    }
}

private struct BackgroundFileQueue: View {
    let owner: BackgroundFileTransfers
    let workspace: Workspace

    var body: some View {
        if let transfer = owner.transfer {
            content(transfer)
                .id(transfer.id)
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("file-background-queue")
        }
    }

    private func content(_ transfer: BrowserStreamTransfer) -> some View {
        let files = transfer.files
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(L("后台文件传输")).font(.title2.bold())
                Spacer()
                if let plan = transfer.plan {
                    Text(plan.label + " · " + transfer.host)
                        .lineLimit(1).truncationMode(.middle).help(transfer.host)
                        .accessibilityIdentifier("file-background-target")
                }
                Text(files.directoryConcurrency > 1 ? L("并行传输") : L("串行传输")).foregroundStyle(.secondary)
            }
            if let plan = transfer.plan {
                TransferQueuePlanPaths(plan: plan, host: transfer.host, identifier: "file-background-paths")
            }
            if let problem = transfer.problem {
                Text(problem).foregroundStyle(.orange).textSelection(.enabled)
                    .accessibilityIdentifier("file-background-error")
            }
            if let preview = files.directoryPreview {
                DirectoryTransferPreviewView(preview: preview, confirm: { choices in
                    guard workspace.isPresentedService else { return }
                    files.confirmDirectoryTransfer(choices)
                }, cancel: owner.discardPreview)
                .id(preview.id)
            } else {
                if let task = files.task {
                    let queue = TransferQueuePresentation(task: task, directoryRun: files.directoryRun)
                    HStack {
                        Text(task.summary).lineLimit(1).truncationMode(.middle)
                            .accessibilityIdentifier("file-background-summary")
                        Spacer(minLength: 4)
                        TerminalTransferDetailsButton(task: task, identifier: "file-background-details", queue: queue)
                    }
                    TransferQueueHeading(queue: queue, stopping: files.stopping, identifier: "file-background-state")
                    TransferQueueRows(queue: queue, identifier: "file-background").id(task.id)
                } else {
                    if !owner.active {
                        Text(L("暂无文件传输记录")).foregroundStyle(.secondary)
                            .accessibilityIdentifier("file-background-empty")
                    }
                    Spacer(minLength: 0)
                }
                if let status = files.status {
                    Text(status).font(.caption).foregroundStyle(files.failed ? .orange : .secondary)
                        .textSelection(.enabled).accessibilityIdentifier("file-background-status")
                }
                HStack {
                    if owner.active && files.task == nil { ProgressView().controlSize(.small) }
                    Spacer()
                    if files.transferring {
                        Button(files.stopping ? L("正在取消…") : L("取消传输")) { files.cancelTransfer() }
                            .disabled(files.stopping)
                            .accessibilityIdentifier("file-background-cancel")
                    } else if files.canContinueDirectory {
                        Button(L("核对并继续")) {
                            guard workspace.isPresentedService else { return }
                            files.continueDirectoryTransfer()
                        }
                        .accessibilityIdentifier("file-background-continue")
                    }
                }
            }
        }
    }
}
