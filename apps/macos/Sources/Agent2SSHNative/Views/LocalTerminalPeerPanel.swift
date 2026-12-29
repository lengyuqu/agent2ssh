import SwiftUI

struct LocalTerminalPeerPanel: View {
    let session: TerminalSession
    let workspace: Workspace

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
                    if peer.transferring {
                        Button(peer.files.stopping ? L("正在取消…") : L("取消传输")) { peer.cancel() }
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
                if remote.loading {
                    ProgressView().progressViewStyle(.linear)
                } else if remote.hasListing {
                    listing(files, remote: remote)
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
            if let message = peer.issue ?? remote.error ??
                (!peer.opening && !peer.current ? LocalTerminalPeerBinding.stale :
                    (files.failed || files.transferring ? files.status : nil)) {
                Text(message).font(.caption).lineLimit(2).help(message).textSelection(.enabled)
                    .foregroundStyle(files.transferring ? Color.secondary : .orange)
                    .accessibilityIdentifier("local-peer-status")
            }
        }
        .sheet(item: Binding(get: { files.directoryPreview }, set: { value in
            if value == nil, !peer.checking { peer.cancelPreview() }
        })) { preview in
            DirectoryTransferPreviewView(preview: preview, confirm: { peer.confirm(preview, choices: $0) },
                                         cancel: peer.cancel)
                .disabled(peer.checking)
                .overlay { if peer.checking { ProgressView() } }
                .interactiveDismissDisabled(peer.checking)
        }
    }

    private func pathBar(_ files: TerminalFiles, remote: FileBrowser) -> some View {
        @Bindable var browser = remote
        return HStack(spacing: 5) {
            Button(L("上级目录"), systemImage: "arrow.up") {
                files.navigate(.remote, FilePath.parent(remote.path))
            }
            .disabled(!remote.hasListing || remote.path == "/")
            .accessibilityIdentifier("local-peer-parent")
            TextField(L("远端目录"), text: $browser.draft)
                .onSubmit { files.submitPath(.remote) }
                .accessibilityIdentifier("local-peer-path")
            Toggle(L("显示隐藏文件"), systemImage: "eye", isOn: $browser.showHidden)
                .toggleStyle(.button).help(L("显示隐藏文件"))
                .accessibilityIdentifier("local-peer-hidden")
            Button(L("刷新"), systemImage: "arrow.clockwise") { files.submitPath(.remote) }
                .accessibilityIdentifier("local-peer-refresh")
        }
        .labelStyle(.iconOnly)
    }

    private func listing(_ files: TerminalFiles, remote: FileBrowser) -> some View {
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
            .onTapGesture(count: 2) {
                if entry.isDirectory { files.navigate(.remote, FilePath.join(remote.path, entry.name)) }
            }
            .tag(entry.id)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("local-peer-row-" + entry.name)
        }
        .listStyle(.plain)
        .overlay { if rows.isEmpty { Text(L("空目录")).foregroundStyle(.secondary) } }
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
                  selection.isEmpty || !selection.allSatisfy(\.transferable) ||
                  (peer.files.directoryRun?.remaining ?? 0) > 0)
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
                if !peer.transferring, task.state != .unconfirmed {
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
