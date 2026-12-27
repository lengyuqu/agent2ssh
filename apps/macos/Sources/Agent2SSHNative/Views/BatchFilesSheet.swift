import AppKit
import Observation
import SwiftUI

struct BatchFileSelection: Identifiable {
    let id = UUID()
    let route: SharedHostRoute
    let revision: UUID
    let directory: String
    let entries: [FileEntry]
    var host: String { route.host.name }
}

@MainActor @Observable
final class BatchFilesModel {
    let workspace: Workspace
    let selection: BatchFileSelection
    private let refresh: () -> Void
    var action = "stat"
    private(set) var id: UUID?
    private(set) var report: SFTPBatchReport?
    private(set) var busy = false
    private(set) var error: String?

    init(workspace: Workspace, selection: BatchFileSelection, refresh: @escaping () -> Void) {
        self.workspace = workspace
        self.selection = selection
        self.refresh = refresh
    }

    var canStart: Bool {
        !busy && id == nil && workspace.hostRevision == selection.revision &&
            workspace.supportsShared("sftp.batch") &&
            selection.route.matches(hosts: workspace.hosts, proxies: workspace.proxies)
    }

    var canQuery: Bool {
        !busy && id != nil && workspace.hostRevision == selection.revision && workspace.supportsShared("sftp.batch")
    }

    func start() async {
        guard canStart else { return }
        let selectedAction = action
        busy = true
        error = nil
        defer { busy = false; refresh() }
        do {
            try await workspace.verifySharedHostRoutes([selection.route], revision: selection.revision)
            // A failed verification never reserves a new batch ID.
            guard workspace.hostRevision == selection.revision else { return }
            let batchId = UUID()
            id = batchId
            let items = selection.entries.map { entry in
                let path = FilePath.join(selection.directory, entry.name)
                switch selectedAction {
                case "delete":
                    return SFTPBatchRequest.Item(host: selection.host, operation: entry.isDirectory ? "rm-rf" : "rm", path: path)
                case "checksum":
                    return SFTPBatchRequest.Item(host: selection.host, operation: "file", path: path, action: "checksum")
                case "read":
                    return SFTPBatchRequest.Item(host: selection.host, operation: "read", path: path, maxBytes: 32768)
                default:
                    return SFTPBatchRequest.Item(host: selection.host, operation: "stat", path: path)
                }
            }
            report = try await workspace.sharedPost(SFTPBatchReport.self, "/sftp/batch",
                capability: "sftp.batch", revision: selection.revision,
                body: SFTPBatchRequest(batchId: batchId, items: items), timeout: 600)
        } catch { self.error = error.localizedDescription }
    }

    func query() async {
        guard let id, canQuery else { return }
        busy = true
        defer { busy = false; refresh() }
        do {
            report = try await workspace.sharedGet(SFTPBatchReport.self, "/sftp/batch/" + id.uuidString,
                capability: "sftp.batch", revision: selection.revision)
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

/// Separate windows keep the main approval sidebar usable while the daemon
/// waits for authorization. The batch window retains its receipt until the
/// operation finishes; an explicit query can recover a lost reply.
@MainActor
final class SharedFileWindows: NSObject, NSWindowDelegate {
    private var batches: [NSWindow: BatchFilesModel] = [:]
    private var selectedBatches: [NSWindow: OrderedSFTPBatchModel] = [:]
    private var transfers: Set<NSWindow> = []
    private var browserBatchPreviews: Set<NSWindow> = []
    var hasBrowserBatchPreview: Bool { !browserBatchPreviews.isEmpty }
    var submittingSelectedBatch: Bool { selectedBatches.values.contains { $0.busy } }

    @discardableResult
    func openBatch(workspace: Workspace, selection: BatchFileSelection, refresh: @escaping () -> Void) -> BatchFilesModel {
        let model = BatchFilesModel(workspace: workspace, selection: selection, refresh: refresh)
        let window = makeWindow(title: L("远程文件批处理"), width: 620, height: 510)
        window.contentView = NSHostingView(rootView: BatchFilesSheet(model: model) { [weak window] in window?.performClose(nil) }.nativeAppTheme())
        batches[window] = model
        window.makeKeyAndOrderFront(nil)
        return model
    }

    func openSelectedBatch(workspace: Workspace, selection: OrderedSFTPSelection, refresh: @escaping () -> Void) {
        let model = OrderedSFTPBatchModel(workspace: workspace, host: nil, selection: selection,
                                          refreshSelection: refresh)
        guard model.canStart else { return }
        let window = makeWindow(title: L("有序文件批处理"), width: 830, height: 690)
        window.identifier = NSUserInterfaceItemIdentifier("sftp-ordered-batch-window")
        window.setAccessibilityIdentifier("sftp-ordered-batch-window")
        window.contentView = NSHostingView(rootView: OrderedSFTPBatchWindow(model: model).nativeAppTheme())
        selectedBatches[window] = model
        window.makeKeyAndOrderFront(nil)
    }

    func openTransfer(workspace: Workspace, submission: ManagedTransferSubmission) {
        let window = makeWindow(title: L("文件传输"), width: 660, height: 520)
        window.contentView = NSHostingView(rootView: ManagedTransfersView(workspace: workspace, submission: submission).nativeAppTheme())
        transfers.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    func openTransferHistory(workspace: Workspace, remoteSource: ManagedFileBatchSource? = nil) {
        let window = makeWindow(title: L("文件传输"), width: 680, height: 620)
        window.contentView = NSHostingView(rootView: ManagedTransfersView(workspace: workspace, remoteSource: remoteSource).nativeAppTheme())
        transfers.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    func openTransferBatch(workspace: Workspace, plan: ManagedFileBatchPlan, fromBrowser: Bool = false) {
        let window = makeWindow(title: L("文件传输"), width: 680, height: 620)
        if fromBrowser { browserBatchPreviews.insert(window) }
        window.contentView = NSHostingView(rootView: ManagedTransfersView(
            workspace: workspace, batchSubmission: plan, onBatchPreviewEnd: { [weak self, weak window] in
                if let window { self?.browserBatchPreviews.remove(window) }
            }).nativeAppTheme())
        transfers.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    func openExchange(workspace: Workspace, source: ManagedFileBatchSource) {
        let window = makeWindow(title: L("SSH 文件复制"), width: 680, height: 620)
        window.contentView = NSHostingView(rootView: CrossHostCopyView(workspace: workspace, source: source) {
            [weak window] in window?.performClose(nil)
        }.nativeAppTheme())
        transfers.insert(window)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow(title: String, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.minSize = NSSize(width: 540, height: 390)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        batches[sender]?.busy != true && selectedBatches[sender]?.busy != true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        batches.removeValue(forKey: window)
        selectedBatches.removeValue(forKey: window)
        transfers.remove(window)
        browserBatchPreviews.remove(window)
    }

    func shutdown() {
        for window in Array(batches.keys) + Array(selectedBatches.keys) + Array(transfers) { window.close() }
    }
}

struct BatchFilesSheet: View {
    @Bindable var model: BatchFilesModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("远程文件批处理")).font(.title2.bold())
            Text(model.selection.host + " · " + model.selection.route.host.address + " · " + model.selection.directory)
                .font(.caption.monospaced())
            Text(L("按当前主机配置执行，可在主窗口处理审批。")).font(.caption).foregroundStyle(.secondary)
            Picker(L("操作"), selection: $model.action) {
                Text(L("文件详情")).tag("stat")
                Text(L("读取内容")).tag("read")
                Text(L("校验 SHA-256")).tag("checksum")
                Text(L("永久删除")).tag("delete")
            }
            .disabled(model.busy || model.id != nil)
            if model.action == "delete" {
                Text(L("将永久删除以下项目及所选目录内的内容。")).foregroundStyle(.orange).font(.caption)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(model.selection.entries.enumerated()), id: \.offset) { index, entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.name).fontWeight(.medium)
                            if let row = model.report?.results.first(where: { $0.index == index }) {
                                Text(row.ok ? L("操作成功") : row.error?.text ?? "HTTP \(row.status)")
                                    .font(.caption).foregroundStyle(row.ok ? .green : .orange)
                                if let result = row.result {
                                    Text(render(result)).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            } else if model.id != nil {
                                Text(L("等待结果")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 180)
            if let id = model.id { Text(L("批次 ID \(id.uuidString)")).font(.caption.monospaced()).textSelection(.enabled) }
            if let error = model.error { Text(error).foregroundStyle(.orange).font(.caption).textSelection(.enabled) }
            if model.id == nil && !model.canStart && !model.busy {
                Text(model.workspace.available ? L("主机连接配置已变化，请重新选择目标。") : L("本地服务不可用"))
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button(L("关闭"), action: close).disabled(model.busy)
                if model.id != nil {
                    Button(L("查询批次")) { Task { await model.query() } }.disabled(!model.canQuery)
                } else {
                    Button(model.action == "delete" ? L("确认删除") : L("执行批处理")) { Task { await model.start() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canStart)
                        .accessibilityIdentifier("sftp-batch-start")
                }
                if model.busy { ProgressView().controlSize(.small) }
            }
        }
        .padding(20)
    }

    private func render(_ value: JSONValue) -> String {
        if let text = value["text"]?.stringValue { return text }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
