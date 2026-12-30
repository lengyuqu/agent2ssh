import SwiftUI
import UniformTypeIdentifiers

struct LocalTerminalPeerPanel: View {
    let session: TerminalSession
    let workspace: Workspace
    @State private var abandoning: UUID?

    var body: some View {
        let targets = LocalTerminalPeerTarget.choices(session, in: workspace)
        let peer = session.files.localPeer
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Menu {
                    ForEach(targets) { target in
                        Button(target.label) {
                            LocalTerminalPeerBinding.select(target, session: session, workspace: workspace)
                        }
                        .accessibilityIdentifier("local-peer-" + target.id)
                    }
                } label: {
                    Label(peer?.target.label ?? L("选择远端"), systemImage: "network")
                        .lineLimit(1).truncationMode(.middle)
                }
                .accessibilityIdentifier("local-peer-choose")
                .disabled(targets.isEmpty || peer?.transferring == true)
                if let peer {
                    if !peer.parked.isEmpty {
                        Menu(L("已暂存 \(peer.parked.count) 项")) {
                            ForEach(peer.parked, id: \.task.id) { parked in
                                Button(parked.task.summary + " · " + parked.task.destinationPath) {
                                    peer.restore(parked.task.id)
                                }
                                .accessibilityIdentifier("local-peer-restore-" + parked.task.fileName)
                            }
                        }
                        .disabled(peer.transferring || peer.busy)
                        .fixedSize()
                        .accessibilityIdentifier("local-peer-parked")
                    }
                    if peer.transferring {
                        Button(peer.files.stopping ? L("正在取消…") : L("暂停传输")) { peer.cancel() }
                            .disabled(peer.files.stopping)
                            .accessibilityIdentifier("local-peer-cancel")
                    } else {
                        Button(L("移除远端"), systemImage: "xmark.circle") {
                            guard session.files.localPeer === peer, !peer.transferring else { return }
                            peer.close()
                            session.files.localPeer = nil
                        }
                        .labelStyle(.iconOnly).help(L("移除远端"))
                        .accessibilityIdentifier("local-peer-disconnect")
                    }
                }
            }
            if let peer {
                content(peer).id(ObjectIdentifier(peer))
                    .peerDropTarget(peer, side: .remote)
            } else {
                Text(targets.isEmpty ? L("暂无可用的 SSH 文件目标。") : L("请选择远端传输目标。"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("local-peer-empty")
            }
            Spacer(minLength: 0)
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("local-peer-panel")
    }

    private func content(_ peer: LocalTerminalPeerBinding) -> some View {
        let files = peer.files
        let remote = files.remote
        return VStack(alignment: .leading, spacing: 4) {
            if peer.opening {
                HStack { ProgressView(); Text(L("正在连接…")) }
            } else if peer.current {
                pathBar(files, remote: remote)
                if remote.hasPathDraft && !remote.loading {
                    HStack {
                        Text(remote.error == nil ? L("回车前往，Esc 还原") : L("无法打开该目录"))
                        if remote.hasListing {
                            Button(L("返回上次目录")) { remote.returnToListedDirectory() }
                                .accessibilityIdentifier("local-peer-reset")
                            Text(remote.path).lineLimit(1).truncationMode(.middle).help(remote.path)
                        }
                        if let error = remote.error {
                            Button(L("重试")) { files.submitPath(.remote) }.help(error)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                if remote.loading {
                    ProgressView().progressViewStyle(.linear)
                } else if remote.hasListing {
                    listing(peer, remote: remote)
                }
                HStack {
                    transfer(.local, peer)
                    transfer(.remote, peer)
                    Spacer(minLength: 0)
                    if peer.busy {
                        Text(L("远端窗格正在处理文件，请稍后重试。")).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let task = files.task { queue(peer, task: task) }
            if let message = peer.issue ?? (remote.hasPathDraft ? nil : remote.error) ??
                (!peer.opening && !peer.current ? LocalTerminalPeerBinding.stale :
                    (files.failed || files.transferring ? files.status : nil)) {
                Text(message).font(.caption).lineLimit(2).help(message).textSelection(.enabled)
                    .foregroundStyle(files.transferring ? Color.secondary : .orange)
                    .accessibilityIdentifier("local-peer-status")
            }
        }
        .sheet(isPresented: Binding(get: { files.preview.request != nil }, set: { if !$0 { files.preview.close() } })) {
            if let request = files.preview.request {
                FilePreviewView(request: request, content: files.preview.content,
                                loading: files.preview.loading, detail: files.preview.detail,
                                clipboard: workspace.clipboard, reportCopy: { message, isError in
                                    if isError { workspace.noteError(message) } else { workspace.noteAction(message) }
                                }, close: { files.preview.close() })
                    .frame(width: 680, height: 420).padding()
                    .onExitCommand { files.preview.close() }
            }
        }
        .confirmationDialog(L("放弃这条续传任务？"), isPresented: Binding(
            get: { abandoning != nil }, set: { if !$0 { abandoning = nil } }
        ), presenting: abandoning) { id in
            Button(L("放弃续传"), role: .destructive) {
                guard !peer.transferring, session.files.localPeer === peer else { return }
                files.dismissTask(id)
            }
            Button(L("取消"), role: .cancel) {}
        } message: { _ in Text(L("将删除续传计划和进度记录，传输目标上的临时文件可能保留。")) }
        .sheet(item: Binding(get: { files.directoryPreview }, set: { value in
            if value == nil, !peer.checking { peer.cancelPreview() }
        })) { preview in
            DirectoryTransferPreviewView(preview: preview, confirm: { peer.confirm(preview, choices: $0) },
                                         cancel: peer.cancel, connection: peer.target.label)
                .disabled(peer.checking)
                .overlay { if peer.checking { ProgressView() } }
                .interactiveDismissDisabled(peer.checking)
        }
    }

    private func pathBar(_ files: TerminalFiles, remote: FileBrowser) -> some View {
        @Bindable var browser = remote
        return VStack(spacing: 3) {
            HStack(spacing: 4) {
                Button(L("后退"), systemImage: "chevron.left") { files.goBack(.remote) }
                    .disabled(remote.history.isEmpty || remote.loading)
                    .accessibilityIdentifier("local-peer-back")
                Button(L("前进"), systemImage: "chevron.right") { files.goForward(.remote) }
                    .disabled(remote.forwardHistory.isEmpty || remote.loading)
                    .accessibilityIdentifier("local-peer-forward")
                TextField(L("筛选名称"), text: $browser.filter)
                    .accessibilityIdentifier("local-peer-filter")
                Menu(remote.sort.key.label + remote.sort.direction.indicator) {
                    ForEach(FileSortKey.allCases, id: \.self) { key in
                        Button(key.label) { remote.sort = remote.sort.toggling(key) }
                    }
                }.fixedSize().accessibilityIdentifier("local-peer-sort")
                Button(L("预览"), systemImage: "eye") {
                    if let entry = remote.selectedFile { files.previewFile(.remote, entry: entry) }
                }
                .disabled(remote.selectedFile == nil || !remote.settled || remote.error != nil || files.transferring)
                .accessibilityIdentifier("local-peer-preview")
            }
            HStack(spacing: 5) {
                Button(L("上级目录"), systemImage: "arrow.up") {
                    files.navigate(.remote, FilePath.parent(remote.path))
                }
                .disabled(!remote.hasListing || remote.path == "/")
                .accessibilityIdentifier("local-peer-parent")
                TextField(L("远端目录"), text: $browser.draft)
                    .onSubmit { files.submitPath(.remote) }
                    .onKeyPress(.escape) {
                        guard remote.hasListing, remote.hasPathDraft,
                              !NativeKeyboardInput.hasMarkedText(NSApp.keyWindow?.firstResponder) else { return .ignored }
                        remote.returnToListedDirectory()
                        return .handled
                    }
                    .accessibilityIdentifier("local-peer-path")
                Toggle(L("显示隐藏文件"), systemImage: "eye", isOn: $browser.showHidden)
                    .toggleStyle(.button).help(L("显示隐藏文件"))
                    .accessibilityIdentifier("local-peer-hidden")
                Button(L("刷新"), systemImage: "arrow.clockwise") { files.submitPath(.remote) }
                    .accessibilityIdentifier("local-peer-refresh")
            }
        }
        .labelStyle(.iconOnly)
    }

    private func listing(_ peer: LocalTerminalPeerBinding, remote: FileBrowser) -> some View {
        let files = peer.files
        @Bindable var browser = remote
        let rows = remote.visible
        return List(rows, selection: $browser.selection) { entry in
            HStack {
                Label(entry.name, systemImage: entry.isDirectory ? "folder" : "doc")
                    .lineLimit(1).truncationMode(.middle).help(entry.name)
                Spacer(minLength: 0)
                if entry.isDirectory {
                    Button(L("打开"), systemImage: "chevron.right") {
                        files.navigate(.remote, FilePath.join(remote.path, entry.name))
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                } else if let size = entry.size {
                    Text(TransferQueueByteProgress.bytes(size)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
            .peerDragSource(peer, side: .remote, entry: entry)
            .onTapGesture(count: 2) {
                if entry.isDirectory { files.navigate(.remote, FilePath.join(remote.path, entry.name)) }
                else if !peer.transferring {
                    remote.selection = [entry.id]
                    files.previewFile(.remote, entry: entry)
                }
            }
            .tag(entry.id)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("local-peer-row-" + entry.name)
        }
        .listStyle(.plain)
        .overlay { if rows.isEmpty { Text(remote.filter.isEmpty ? L("空目录") : L("没有匹配的文件")).foregroundStyle(.secondary) } }
        .disabled(!remote.settled || remote.error != nil)
        .accessibilityIdentifier("local-peer-list")
    }

    private func transfer(_ side: FileSide, _ peer: LocalTerminalPeerBinding) -> some View {
        let local = session.files.local
        let remote = peer.files.remote
        let selection = (side == .local ? local : remote).selected
        return Button(side == .local ? L("上传") : L("下载"),
                      systemImage: side == .local ? "arrow.right" : "arrow.left") {
            peer.prepare(side)
        }
        .disabled(peer.transferring || peer.busy || session.files.running ||
                  !local.settled || !remote.settled || local.error != nil || remote.error != nil ||
                  selection.isEmpty || !selection.allSatisfy(\.transferable))
        .accessibilityIdentifier(side == .local ? "local-peer-upload" : "local-peer-download")
    }

    private func queue(_ peer: LocalTerminalPeerBinding, task: TransferTask) -> some View {
        let files = peer.files
        let summary = TransferQueuePresentation(task: task, directoryRun: files.directoryRun)
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(task.summary).lineLimit(1).truncationMode(.middle).help(summary.help)
                Spacer(minLength: 0)
                TerminalTransferDetailsButton(task: task, identifier: "local-peer-details", queue: summary)
                if !peer.transferring, (files.directoryRun?.remaining ?? 0) > 0 {
                    Button(L("暂存")) { peer.park() }
                        .help(L("保留进度，稍后继续"))
                        .accessibilityIdentifier("local-peer-park")
                    Button(L("放弃续传"), systemImage: "trash") { abandoning = task.id }
                        .labelStyle(.iconOnly).help(L("放弃续传"))
                        .accessibilityIdentifier("local-peer-discard")
                } else if !peer.transferring, task.state != .unconfirmed {
                    Button(L("清除这条传输摘要"), systemImage: "xmark") {
                        guard !peer.transferring else { return }
                        files.dismissTask(task.id)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help(L("清除这条传输摘要"))
                    .accessibilityIdentifier("local-peer-dismiss")
                }
                if files.canContinueDirectory {
                    Button(L("核对并继续")) { peer.resume(task.id) }
                        .disabled(peer.busy || peer.checking)
                        .accessibilityIdentifier("local-peer-continue")
                }
            }
            Text(task.destinationPath).lineLimit(1).truncationMode(.middle)
                .help(task.destinationPath).textSelection(.enabled).accessibilityIdentifier("local-peer-destination")
            if let progress = TransferQueueByteProgress(task.progressFile) {
                ProgressView(value: progress.fraction)
                Text(progress.label).monospacedDigit().accessibilityIdentifier("local-peer-progress")
            }
            Text(summary.statusSummary(stopping: files.stopping)).accessibilityIdentifier("local-peer-state")
        }
        .font(.caption)
    }
}

// Use native dragging so crossing rows cannot extend the table selection.
// The pasteboard carries only a single-use ID, never names or file contents.
private let peerItemType = UTType.data.identifier

extension View {
    @ViewBuilder func peerDragSource(_ peer: LocalTerminalPeerBinding?, side: FileSide,
                                     entry: FileEntry) -> some View {
        if let peer, entry.transferable {
            self.onDrag {
                let provider = NSItemProvider()
                if let id = peer.beginDrag(side, entry: entry) {
                    provider.registerDataRepresentation(forTypeIdentifier: peerItemType, visibility: .all) { done in
                        done(Data(id.uuidString.utf8), nil)
                        return nil
                    }
                }
                return provider
            }
        } else { self }
    }

    @ViewBuilder func peerDropTarget(_ peer: LocalTerminalPeerBinding?, side: FileSide) -> some View {
        if let peer {
            self.overlay {
                if let id = peer.dropID(on: side) {
                    PeerDropSurface(peer: peer, side: side, id: id).id(id)
                }
            }
        } else { self }
    }
}

/// A List can consume drops on individual rows. Cover just the receiving pane
/// for this drag and remove the surface even if the pointer is released outside.
private struct PeerDropSurface: View {
    let peer: LocalTerminalPeerBinding
    let side: FileSide
    let id: UUID
    @State private var receiving = false

    var body: some View {
        Color.accentColor.opacity(0.12)
            .contentShape(Rectangle())
            .onDrop(of: [peerItemType], isTargeted: nil) { providers in
                guard !receiving, let provider = providers.first else { return false }
                receiving = true
                provider.loadDataRepresentation(forTypeIdentifier: peerItemType) { data, _ in
                    Task { @MainActor in
                        guard data == Data(id.uuidString.utf8) else { peer.cancelDrag(id); return }
                        peer.finishDrag(side.other, id: id)
                    }
                }
                return true
            }
            .task {
                repeat {
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                } while NSEvent.pressedMouseButtons & 1 != 0 && !receiving
                // AppKit can deliver the drop on the next run loop after mouse-up.
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                if !receiving { peer.cancelDrag(id) }
            }
            .onDisappear { if !receiving { peer.cancelDrag(id) } }
    }
}
