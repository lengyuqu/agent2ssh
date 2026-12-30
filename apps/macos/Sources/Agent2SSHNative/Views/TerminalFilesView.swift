import AppKit
import SwiftUI

struct TerminalFilesView: View {
    let session: TerminalSession
    let workspace: Workspace
    @State private var parallelTransfers = false
    @State private var preparingManagedBatch = false
    @Bindable var layout: LayoutPreferences
    let enabled: Bool
    let onHostAction: (HostAction) -> Void
    let close: () -> Void
    @State private var naming: NameAction?
    @State private var deleting: DeleteAction?
    @State private var replacing: FileTransferPlan?
    @State private var newName = ""
    @State private var roomyPathToolbars: Set<FileSide> = []
    @State private var paneColumns: [FileSide: FileColumnBudget] = [:]
    /// Which side's list last took keyboard focus. Space only previews while a
    /// list holds focus, so the terminal, a path box, the filter field and an
    /// input method's composition all keep their own space bar.
    @FocusState private var focusedSide: FileSide?
    @State private var restarting: TransferFile?
    @State private var fileDrop = FilePaneDrop()
    @State private var paneFrames = TerminalPaneFrames()
    @State private var draggingFrom: FileSide?
    @State private var gestureID: UUID?
    @GestureState private var dragging = false
    @State private var transferIssueToLocate: UUID?
    @State private var advanced = AdvancedSftpController()

    private struct NameAction: Identifiable {
        let side: FileSide
        let directory: String
        let entry: FileEntry?
        var id: FileSide { side }
    }

    private struct DeleteAction: Identifiable {
        let side: FileSide
        let directory: String
        let entries: [FileEntry]
        var id: FileSide { side }
        var hasDirectory: Bool { entries.contains(where: \.isDirectory) }
    }

    private var files: TerminalFiles { session.files }
    private var localShell: Bool { session.isLocalShell && workspace.remoteServiceName == nil && enabled }
    private var remoteEnabled: Bool { enabled && session.canUseFiles }

    private var advancedScope: SftpAdvancedScope? {
        guard remoteEnabled, files.remote.settled, workspace.terminal?.id == session.id,
              workspace.supportsShared("sftp.terminal.advanced"),
              let revision = files.revision, revision == workspace.hostRevision,
              let terminal = files.sessionID, let route = workspace.sharedHostRoute(session.host)
        else { return nil }
        return SftpAdvancedScope(terminal: terminal, revision: revision, instance: workspace.instanceToken,
                                 host: session.host, directory: Data(files.remote.path.utf8),
                                 selection: files.remote.selection, route: RemoteEditorRoutePayload(route: route))
    }

    private func advancedRequest<Reply: Decodable & Sendable>(
        _ type: Reply.Type, _ request: SftpAdvancedRequest, scope: SftpAdvancedScope
    ) async throws -> Reply {
        guard scope == advancedScope else {
            throw DaemonError(message: L("文件目标或选区已变化，未提交权限变更。"))
        }
        var body = request
        var path = "/sftp/terminal/\(scope.terminal.uuidString)/advanced"
        if workspace.remoteServiceName != nil {
            body.expectedRoute = scope.route
            path += "?host=" + DaemonSettings.pathSegment(scope.host)
        }
        return try await workspace.sharedPost(type, path,
                                              capability: "sftp.terminal.advanced", revision: scope.revision,
                                              body: body, timeout: 900)
    }

    private func openAdvanced(_ panel: AdvancedSftpController.Panel, entries: [FileEntry]) {
        guard let scope = advancedScope else { return }
        let directory = files.remote.path
        let paths = entries.map { FilePath.join(directory, $0.name) }
        advanced.open(panel, scope: scope)
        Task {
            switch panel {
            case .permissions:
                await advanced.readPermissions(paths: paths) {
                    try await advancedRequest(SftpStatReply.self, $0, scope: scope)
                }
            case .search:
                break
            case .link:
                guard let path = paths.first else { return }
                await advanced.readLink(path: path) {
                    try await advancedRequest(SftpAdvancedMetadata.self, $0, scope: scope)
                }
            case .resolved:
                await advanced.resolve(path: paths.first ?? directory) {
                    try await advancedRequest(SftpResolveReply.self, $0, scope: scope)
                }
            }
        }
    }

    private func runAdvancedSearch() {
        guard let scope = advanced.scope else { return }
        let directory = String(decoding: scope.directory, as: UTF8.self)
        Task {
            await advanced.search(directory: directory) {
                try await advancedRequest(SftpSearchReply.self, $0, scope: scope)
            }
        }
    }

    private func confirmAdvancedMode() {
        guard let scope = advanced.scope else { return }
        Task {
            await advanced.changeMode(current: { advancedScope },
                prepare: { try await advancedRequest(SftpModeGrant.self, $0, scope: scope) },
                commit: { try await advancedRequest(SftpModeReply.self, $0, scope: scope) },
                report: { message, verified in
                    if verified { workspace.noteAction(message) }
                    else { workspace.noteError(message) }
                })
            if scope == advancedScope, advanced.stats.isEmpty {
                files.navigate(.remote, String(decoding: scope.directory, as: UTF8.self))
            }
        }
    }

    private func locateAdvanced(_ entry: SftpAdvancedMetadata) {
        guard let scope = advanced.scope, scope == advancedScope,
              let location = entry.browseLocation else { return }
        advanced.close()
        files.navigate(.remote, location.directory, reveal: location.name)
    }

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            if !hasPrompt, workspace.remoteServiceName != nil {
                scopeNavigation(inline: false)
            }
            Divider()
            // The panel width sets the preferred columns for an even split.
            // Each pane reduces that budget when the divider narrows it.
            GeometryReader { geometry in
                let columns = FileColumnBudget(width: geometry.size.width)
                if session.isLocalShell {
                    if localShell {
                        if files.showsLocalPeer, files.localPeer == nil,
                           LocalTerminalPeerTarget.choices(session, in: workspace).isEmpty {
                            VStack(spacing: 3) {
                                HStack {
                                    Text(L("暂无可用的 SSH 文件目标。")).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("local-peer-empty")
                                    if workspace.canWriteHosts {
                                        Button(L("新增主机")) { onHostAction(.create) }.controlSize(.small)
                                    }
                                    if workspace.canImportHosts {
                                        Button(L("导入 SSH 配置")) { onHostAction(.importConfig) }.controlSize(.small)
                                    }
                                    Spacer()
                                }.font(.caption).padding(.horizontal, 8)
                                pane(.local, columns: columns)
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("local-peer-panel")
                        } else if files.showsLocalPeer {
                            HSplitView {
                                pane(.local, columns: columns)
                                    .frame(minWidth: 170, maxWidth: .infinity, maxHeight: .infinity)
                                LocalTerminalPeerPanel(session: session, workspace: workspace)
                                    .padding(6)
                                    .frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        } else {
                            pane(.local, columns: columns)
                        }
                    }
                } else {
                    HSplitView {
                        pane(.local, columns: columns)
                            .frame(minWidth: 170, maxWidth: .infinity, maxHeight: .infinity)
                        pane(.remote, columns: columns)
                            .frame(minWidth: 195, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            if advanced.panel != nil {
                Divider()
                AdvancedSftpPanel(model: advanced, search: runAdvancedSearch,
                                  changeMode: confirmAdvancedMode, locate: locateAdvanced)
            }
            if hasPrompt {
                Divider()
                prompt
            }
            // The transfer strip is resident whenever this pane has a task, so
            // progress stays visible while the file list is scrolled or a
            // prompt is open. Folding `queue` collapses it to a one-line
            // summary instead of removing it, and never cancels the transfer.
            if session.sshHost != nil, let run = workspace.managedFileBatches.runs.first(where: {
                $0.plan.routes.contains { $0.host.name == session.host }
            }) {
                Divider()
                managedBatchStrip(run)
            }
            if session.sshHost != nil { TerminalDirectoryRecoveryView(files: files) }
            if files.task != nil, files.showsFileNotice, !hasPrompt, !files.transferring {
                statusBar
            }
            if let task = files.task, layout.shown(.queue) {
                Divider()
                queueBar(task)
            } else if let task = files.task {
                Divider()
                foldedQueueBar(task)
            } else if files.running || files.status != nil {
                Divider()
                statusBar
            }
        }
        .background(.background)
        // The overlay sits above the lists so the selection and scroll offset
        // underneath survive an open/close cycle untouched.
        .overlay {
            if let request = files.preview.request, workspace.remoteEditors.activeDraft == nil {
                ZStack(alignment: .top) {
                    Rectangle().fill(.black.opacity(0.06))
                        .onTapGesture { closePreview() }
                    FilePreviewView(request: request, content: files.preview.content,
                                    loading: files.preview.loading, detail: files.preview.detail,
                                    clipboard: workspace.clipboard, reportCopy: { message, isError in
                                        if isError { workspace.noteError(message) }
                                        else { workspace.noteAction(message) }
                                    }, close: { _ = closePreview() })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                        .padding(6)
                }
                .transition(.opacity)
                .accessibilityIdentifier("file-preview-overlay")
            }
            if let draft = workspace.remoteEditors.visibleDraft(in: layout) {
                RemoteEditorView(model: draft,
                                 previewAllowed: editorPreviewAllowed(for: draft),
                                 onPreview: editorPreviewAction(for: draft),
                                 onDownload: editorDownloadAction(for: draft),
                                 recoveryStore: workspace.remoteEditors)
                    .id(draft.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
                    .padding(6)
                    .transition(.opacity)
                    .accessibilityIdentifier("remote-editor-overlay")
            }
        }
        .sheet(isPresented: Bindable(files).recoveryPresented) {
            savedTransfers
        }
        .sheet(item: Binding(get: { files.directoryPreview }, set: { preview in
            if preview == nil { files.cancelDirectoryPreview() }
        })) { preview in
            DirectoryTransferPreviewView(preview: preview, confirm: files.confirmDirectoryTransfer,
                                         cancel: files.cancelDirectoryPreview)
        }
        .onChange(of: advancedScope) { _, current in
            if let frozen = advanced.scope, frozen != current { advanced.close() }
        }
        .onChange(of: dragging) { _, active in
            if !active, draggingFrom != nil {
                draggingFrom = nil
                gestureID = nil
                if fileDrop.confirmation == nil { fileDrop.cancel() }
            }
        }
        .onChange(of: fileDropScope) { _, current in
            if fileDrop.invalidate(unless: current) { files.note(dropChangedMessage) }
        }
        .onDisappear {
            fileDrop.cancel()
            advanced.close()
            files.cancelFileConflict()
        }
        .onChange(of: workspace.remoteEditors.activeDraft?.fileSide) { old, new in
            if new == nil { focusedSide = old }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if localShell, files.local.settled, files.local.error == nil, !files.running,
               files.localPeer?.files.directoryPreview == nil { files.refresh(.local) }
        }
        .task(id: localShell && !session.isOpening) {
            if localShell && !session.isOpening { files.loadLocalInitial(session.initialLocalDirectory) }
        }
        .task(id: localShell && files.local.hasListing && !files.local.hasPathDraft ? Data(files.local.path.utf8) : nil) {
            guard localShell, files.local.hasListing, !files.local.hasPathDraft else { return }
            await LocalDirectoryObservation.watch(files, path: files.local.path)
        }
        .task(id: remoteEnabled) {
            if !session.isLocalShell && (remoteEnabled || !files.local.hasListing) { files.loadInitial() }
        }
    }

    private var canUseSharedFiles: Bool {
        remoteEnabled && !files.running && !hasPrompt && !preparingManagedBatch &&
            workspace.hosts.contains { $0.name == session.host && session.matches($0) }
    }

    private var canOpenSelectedBatch: Bool {
        if workspace.remoteServiceName != nil {
            return workspace.isPresentedService && workspace.canUseIndependentFileTools &&
                workspace.supportsShared(OrderedSFTPBatchModel.boundRoute)
        }
        return workspace.supportsShared("sftp.batch")
    }

    private var canUseBackgroundTransfers: Bool {
        if workspace.remoteServiceName != nil { return BackgroundFileTransfers.available(workspace) }
        return workspace.supportsShared("sftp.managed_transfers")
    }

    private var parallelPreference: Binding<Bool> {
        if workspace.remoteServiceName == nil { return $parallelTransfers }
        return Bindable(workspace.backgroundFileTransfers).parallel
    }

    private func prepareBatch() {
        guard canOpenSelectedBatch, canUseSharedFiles, files.remote.settled,
              let revision = workspace.hostRevision, let route = workspace.sharedHostRoute(session.host) else { return }
        let entries = files.remote.selected
        guard !entries.isEmpty, entries.count <= OrderedSFTPRequest.itemLimit else { return }
        let directory = files.remote.path
        let refresh: () -> Void = { [weak session] in
            guard let session, session.canUseFiles, session.files.revision == revision,
                  session.files.remote.path.utf8.elementsEqual(directory.utf8) else { return }
            session.files.navigate(.remote, directory)
        }
        if workspace.remoteServiceName != nil {
            guard let scope = RemoteTerminalFileScope(workspace: workspace, route: route, revision: revision),
                  let selection = OrderedSFTPSelection(scope: scope, directory: directory, entries: entries) else {
                files.report(IndependentFileAPI.directoryChanged)
                return
            }
            workspace.sharedFiles.openSelectedBatch(workspace: workspace, selection: selection, refresh: refresh)
        } else {
            let selection = BatchFileSelection(route: route, revision: revision, directory: directory, entries: entries)
            workspace.sharedFiles.openBatch(workspace: workspace, selection: selection, refresh: refresh)
        }
    }

    private func prepareBackground(_ plan: FileTransferPlan) {
        guard canUseSharedFiles, let revision = files.revision,
              let route = workspace.sharedHostRoute(session.host),
              let scope = RemoteTerminalFileScope(workspace: workspace, route: route, revision: revision) else {
            files.report(DirectoryQueueIssue.stale)
            return
        }
        let targetSide = plan.direction.other
        do {
            try workspace.backgroundFileTransfers.prepare(plan, scope: scope, workspace: workspace) { [weak session] in
                guard let session, session.canUseFiles, session.files.revision == revision,
                      !session.files.running, session.files.browser(targetSide).settled,
                      session.files.browser(targetSide).path.utf8.elementsEqual(plan.destination.utf8) else { return }
                session.files.navigate(targetSide, plan.destination)
            }
        } catch { files.report(error) }
    }

    private func prepareManaged(_ plan: FileTransferPlan) {
        guard workspace.remoteServiceName == nil, canUseSharedFiles, workspace.supportsShared("sftp.managed_transfers"),
              let revision = workspace.hostRevision, let route = workspace.sharedHostRoute(session.host) else { return }
        let side = plan.direction
        let sourceEndpoint: ManagedFileEndpoint = side == .local ? .local : .remote(route)
        let destinationEndpoint: ManagedFileEndpoint = side == .local ? .remote(route) : .local
        let source = ManagedFileBatchSource(endpoint: sourceEndpoint, directory: plan.source,
            entries: plan.entries, revision: revision)
        preparingManagedBatch = true
        files.note(L("正在准备传输…"))
        Task {
            defer { preparingManagedBatch = false }
            do {
                let batch = try await ManagedFilePlanner.build(workspace: workspace, source: source,
                    destination: destinationEndpoint, destinationPath: plan.destination)
                guard revision == workspace.hostRevision else { return }
                workspace.sharedFiles.openTransferBatch(workspace: workspace, plan: batch)
                files.note(L("传输计划已准备"))
            } catch { files.report(error) }
        }
    }

    private func prepareExchange(entries: [FileEntry]? = nil) {
        guard canUseSharedFiles, files.remote.settled,
              let revision = workspace.hostRevision, let route = workspace.sharedHostRoute(session.host),
              workspace.supportsShared("sftp.managed_exchange") else { return }
        let chosen = entries ?? files.remote.selected
        guard canExchange(chosen) else { return }
        let source = ManagedFileBatchSource(endpoint: .remote(route), directory: files.remote.path,
                                            entries: chosen, revision: revision)
        if workspace.remoteServiceName != nil {
            workspace.sharedFiles.openTransferHistory(workspace: workspace, remoteSource: source)
        } else {
            workspace.sharedFiles.openExchange(workspace: workspace, source: source)
        }
    }

    private func canExchange(_ entries: [FileEntry]) -> Bool {
        guard !entries.isEmpty, entries.allSatisfy(\.transferable) else { return false }
        return workspace.remoteServiceName == nil || workspace.supportsShared(ManagedFilePlanner.remoteTreeCapability) ||
            (entries.count <= 32 && entries.allSatisfy { $0.kind == .regular })
    }

    private var hasOtherFilePrompt: Bool {
        naming != nil || deleting != nil || replacing != nil || restarting != nil || files.fileConflict != nil
    }

    private var hasPrompt: Bool { hasOtherFilePrompt || fileDrop.confirmation != nil }

    private func scopeNavigation(inline: Bool) -> some View {
        let scope = ModuleNavigationScope(workspace, pane: session)
        return RelatedNavigation(source: .files, workspace: workspace,
                                 identifier: "terminal-files-related-navigation", inline: inline) {
            ModuleNavigationRequest(module: $0, scope: scope).send()
        }
    }

    /// The full file bar: the read-only binding header plus the panel actions.
    private var fileBar: some View {
        HStack(spacing: 8) {
            Label(L("文件"), systemImage: "folder").font(.headline)
            Text(session.title).foregroundStyle(.secondary).lineLimit(1)
            if localShell {
                localDirectoryControl
            } else if !session.isLocalShell {
                Label(L("跟随当前窗格"), systemImage: "link")
                    .font(.caption).foregroundStyle(.tertiary).labelStyle(.titleAndIcon)
                    .help(L("文件面板始终跟随当前活动终端的 SSH 连接"))
            }
            Spacer(minLength: 4)
            if localShell {
                let label = files.localPeer.map { L("展开远端 · \($0.target.label)") } ?? L("选择远端")
                Button(files.showsLocalPeer ? L("收起远端") : label, systemImage: "network") {
                    files.showsLocalPeer.toggle()
                }
                .disabled(files.showsLocalPeer && files.transferring)
                .accessibilityIdentifier("file-local-toggle-peer")
            } else if !session.isLocalShell, !hasPrompt, workspace.remoteServiceName == nil {
                scopeNavigation(inline: true)
            }
            if files.hasRecovery {
                Button(L("恢复文件传输"), systemImage: "arrow.clockwise") { files.showSavedTransfers() }
                    .disabled(!remoteEnabled || files.running)
                    .accessibilityIdentifier("terminal-transfer-recovery")
            }
            if preparingManagedBatch { ProgressView().controlSize(.small) }
            if !session.isLocalShell && useParallelTransfers {
                Text(L("并行传输")).font(.caption).foregroundStyle(.secondary)
            }
            if !session.isLocalShell, canOpenSelectedBatch || canUseBackgroundTransfers || workspace.supportsShared("sftp.managed_exchange") {
                Menu {
                    if canOpenSelectedBatch {
                        Button(L("所选远程文件批处理…")) { prepareBatch() }
                            .disabled(!canUseSharedFiles || !files.remote.settled || files.remote.selected.isEmpty ||
                                      files.remote.selected.count > OrderedSFTPRequest.itemLimit)
                            .accessibilityIdentifier("file-selected-remote-batch")
                    }
                    if canUseBackgroundTransfers {
                        Toggle(L("并行传输"), isOn: parallelPreference)
                            .accessibilityIdentifier("file-parallel-toggle")
                        Button(L("后台上传所选文件…")) { prepareTransfer(.local, managed: true) }
                            .disabled(!canPrepareBackground(from: .local))
                            .accessibilityIdentifier("file-background-upload")
                        Button(L("后台下载所选文件…")) { prepareTransfer(.remote, managed: true) }
                            .disabled(!canPrepareBackground(from: .remote))
                            .accessibilityIdentifier("file-background-download")
                    }
                    if workspace.supportsShared("sftp.managed_exchange") {
                        Button(L("复制到其他主机…")) { prepareExchange() }
                            .disabled(!canUseSharedFiles || !files.remote.settled || !canExchange(files.remote.selected))
                            .accessibilityIdentifier("file-cross-host-copy")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .accessibilityIdentifier("file-shared-operations")
            }
            Button(L("返回终端"), systemImage: "arrow.up.left") { session.focus() }
                .labelStyle(.iconOnly)
                .help(L("将焦点移回终端"))
                .accessibilityIdentifier("focus-terminal")
            Button(L("收起文件"), systemImage: "xmark", action: close)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("close-files")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    @ViewBuilder private var localDirectoryControl: some View {
        let hint = session.initialLocalDirectory
        let detail = session.localDirectoryHint.map { L("上次上报 · \($0.path)") }
            ?? hint.map { L("启动目录 · \($0.path)") } ?? L("终端未报告可访问的本机目录。")
        Button(L("定位到终端目录"), systemImage: "scope") {
            guard workspace.isPresentedService, workspace.terminal === session else { return }
            files.locateLocalDirectory(hint, current: session.initialLocalDirectory)
        }
        .labelStyle(.iconOnly)
        .disabled(hint == nil || hasPrompt)
        .help(detail + "\n" + L("Shell 可通过 OSC 7 上报目录。点击定位，手动浏览时不会自动跳转。"))
        .accessibilityHint(detail)
        .accessibilityIdentifier("file-local-terminal-directory")
        Text(detail).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).help(detail)
            .accessibilityIdentifier("file-local-directory-hint")
    }

    private var savedTransfers: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("恢复文件传输")).font(.headline)
            if let service = workspace.remoteServiceName {
                Text(L("远程服务 · \(service)") + " · " + session.host)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let issue = files.recoveryIssue { Text(issue).foregroundStyle(.orange) }
            if files.recoveryLoading {
                ProgressView().controlSize(.small)
            } else if files.recoveryRows.isEmpty && files.recoveryIssue == nil {
                Text(L("这个主机没有已保存的文件传输。")).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(files.recoveryRows) { row in
                            let record = row.checkpoint
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(record.upload ? L("上传") : L("下载")) · \(record.name)")
                                    .font(.subheadline.bold())
                                Text("\(L("本机"))  \(record.localPath)")
                                Text("\(L("远端"))  \(record.remotePath)")
                                if let error = row.error { Text(error).foregroundStyle(.orange) }
                                HStack {
                                    if let result = row.result {
                                        let bytes = Self.bytes(result.bytes)
                                        let total = Self.bytes(result.total)
                                        Text(result.finished ? L("已完成") : "\(bytes) / \(total)")
                                        if !result.canResume && !result.finished {
                                            Text(L("传输检查点已过期。请核对原始位置。"))
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    Spacer()
                                    if row.checking { ProgressView().controlSize(.small) }
                                    Button(L("核对检查点")) { files.inspectSavedTransfer(row.id) }
                                        .disabled(row.checking || row.result?.finished == true)
                                        .accessibilityIdentifier("terminal-transfer-check-" + row.id.uuidString)
                                    if row.result?.canResume == true {
                                        Button(L("继续传输")) { files.resumeSavedTransfer(row.id) }
                                            .buttonStyle(.borderedProminent)
                                            .accessibilityIdentifier("terminal-transfer-resume-" + row.id.uuidString)
                                    }
                                }
                            }
                            .font(.caption)
                            .textSelection(.enabled)
                            Divider()
                        }
                    }
                }
                .frame(height: min(360, max(170, CGFloat(files.recoveryRows.count) * 136)))
            }
            HStack {
                Spacer()
                Button(L("关闭")) { files.recoveryPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 590)
        .frame(minHeight: 260, alignment: .topLeading)
        .padding(20)
    }

    @ViewBuilder private var prompt: some View {
        if let conflict = files.fileConflict {
            fileConflictPrompt(conflict)
        } else if let action = naming {
            HStack(spacing: 8) {
                Text(action.entry == nil ? L("新建目录") : L("重命名")).fontWeight(.semibold)
                TextField(L("名称"), text: $newName)
                    .accessibilityIdentifier("file-name-input")
                Spacer()
                Button(L("取消")) { naming = nil }.accessibilityIdentifier("file-prompt-cancel")
                Button(L("确定")) { confirmName(action) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!FilePath.validName(newName) || (action.side == .remote && !remoteEnabled))
                    .accessibilityIdentifier("file-name-commit")
            }.padding(8)
        } else if let plan = replacing {
            let names = plan.entries.filter { plan.replacing.contains($0.id) }.map(\.name).joined(separator: L("、"))
            confirmation(title: L("覆盖目标文件？"), detail: "\(plan.direction.other.title) · \(plan.destination) · \(names)",
                         button: L("覆盖"), id: "file-confirm-replace", enabled: remoteEnabled,
                         cancel: { replacing = nil }) {
                replacing = nil
                files.transfer(plan, host: session.host)
            }
        } else if let action = deleting {
            let names = action.entries.map(\.name).joined(separator: L("、"))
            confirmation(title: L("永久删除？"), detail: "\(action.side.title) · \(action.directory) · \(names)",
                         button: action.hasDirectory ? L("删除目录及内容") : L("删除"), id: "file-confirm-delete",
                         enabled: action.side == .local || remoteEnabled, cancel: { deleting = nil }) {
                deleting = nil
                let paths = action.entries.map { FilePath.join(action.directory, $0.name) }
                let directories = Set(action.entries.filter(\.isDirectory).map { FilePath.join(action.directory, $0.name) })
                files.remove(action.side, paths: paths, directories: directories, recursive: action.hasDirectory)
            }
        } else if let file = restarting {
            // Restarting is a real decision: it abandons the offset the daemon
            // still holds and copies from zero. The partial is not deleted —
            // there is no cleanup contract, so it keeps occupying space.
            confirmation(title: L("重新开始这一项？"),
                         detail: L("\(file.label) · \(file.fileName) · 将使用新的 transfer_id 从头复制。之前的部分文件仍占用空间，不会被删除。"),
                         button: L("重新开始"), id: "file-confirm-restart",
                         enabled: remoteEnabled, cancel: { restarting = nil }) {
                restarting = nil
                files.restartFile(file.id)
            }
        } else if let gesture = fileDrop.confirmation {
            dropConfirmation(gesture)
        }
    }

    private func fileConflictPrompt(_ conflict: TerminalFileConflict) -> some View {
        let comparison = conflict.comparison
        let service = workspace.remoteServiceName ?? L("本机服务")
        let canReview = remoteEnabled && !files.running && !conflict.checking
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Label(L("覆盖目标文件？"), systemImage: "exclamationmark.triangle")
                    .fontWeight(.semibold).fixedSize()
                Text(L("服务：\(service) · SSH 主机：\(conflict.host)"))
                    .lineLimit(1).truncationMode(.middle)
                    .help(L("服务：\(service) · SSH 主机：\(conflict.host)"))
                    .accessibilityIdentifier("file-conflict-route")
            }
            HStack {
                Text(L("方向：\(conflict.plan.label) · \(conflict.source.side.title) → \(conflict.destination.side.title)"))
                    .fixedSize()
                    .accessibilityIdentifier("file-conflict-direction")
                Text(conflict.destination.path)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).help(conflict.destination.path)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("file-conflict-destination-path")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    fileConflictResult(conflict)
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            fileConflictEndpoint(L("来源"), endpoint: conflict.source,
                                entry: comparison?.source.entry, id: "file-conflict-source")
                                .frame(minWidth: 175)
                            Divider()
                            fileConflictEndpoint(L("目标"), endpoint: conflict.destination,
                                entry: comparison?.destination.entry, id: "file-conflict-target")
                                .frame(minWidth: 175)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        VStack(alignment: .leading, spacing: 6) {
                            fileConflictEndpoint(L("来源"), endpoint: conflict.source,
                                entry: comparison?.source.entry, id: "file-conflict-source")
                            fileConflictEndpoint(L("目标"), endpoint: conflict.destination,
                                entry: comparison?.destination.entry, id: "file-conflict-target")
                        }
                    }
                    Text(L("跳过会保留目标文件。覆盖会在再次核对后替换目标文件。"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("file-conflict-impact")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
            .frame(minHeight: 26, maxHeight: 86)
            .layoutPriority(1)
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        fileConflictReviewActions(conflict, canReview: canReview)
                    }
                    .fixedSize()
                    Menu(L("更多操作")) {
                        fileConflictReviewActions(conflict, canReview: canReview)
                    }
                    .fixedSize()
                    .accessibilityIdentifier("file-conflict-more")
                }
                Spacer(minLength: 2)
                fileConflictCommitActions(canOverwrite: canReview && comparison != nil)
            }
        }
        .font(.caption)
        .padding(6)
        .background(.orange.opacity(0.10))
        .onExitCommand(perform: files.cancelFileConflict)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-conflict-comparison")
    }

    @ViewBuilder
    private func fileConflictResult(_ conflict: TerminalFileConflict) -> some View {
        if conflict.checking {
            Label(L("正在核对文件内容…"), systemImage: "arrow.clockwise")
                .accessibilityIdentifier("file-conflict-checking")
        } else {
            if let message = conflict.message {
                Text(message).foregroundStyle(.orange)
                    .accessibilityIdentifier("file-conflict-message")
            }
            if let comparison = conflict.comparison {
                HStack(spacing: 10) {
                    Text(comparison.contentsMatch ? L("已核对：文件内容相同") : L("已核对：文件内容不同"))
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("file-conflict-content")
                    Text(fileConflictSizeDifference(comparison.sizeDifference))
                        .accessibilityIdentifier("file-conflict-size-difference")
                    Text(fileConflictModificationOrder(comparison.modificationOrder))
                        .accessibilityIdentifier("file-conflict-time-order")
                }
                .accessibilityElement(children: .contain)
            } else {
                Text(L("文件内容尚未核实"))
                    .accessibilityIdentifier("file-conflict-content")
            }
        }
    }

    @ViewBuilder
    private func fileConflictReviewActions(_ conflict: TerminalFileConflict, canReview: Bool) -> some View {
        Button(L("定位目标"), action: files.locateFileConflict)
            .disabled(!remoteEnabled)
            .fixedSize()
            .accessibilityIdentifier("file-conflict-locate")
        Button(L("重新核对"), action: files.recheckFileConflict)
            .disabled(!canReview)
            .fixedSize()
            .accessibilityIdentifier("file-conflict-recheck")
        if conflict.comparison?.contentsMatch == true {
            Button(L("跳过相同文件"), action: files.skipIdenticalFileConflict)
                .disabled(!canReview)
                .fixedSize()
                .accessibilityIdentifier("file-conflict-skip-identical")
        }
    }

    @ViewBuilder
    private func fileConflictCommitActions(canOverwrite: Bool) -> some View {
        Button(L("取消"), action: files.cancelFileConflict)
            .keyboardShortcut(.defaultAction)
            .fixedSize()
            .accessibilityIdentifier("file-prompt-cancel")
        Button(L("覆盖"), role: .destructive, action: files.confirmFileConflict)
            .buttonStyle(.bordered)
            .tint(.red)
            .disabled(!canOverwrite)
            .fixedSize()
            .accessibilityIdentifier("file-confirm-replace")
    }

    private func fileConflictEndpoint(_ title: String, endpoint: TerminalFileConflict.Endpoint,
                                      entry verified: FileEntry?, id: String) -> some View {
        let size = verified?.size.map { L("\($0.formatted()) 字节") } ?? L("未知")
        let modified = verified?.modifiedUnix.flatMap { time in
            time.isFinite ? Date(timeIntervalSince1970: time).formatted(date: .abbreviated, time: .standard) : nil
        } ?? L("未知")
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(endpoint.side.title)").fontWeight(.semibold)
            LabeledContent(L("名称"), value: endpoint.entry.name).accessibilityIdentifier("\(id)-name")
            LabeledContent(L("路径")) {
                Text(endpoint.path)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .help(endpoint.path)
            }.accessibilityIdentifier("\(id)-path")
            LabeledContent(L("大小"), value: size).accessibilityIdentifier("\(id)-size")
            LabeledContent(L("修改时间"), value: modified).accessibilityIdentifier("\(id)-modified")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    private func fileConflictSizeDifference(_ difference: TerminalFileConflict.Comparison.SizeDifference) -> String {
        switch difference {
        case .same: L("文件大小相同")
        case .sourceLarger(let bytes): L("源文件大 \(bytes.formatted()) 字节")
        case .destinationLarger(let bytes): L("目标文件大 \(bytes.formatted()) 字节")
        case .unknown: L("大小差未知")
        }
    }

    private func fileConflictModificationOrder(_ order: TerminalFileConflict.Comparison.ModificationOrder) -> String {
        switch order {
        case .same: L("修改时间相同")
        case .sourceNewer: L("源文件较新")
        case .destinationNewer: L("目标文件较新")
        case .unknown: L("修改时间无法比较")
        }
    }

    private func confirmation(title: String, detail: String, button: String, id: String, enabled: Bool,
                              cancel: @escaping () -> Void, confirm: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.semibold)
                Text(detail).font(.caption).lineLimit(2).help(detail)
            }
            Spacer()
            Button(L("取消"), action: cancel).accessibilityIdentifier("file-prompt-cancel")
            Button(button, role: .destructive, action: confirm)
                .buttonStyle(.bordered).tint(.red).disabled(!enabled).accessibilityIdentifier(id)
        }
        .padding(8)
        .background(.orange.opacity(0.10))
    }

    private func pane(_ side: FileSide, columns: FileColumnBudget) -> some View {
        @Bindable var browser = files.browser(side)
        let sideEnabled = side == .local || remoteEnabled
        return paneBody(side, browser: browser, sideEnabled: sideEnabled, columns: paneColumns[side] ?? columns)
            .onGeometryChange(for: FileColumnBudget.self, of: {
                FileRowPresentation.terminalColumns(panel: columns, paneWidth: $0.size.width)
            }) { paneColumns[side] = $0 }
    }

    private func paneBody(_ side: FileSide, browser: FileBrowser, sideEnabled: Bool,
                          columns: FileColumnBudget) -> some View {
        @Bindable var browser = browser
        return VStack(spacing: 0) {
            let roomy = roomyPathToolbars.contains(side)
            let canUseRows = sideEnabled && (!localShell || (browser.settled && browser.error == nil))
            let endpoint = side == .local ? side.title : "\(side.title) · \(session.host)"
            HStack(spacing: roomy ? 6 : 4) {
                HStack(spacing: 4) {
                    if roomy {
                        Image(systemName: side == .local ? "desktopcomputer" : "server.rack")
                            .foregroundStyle(NativeAppColors.accent)
                            .accessibilityHidden(true)
                    }
                    Text(roomy ? endpoint : side.title)
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.caption.weight(.semibold))
                .layoutPriority(1)
                .help(endpoint)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(endpoint)
                if side == .remote {
                    Button(L("终端目录"), systemImage: "scope") {
                        if let cwd = session.cwd { files.navigate(.remote, cwd) }
                    }.disabled(session.cwd == nil || !sideEnabled)
                        .help(session.cwd.map { L("打开终端报告的目录 \($0)") } ?? L("远端 Shell 尚未报告工作目录"))
                        .accessibilityIdentifier("file-terminal-directory")
                } else {
                    Button(L("选目录"), systemImage: "folder.badge.gearshape") { chooseLocalFolder() }
                        .help(L("用 Finder 选取本机目录"))
                        .accessibilityIdentifier("file-local-choose")
                }
                if sideEnabled {
                    TextField(L("筛选名称"), text: $browser.filter)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .frame(minWidth: 40, idealWidth: 95, maxWidth: 115)
                        .accessibilityIdentifier("file-\(side.rawValue)-filter")
                } else if browser.hasListing {
                    let status = session.isClosed ? L("SSH 已断开") : L("等待终端连接")
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).help(status)
                }
                Spacer(minLength: 0)
                previewButton(side, browser: browser, enabled: canUseRows)
                if roomy { editButton(side, browser: browser, enabled: canUseRows) }
                if !session.isLocalShell { transferButton(side) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(LayoutDensity.compact.controlSize)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(NativeAppColors.chrome)
            pathToolbar(side, browser: browser, sideEnabled: sideEnabled)
            if let error = browser.error {
                // A policy refusal is explained once, in the empty state below,
                // with no retry button — retrying cannot change it. An I/O
                // failure keeps this banner, because there a retry does help.
                // Raw HTTP status and trace id live in `.help` only.
                if browser.failure?.policyExplanation == nil {
                    Text(error).font(.caption).foregroundStyle(.red)
                        .lineLimit(2).help(error).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.bottom, 4)
                        .accessibilityIdentifier("file-\(side.rawValue)-error")
                }
            }
            Divider()
            if side == .remote && !sideEnabled && !browser.hasListing {
                Text(session.isClosed ? L("SSH 已断开") : L("等待终端连接"))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !browser.hasListing, let error = browser.error {
                // A side that never got a listing shows why, instead of an
                // empty list with striped filler rows under the message.
                unavailableState(side, error: error, browser: browser)
            } else if browser.hasListing && browser.visible.isEmpty {
                // An empty listing gets a real empty state rather than a list
                // with striped filler rows under an overlay message.
                emptyState(side, browser: browser)
            } else {
                columnHeader(side, columns: columns)
                ScrollViewReader { scroller in
                    List(selection: $browser.selection) {
                        ForEach(browser.visible) { entry in
                            row(entry, side: side, browser: browser, enabled: canUseRows, columns: columns)
                                .tag(entry.id)
                                .id(entry.id)
                        }
                    }
                    .onChange(of: browser.reveal) { _, reveal in
                        if let reveal { scroller.scrollTo(reveal.entry, anchor: .center) }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .accessibilityIdentifier("file-\(side.rawValue)-list")
                    .focused($focusedSide, equals: side)
                    .onKeyPress(.space, phases: .down) { key in
                        guard key.modifiers.isEmpty, enabled, canUseRows, !files.preview.isPresented,
                              workspace.remoteEditors.activeDraft == nil,
                              (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                        else { return .ignored }
                        openPreview(side)
                        return .handled
                    }
                    .overlay {
                        if browser.loading && !browser.hasListing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onGeometryChange(for: Bool.self, of: { $0.size.width >= 350 }) { roomy in
            if roomy { roomyPathToolbars.insert(side) }
            else { roomyPathToolbars.remove(side) }
        }
        .overlay {
            if fileDrop.hoveredSide == side, let gesture = fileDrop.candidate(for: side, current: fileDropScope) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                    dropDetails(gesture, destinationID: "file-\(side.rawValue)-drop-destination")
                        .padding(10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .padding(8)
                }
                    .padding(2)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("file-\(side.rawValue)-drop-target")
            }
        }
        .background(TerminalPaneAnchor(side: side, frames: paneFrames))
        .peerDropTarget(localShell && files.showsLocalPeer ? files.localPeer : nil, side: side)
    }

    private func pathToolbar(_ side: FileSide, browser: FileBrowser, sideEnabled: Bool) -> some View {
        @Bindable var browser = browser
        let roomyToolbar = roomyPathToolbars.contains(side)
        let canNavigate = sideEnabled && !hasPrompt
        let parent = browser.directoryAncestors.last
        return HStack(spacing: 6) {
            Button(L("后退"), systemImage: "chevron.left") { files.goBack(side) }
                .disabled(browser.history.isEmpty || !canNavigate)
                .help(L("后退"))
                .accessibilityIdentifier("file-\(side.rawValue)-back")
            if roomyToolbar { forwardButton(side, browser: browser, enabled: canNavigate) }
            Button(L("上一级"), systemImage: "arrow.up") {
                if let parent { files.navigate(side, parent) }
            }
            .disabled(parent == nil || !canNavigate)
            .help(L("上一级"))
            .accessibilityIdentifier("file-\(side.rawValue)-up")
            TextField(side == .local ? L("本机绝对路径") : L("远端绝对路径"), text: $browser.draft)
                .font(.system(.caption, design: .monospaced))
                .help(browser.loadedAbsolutePath.map { L("列表目录 \($0)") } ?? L("目录路径"))
                .accessibilityIdentifier("file-\(side.rawValue)-path")
                .onSubmit { if canNavigate { files.submitPath(side) } }
                .onKeyPress(.escape) {
                    guard canNavigate, browser.hasListing, browser.hasPathDraft,
                          !NativeKeyboardInput.hasMarkedText(NSApp.keyWindow?.firstResponder) else { return .ignored }
                    browser.returnToListedDirectory()
                    return .handled
                }
                .disabled(!canNavigate)
            if roomyToolbar && browser.hasListing && browser.hasPathDraft {
                returnToDirectoryButton(side, browser: browser, enabled: canNavigate)
            }
            Button(L("前往目录"), systemImage: "arrow.right") { files.submitPath(side) }
                .disabled(!canNavigate).accessibilityIdentifier("file-\(side.rawValue)-go")
            Button(L("刷新"), systemImage: "arrow.clockwise") { files.refresh(side) }
                .disabled(!canNavigate || browser.loading)
                .accessibilityIdentifier("file-\(side.rawValue)-refresh")
            actions(side, browser: browser, enabled: sideEnabled && browser.settled && (!localShell || browser.error == nil),
                    canNavigate: canNavigate, compactToolbar: !roomyToolbar)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 8).padding(.bottom, 4)
    }

    private func unavailableState(_ side: FileSide, error: String, browser: FileBrowser) -> some View {
        // A policy refusal gets one actionable sentence and no retry button;
        // everything else stays a retryable I/O failure. The daemon's raw
        // message and trace id go to the tooltip, not the two-line body.
        let policy = browser.failure?.policyExplanation
        return VStack(spacing: 6) {
            Image(systemName: side == .remote && !remoteEnabled ? "bolt.slash" : "exclamationmark.triangle")
                .font(.title3)
                .foregroundStyle(side == .remote && !remoteEnabled ? Color.secondary : .orange)
            Text(side == .remote && !remoteEnabled
                 ? (session.isClosed ? L("SSH 已断开，无法浏览远端文件。") : L("等待终端连接后浏览远端文件。"))
                 : (policy ?? L("无法读取此目录")))
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .accessibilityIdentifier("file-\(side.rawValue)-unavailable-text")
            if side == .remote && remoteEnabled && policy == nil {
                Button(L("重试")) { files.navigate(side, browser.path) }
                    .buttonStyle(.link).font(.caption)
                    .accessibilityIdentifier("file-\(side.rawValue)-retry")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .help(error)
        .accessibilityIdentifier("file-\(side.rawValue)-unavailable")
    }

    private func emptyState(_ side: FileSide, browser: FileBrowser) -> some View {
        VStack(spacing: 6) {
            Image(systemName: browser.filter.isEmpty ? "folder" : "line.3.horizontal.decrease.circle")
                .font(.title3).foregroundStyle(.tertiary)
            Text(browser.filter.isEmpty ? L("空目录") : L("没有匹配的项目"))
                .font(.callout).foregroundStyle(.secondary)
            if !browser.filter.isEmpty {
                Button(L("清除筛选")) { browser.filter = "" }.buttonStyle(.link).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("file-\(side.rawValue)-empty")
    }

    private func forwardButton(_ side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        Button(L("前进"), systemImage: "chevron.right") { files.goForward(side) }
            .disabled(!enabled || browser.forwardHistory.isEmpty)
            .help(L("前进"))
            .accessibilityIdentifier("file-\(side.rawValue)-forward")
    }

    private func returnToDirectoryButton(_ side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        Button(L("返回已加载目录"), systemImage: "arrow.uturn.backward") { browser.returnToListedDirectory() }
            .disabled(!enabled || !browser.hasListing || !browser.hasPathDraft)
            .help(L("返回已加载目录"))
            .accessibilityIdentifier("file-\(side.rawValue)-return-to-directory")
    }

    @ViewBuilder private func localPathActions(_ path: String, directory: Bool, enabled: Bool) -> some View {
        if localShell, let id = session.localEnvironmentID {
            let scope = LocalTerminalMenuScope(workspace)
            let listed = files.local.path
            let valid = enabled && session.isAttached && FilePath.shellQuoted(path) != nil
            Group {
                Button(L("插入路径到终端")) {
                    scope.afterTracking(in: workspace) {
                        guard files.local.isSettled(at: listed) else { return }
                        session.insertLocalPath(path)
                    }
                }.accessibilityIdentifier("local-insert-path")
                if directory {
                    Button(L("插入 cd 命令")) {
                        scope.afterTracking(in: workspace) {
                            guard files.local.isSettled(at: listed) else { return }
                            session.insertLocalPath(path, changeDirectory: true)
                        }
                    }.accessibilityIdentifier("local-insert-cd")
                    if workspace.supportsShared("terminal.local.start_directory") {
                        ForEach([false, true], id: \.self) { split in
                            Button(split ? L("在此分屏 · \(id)") : L("在此打开本机终端 · \(id)")) {
                                scope.afterTracking(in: workspace) {
                                    guard session.isAttached, files.local.isSettled(at: listed) else { return }
                                    workspace.openLocalTerminal(environmentID: id, split: split ? .right : nil,
                                                                startDirectory: path)
                                }
                            }
                            .accessibilityIdentifier(split ? "local-split-here" : "local-open-here")
                        }
                    }
                }
            }.disabled(!valid)
        }
    }

    private func actions(_ side: FileSide, browser: FileBrowser, enabled: Bool,
                         canNavigate: Bool, compactToolbar: Bool) -> some View {
        let listedPath = browser.loadedAbsolutePath
        let ancestors = browser.directoryAncestors
        return Menu {
            if compactToolbar {
                forwardButton(side, browser: browser, enabled: canNavigate)
                returnToDirectoryButton(side, browser: browser, enabled: canNavigate)
            }
            Menu(L("目录层级")) {
                ForEach(Array(ancestors.enumerated()), id: \.offset) { depth, destination in
                    Button(destination) {
                        guard let listedPath, browser.loadedAbsolutePath?.utf8.elementsEqual(listedPath.utf8) == true else { return }
                        files.navigate(side, destination)
                    }
                    .accessibilityIdentifier("file-\(side.rawValue)-ancestor-\(depth)")
                }
            }
            .disabled(!canNavigate || ancestors.isEmpty)
            .accessibilityIdentifier("file-\(side.rawValue)-ancestors")
            Button(L("复制目录路径"), systemImage: "doc.on.doc") {
                guard let path = browser.loadedAbsolutePath else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
            .disabled(listedPath == nil)
            .accessibilityIdentifier("file-\(side.rawValue)-copy-directory-path")
            Divider()
            if compactToolbar { editButton(side, browser: browser, enabled: enabled) }
            if side == .local {
                if browser.selected.count == 1, let entry = browser.selected.first {
                    localPathActions(FilePath.join(browser.path, entry.name), directory: entry.isDirectory, enabled: enabled)
                } else if browser.selected.isEmpty {
                    localPathActions(browser.path, directory: true, enabled: enabled)
                }
                Button(L("在 Finder 中显示"), systemImage: "folder") {
                    guard browser.settled else { return }
                    let urls = browser.selected.map { URL(fileURLWithPath: FilePath.join(browser.path, $0.name)) }
                    if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
                }
                .disabled(!enabled || browser.selected.isEmpty)
                .accessibilityIdentifier("file-local-show-in-finder")
            }
            Button(L("新建目录…"), systemImage: "folder.badge.plus") { name(side, browser: browser) }
                .disabled(!enabled || !browser.hasListing || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-mkdir")
            Button(L("重命名…"), systemImage: "pencil") { name(side, browser: browser, entry: browser.selected.first) }
                .disabled(!enabled || browser.selected.count != 1 || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-rename")
            Button(L("删除…"), systemImage: "trash", role: .destructive) { delete(side, browser: browser, entries: browser.selected) }
                .disabled(!enabled || browser.selected.isEmpty || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-delete")
            if side == .remote {
                Button(L("远端权限…")) { openAdvanced(.permissions, entries: browser.selected) }
                    .disabled(!enabled || advancedScope == nil || !(1...20).contains(browser.selected.count))
                    .accessibilityIdentifier("file-advanced-permissions")
                Button(L("按通配符搜索…")) { openAdvanced(.search, entries: []) }
                    .disabled(!enabled || advancedScope == nil)
                    .accessibilityIdentifier("file-advanced-search")
                Button(L("查看链接目标")) { openAdvanced(.link, entries: browser.selected) }
                    .disabled(!enabled || advancedScope == nil || browser.selected.count != 1
                              || browser.selected.first?.kind != .symlink)
                    .accessibilityIdentifier("file-advanced-readlink")
                Button(L("解析远端路径")) { openAdvanced(.resolved, entries: browser.selected) }
                    .disabled(!enabled || advancedScope == nil || browser.selected.count > 1)
                    .accessibilityIdentifier("file-advanced-resolve")
                Button(L("插入路径到终端"), systemImage: "terminal") {
                    if let entry = browser.selected.first { session.insertRemotePath(FilePath.join(browser.path, entry.name)) }
                }.disabled(!enabled || browser.selected.count != 1)
            }
            Divider()
            Toggle(L("显示隐藏文件"), isOn: Binding(get: { browser.showHidden }, set: { browser.showHidden = $0 }))
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel(L("\(side.title)文件操作"))
        .accessibilityIdentifier("file-\(side.rawValue)-actions")
    }

    /// One file row. Name and icon always show; size, type and modification
    /// time appear as the file area's width allows, per the spec's thresholds.
    private func row(_ entry: FileEntry, side: FileSide, browser: FileBrowser, enabled: Bool,
                     columns: FileColumnBudget) -> some View {
        let path = FilePath.join(browser.path, entry.name)
        let presentation = FileRowPresentation(entry: entry)
        return HStack(spacing: 6) {
            Image(systemName: presentation.symbol)
                .font(.system(size: 13))
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(entry.name)
                .fontWeight(entry.isDirectory ? .medium : .regular)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            if columns.showsSize {
                Text(presentation.size ?? "")
                    .font(.caption).monospacedDigit().lineLimit(1)
                    .frame(width: 62, alignment: .trailing)
                    .accessibilityHidden(presentation.size == nil)
                    .accessibilityIdentifier("file-\(side.rawValue)-size-\(entry.name)")
            }
            if columns.showsType {
                Text(presentation.kind)
                    .font(.caption).lineLimit(1)
                    .frame(width: 62, alignment: .leading)
                    .accessibilityIdentifier("file-\(side.rawValue)-type-\(entry.name)")
            }
            if columns.showsModified {
                Text(presentation.modified ?? "—")
                    .font(.caption).monospacedDigit().lineLimit(1)
                    .frame(width: 108, alignment: .trailing)
                    .accessibilityIdentifier("file-\(side.rawValue)-modified-\(entry.name)")
            }
        }
        .frame(minHeight: LayoutDensity.compact.titleHeight)
        .contentShape(Rectangle())
        .help(presentation.help)
        // The row is a container so its id stays on the row while the column
        // cells keep their own ids underneath it.
        .accessibilityElement(children: .contain)
        .accessibilityHint(presentation.detail)
        .accessibilityIdentifier("file-\(side.rawValue)-entry-\(entry.name)")
        // Dragging an unselected row carries only that row; dragging a row
        // inside the current selection carries the whole selection.
        .simultaneousGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard fileDrop.confirmation == nil else { return }
                if draggingFrom == nil {
                    draggingFrom = side
                    let entries = browser.selection.contains(entry.id) ? browser.selected : [entry]
                    startFileDrag(side, entries: entries)
                }
                guard draggingFrom == side else { return }
                if paneFrames.contains(value.location, in: side.other) {
                    fileDrop.hover(side.other, current: fileDropScope)
                } else {
                    fileDrop.leave(side.other)
                }
            }
            .onEnded { value in
                defer { draggingFrom = nil; gestureID = nil }
                guard draggingFrom == side, let id = gestureID else { return }
                guard paneFrames.contains(value.location, in: side.other) else {
                    fileDrop.cancel()
                    return
                }
                fileDrop.finish(id, to: side.other, current: fileDropScope)
            }, including: localShell ? .none : .all)
        .peerDragSource(localShell && files.showsLocalPeer ? files.localPeer : nil, side: side, entry: entry)
        .onTapGesture(count: 2) {
            guard enabled else { return }
            // A directory still enters itself. A regular file now opens the
            // read-only preview instead of handing the file to another app:
            // preview must work the same way on both sides.
            if entry.isDirectory { files.navigate(side, path) }
            else { openPreview(side, entry: entry) }
        }
        .contextMenu {
            if entry.isDirectory {
                Button(L("打开目录")) { files.navigate(side, path) }.disabled(!enabled)
            }
            if entry.kind == .regular {
                Button(L("预览"), systemImage: "doc.text.magnifyingglass") { openPreview(side, entry: entry) }
                    .disabled(!enabled)
                    .accessibilityIdentifier("file-\(side.rawValue)-preview-\(entry.name)")
                Button(L("编辑…"), systemImage: "square.and.pencil") { openEditor(side, entry) }
                    .disabled(!enabled || !browser.settled)
                    .accessibilityIdentifier("file-\(side.rawValue)-edit-\(entry.name)")
            }
            if !session.isLocalShell {
                Button(side == .local ? L("上传到远端") : L("下载到本机")) { prepareTransfer(side, entries: [entry]) }
                    .disabled(!remoteEnabled || !browser.settled || !files.browser(side.other).settled || !entry.transferable || hasPrompt || files.running)
            }
            if side == .remote {
                Button(L("远端权限…")) { openAdvanced(.permissions, entries: [entry]) }
                    .disabled(!enabled || advancedScope == nil)
                if entry.kind == .symlink {
                    Button(L("查看链接目标")) { openAdvanced(.link, entries: [entry]) }
                        .disabled(!enabled || advancedScope == nil)
                }
                Button(L("解析远端路径")) { openAdvanced(.resolved, entries: [entry]) }
                    .disabled(!enabled || advancedScope == nil)
                if workspace.supportsShared("sftp.managed_exchange"), entry.transferable {
                    Button(L("复制到其他主机…")) { prepareExchange(entries: [entry]) }
                        .disabled(!canUseSharedFiles || !browser.settled || !canExchange([entry]))
                }
                Button(L("插入路径到终端")) { session.insertRemotePath(path) }
                    .disabled(!enabled || FilePath.shellQuoted(path) == nil)
            } else {
                localPathActions(path, directory: entry.isDirectory, enabled: enabled)
                Button(L("在 Finder 中显示")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    .disabled(!enabled)
            }
            Divider()
            Button(L("重命名…")) { name(side, browser: browser, entry: entry) }
                .disabled(!enabled || !browser.settled || hasPrompt || files.running)
            Button(L("删除…"), role: .destructive) { delete(side, browser: browser, entries: [entry]) }
                .disabled(!enabled || !browser.settled || hasPrompt || files.running)
        }
    }

    /// The column labels double as independent sort toggles for this side.
    /// They appear and disappear with their column, so a narrow file area
    /// never shows a heading with nothing under it.
    private func columnHeader(_ side: FileSide, columns: FileColumnBudget) -> some View {
        @Bindable var browser = files.browser(side)
        return HStack(spacing: 6) {
            sortButton(side, browser: browser, key: .name, label: L("名称"), width: nil, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            if columns.showsSize {
                sortButton(side, browser: browser, key: .size, label: L("大小"), width: 62, alignment: .trailing)
            }
            if columns.showsType {
                Text(L("类型")).frame(width: 62, alignment: .leading)
            }
            if columns.showsModified {
                sortButton(side, browser: browser, key: .modified, label: L("修改时间"), width: 108, alignment: .trailing)
            }
        }
        .font(.caption2).foregroundStyle(.tertiary)
        .padding(.horizontal, 10).padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(NativeAppColors.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-\(side.rawValue)-columns")
    }

    private func sortButton(_ side: FileSide, browser: FileBrowser, key: FileSortKey,
                            label: String, width: CGFloat?, alignment: Alignment) -> some View {
        let active = browser.sort.key == key
        let hint = L("按\(label)\(browser.sort.direction.label)")
        return Button {
            browser.sort = browser.sort.toggling(key)
        } label: {
            HStack(spacing: 2) {
                Text(label)
                if active { Text(browser.sort.direction.indicator) }
            }
            .frame(width: width, alignment: alignment)
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .help(hint)
        .accessibilityLabel(hint)
        .accessibilityIdentifier("file-\(side.rawValue)-sort-\(key.rawValue)")
    }

    private func previewButton(_ side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        Button(L("预览"), systemImage: "eye") { openPreview(side) }
            .disabled(!enabled || !browser.settled || browser.selectedFile == nil)
            .help(L("预览"))
            .accessibilityIdentifier("file-\(side.rawValue)-preview-selection")
    }

    private func transferButton(_ side: FileSide) -> some View {
        let title = side == .local ? L("上传到远端") : L("下载到本机")
        let target = files.browser(side.other).loadedAbsolutePath
        let remote = "\(FileSide.remote.title) · \(session.host)"
        let source = side == .local ? side.title : remote
        let destination = side == .local ? remote : side.other.title
        let route = "\(source) → \(destination)" + (target.map { " · \($0)" } ?? "")
        return Button(title, systemImage: side == .local ? "arrow.right" : "arrow.left") {
            prepareTransfer(side)
        }
        .disabled(!remoteEnabled || hasPrompt || files.running || files.browser(side).selected.isEmpty || !files.browser(side).settled || !files.browser(side.other).settled)
        .help(title + "\n" + route)
        .accessibilityHint(route)
        .accessibilityIdentifier("file-\(side.rawValue)-transfer")
    }

    /// The transfer strip. It names the original target, keeps its own cancel,
    /// and disappears without cancelling anything when folded.
    private func managedBatchStrip(_ run: ManagedFileBatchRun) -> some View {
        HStack(spacing: 8) {
            Label(run.plan.isExchange ? L("跨主机复制") : L("并行传输"), systemImage: "square.stack.3d.up")
            if run.plan.itemCount > 0 {
                ProgressView(value: Double(run.completed), total: Double(run.plan.itemCount)).frame(width: 90)
            }
            Text("\(run.completed)/\(run.plan.itemCount)").monospacedDigit()
            Spacer()
            if run.running {
                Button(L("暂停")) { run.pause() }.disabled(run.pauseRequested)
            }
            Button(L("查看")) { workspace.sharedFiles.openTransferHistory(workspace: workspace) }
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .accessibilityIdentifier("file-managed-batch-strip")
    }

    private func queueBar(_ task: TransferTask) -> some View {
        let queue = TransferQueuePresentation(task: task, directoryRun: files.directoryRun)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                queueTarget(queue, identifier: "queue-target")
                Spacer(minLength: 4)
                queueDetails(queue, identifier: "queue-details")
                RegionFoldButton(region: .queue, shown: true) { layout.set(.queue, shown: false) }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    queueMetrics(queue, folded: false)
                    Spacer(minLength: 4)
                    queueActions(task)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) { queueMetrics(queue, folded: false) }
                    HStack(spacing: 8) { queueActions(task) }
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .id(task.id)
        .accessibilityIdentifier("queue-bar")
    }

    private func queueTarget(_ queue: TransferQueuePresentation, identifier: String) -> some View {
        Button {
            guard files.task?.id == queue.task.id else { return }
            session.focus()
        } label: {
            Label {
                Text(queue.task.summary).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: queue.task.direction == .local ? "square.and.arrow.up" : "square.and.arrow.down")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
        .buttonStyle(.plain)
        .help(queue.help)
        .accessibilityIdentifier(identifier)
    }

    private func queueDetails(_ queue: TransferQueuePresentation, identifier: String) -> some View {
        let task = queue.task
        return TerminalTransferDetailsButton(task: task, identifier: identifier, queue: queue,
            stopping: files.stopping, locatingIssue: Binding(
                get: { transferIssueToLocate == task.id },
                set: { if !$0 && transferIssueToLocate == task.id { transferIssueToLocate = nil } }
            ))
    }

    @ViewBuilder private func queueMetrics(_ queue: TransferQueuePresentation, folded: Bool) -> some View {
        let task = queue.task
        progressOrState(task, folded: folded)
        Text(queue.completedLabel).monospacedDigit()
            .accessibilityIdentifier(folded ? "queue-completed-folded" : "queue-completed")
        if queue.attentionCount > 0 {
            Button(queue.attentionLabel) { locateTransfer(task) }
                .buttonStyle(.borderless).foregroundStyle(.orange)
                .help(L("定位问题"))
                .accessibilityIdentifier(folded ? "queue-locate-problem-folded" : "queue-locate-problem")
        }
    }

    @ViewBuilder private func queueActions(_ task: TransferTask) -> some View {
        resumeControls(task)
        if files.transferring {
            Button(files.stopping ? L("正在取消…") : L("取消")) {
                if files.task?.id == task.id { files.cancelTransfer() }
            }
            .buttonStyle(.borderless).font(.caption)
            .disabled(files.stopping)
            .accessibilityIdentifier("file-cancel-transfer")
        } else {
            Button { files.dismissTask(task.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel(L("清除这条传输摘要"))
            .accessibilityIdentifier("queue-dismiss")
        }
    }

    @ViewBuilder private func progressOrState(_ task: TransferTask, folded: Bool) -> some View {
        let file = task.progressFile
        if files.stopping || task.state != .finished {
            Text(files.stopping ? L("正在取消…") : task.stateLabel)
                .foregroundStyle(task.state == .failed || task.state == .restartRequired || task.state == .unconfirmed
                                 ? .orange : .secondary)
                .accessibilityIdentifier(folded ? "queue-state-folded" : "queue-state")
        }
        if task.isRunning {
            if let progress = TransferQueueByteProgress(file) {
                if folded {
                    Text(progress.fraction.formatted(.percent.precision(.fractionLength(0))))
                        .accessibilityIdentifier("queue-percent-folded")
                } else {
                    ProgressView(value: progress.fraction).frame(width: 56)
                    Text(progress.label).accessibilityIdentifier("queue-bytes")
                }
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        if !folded, let offset = file?.resumedFrom, offset > 0 {
            Text(L("自 \(Self.bytes(offset)) 继续"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("queue-resumed-from")
        }
    }

    @ViewBuilder private func resumeControls(_ task: TransferTask) -> some View {
        if let remaining = task.directoryRemaining {
            directoryResumeControls(task, remaining: remaining)
        } else if task.state == .unconfirmed {
            verifyTransferButton(task, identifier: "file-verify-transfer")
        } else {
            if task.state == .restartRequired, let file = task.files.first(where: { $0.state == .restartRequired }) {
                let requiresNewSelection = files.streamRequiresNewSelection || file.conflict != nil
                Button(requiresNewSelection ? L("刷新目录") : L("重新开始")) {
                    guard files.task?.id == task.id, !files.running else { return }
                    if requiresNewSelection { files.restartFile(file.id) }
                    else { restarting = file }
                }
                .buttonStyle(.borderless).font(.caption)
                .help(requiresNewSelection ? L("刷新目录后重新选择文件并确认目标。")
                          : L("使用新的 transfer_id 从头复制。之前的部分文件会保留在磁盘上。"))
                .accessibilityIdentifier("file-restart-transfer")
                Image(systemName: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .help(file.reason ?? L("daemon 拒绝继续这个部分文件。"))
                    .accessibilityLabel(L("需要重新开始"))
                    .accessibilityIdentifier("file-restart-reason")
            }
            if !files.transferring, task.continuableCount > 0,
                      let file = task.files.first(where: { $0.canContinue || $0.state == .waiting }) {
                Button(task.continuableCount > 1 ? L("继续传输 \(task.continuableCount) 项") : L("继续传输")) {
                    if files.task?.id == task.id { files.continueResumable() }
                }
                .buttonStyle(.borderless).font(.caption)
                .help(L("用原来的 transfer_id 从已写入的位置继续，不重新复制已完成的字节"))
                .accessibilityIdentifier("file-continue-transfer")
                if let reason = file.reason {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                        .help(reason)
                        .accessibilityLabel(L("失败原因"))
                }
            }
        }
    }

    @ViewBuilder private func foldedResumeButton(_ task: TransferTask) -> some View {
        if let remaining = task.directoryRemaining {
            directoryResumeControls(task, remaining: remaining)
        } else if task.state == .unconfirmed {
            verifyTransferButton(task, identifier: "file-verify-transfer-folded")
        } else if !files.transferring, task.continuableCount > 0 {
            Button(L("继续")) {
                if files.task?.id == task.id { files.continueResumable() }
            }
            .buttonStyle(.borderless).font(.caption2)
            .help(L("用原来的 transfer_id 继续传输"))
            .accessibilityIdentifier("file-continue-transfer-folded")
        }
    }

    private func verifyTransferButton(_ task: TransferTask, identifier: String) -> some View {
        Button(L("刷新核对")) {
            if files.task?.id == task.id { files.verifyTransfer() }
        }
        .buttonStyle(.borderless).font(.caption)
        .disabled(files.running)
        .help(L("上一次请求的结果未知。先刷新目录核对目标，不会自动重发。"))
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private func directoryResumeControls(_ task: TransferTask, remaining: Int) -> some View {
        if remaining > 0 {
            Text(L("剩余 \(remaining) 项"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("file-directory-remaining")
        }
        if let status = files.status, !files.transferring, !files.showsFileNotice, task.state != .finished {
            Text(status)
                .font(.caption).lineLimit(1).truncationMode(.middle).help(status)
                .accessibilityIdentifier("file-directory-status")
        }
        if files.canContinueDirectory, remoteEnabled {
            Button(L("核对并继续")) {
                if files.task?.id == task.id { files.continueDirectoryTransfer() }
            }
            .buttonStyle(.borderless).font(.caption)
            .accessibilityIdentifier("file-directory-continue")
        }
    }

    private func foldedQueueBar(_ task: TransferTask) -> some View {
        let queue = TransferQueuePresentation(task: task, directoryRun: files.directoryRun)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                queueTarget(queue, identifier: "queue-target-folded")
                Spacer(minLength: 4)
                queueMetrics(queue, folded: true)
                queueDetails(queue, identifier: "queue-details-folded")
                foldedQueueActions(task)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    queueTarget(queue, identifier: "queue-target-folded")
                    Spacer(minLength: 4)
                    queueDetails(queue, identifier: "queue-details-folded")
                    RegionFoldButton(region: .queue, shown: false) { layout.set(.queue, shown: true) }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        queueMetrics(queue, folded: true)
                        Spacer(minLength: 4)
                        foldedQueueActions(task, includeFold: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) { queueMetrics(queue, folded: true) }
                        HStack(spacing: 8) { foldedQueueActions(task, includeFold: false) }
                    }
                }
            }
        }
        .font(.caption2)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .id(task.id)
        .accessibilityIdentifier("queue-bar-folded")
    }

    @ViewBuilder private func foldedQueueActions(_ task: TransferTask, includeFold: Bool = true) -> some View {
        foldedResumeButton(task)
        if files.transferring {
            Button(files.stopping ? L("正在取消…") : L("取消")) {
                if files.task?.id == task.id { files.cancelTransfer() }
            }
            .buttonStyle(.borderless)
            .disabled(files.stopping)
            .accessibilityIdentifier("file-cancel-transfer-folded")
        }
        if includeFold {
            RegionFoldButton(region: .queue, shown: false) { layout.set(.queue, shown: true) }
        }
    }

    private func locateTransfer(_ task: TransferTask) {
        guard files.task?.id == task.id, workspace.terminal?.id == session.id else { return }
        transferIssueToLocate = task.id
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            if files.running {
                if let progress = files.progress, let total = progress.total, total > 0 {
                    ProgressView(value: Double(min(progress.bytes, total)), total: Double(total))
                        .frame(width: 75)
                    Text("\(Self.bytes(progress.bytes)) / \(Self.bytes(total))").monospacedDigit()
                } else {
                    ProgressView().controlSize(.mini)
                }
            } else if files.failed {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text(files.status ?? "").lineLimit(2).textSelection(.enabled)
                .help(files.status ?? "")
                .accessibilityIdentifier("file-status")
            Spacer()
            if !localShell && files.transferring {
                Button(files.stopping ? L("正在取消…") : L("取消传输")) { files.cancelTransfer() }
                    .disabled(files.stopping).accessibilityIdentifier("file-cancel-transfer")
            }
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func name(_ side: FileSide, browser: FileBrowser, entry: FileEntry? = nil) {
        newName = entry?.name ?? ""
        naming = NameAction(side: side, directory: browser.path, entry: entry)
    }

    // MARK: - Preview

    /// Opens a read-only preview for one row. A directory still enters itself on
    /// double-click; only a regular file is ever previewed.
    private func openPreview(_ side: FileSide, entry: FileEntry) {
        guard side == .local || remoteEnabled else { return }
        guard entry.kind == .regular else {
            files.note(entry.isDirectory ? L("目录不能预览；双击进入") : L("只能预览普通文件"))
            return
        }
        // A double click or a context-menu preview can precede SwiftUI's
        // selection update. Keep Space bound to the file just opened.
        files.browser(side).selection = [entry.id]
        files.previewFile(side, entry: entry)
    }

    /// Space previews whatever the focused list has selected. With no single
    /// regular file selected the keystroke is consumed and explained, rather
    /// than silently doing nothing.
    private func openPreview(_ side: FileSide) {
        guard side == .local || remoteEnabled else { return }
        let browser = files.browser(side)
        guard browser.hasListing else { return }
        guard let entry = browser.selectedFile else {
            files.note(browser.selected.isEmpty ? L("先选中一个普通文件再按空格预览") : L("一次只能预览一个普通文件"))
            return
        }
        files.previewFile(side, entry: entry)
    }

    /// Esc closes the preview and hands focus back to the list it came from, so
    /// the row and its scroll position are exactly where they were.
    @discardableResult
    private func closePreview() -> Bool {
        guard files.preview.isPresented else { return false }
        let side = files.preview.request?.side
        files.preview.close()
        focusedSide = side
        return true
    }

    // MARK: - Remote text editing (F27)

    private func editButton(_ side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        let selected = browser.selectedFile
        return Button(L("编辑"), systemImage: "square.and.pencil") {
            if let selected { openEditor(side, selected) }
        }
        .disabled(!enabled || !browser.settled || selected == nil)
        .help(editHelp(side))
        .accessibilityIdentifier("file-\(side.rawValue)-edit")
    }

    private func editHelp(_ side: FileSide) -> String {
        if side == .local { return L("编辑选中的本机文本文件（保存带版本冲突检查）") }
        return workspace.remoteEditors.supportsBoundEditing(workspace)
            ? L("编辑选中的远端文本文件（保存带版本冲突检查）")
            : L("编辑远端文本文件（当前 daemon 若不支持路由绑定将明确降级）")
    }

    private func openEditor(_ side: FileSide, _ entry: FileEntry) {
        guard entry.kind == .regular, side == .local || remoteEnabled else { return }
        let browser = files.browser(side)
        guard browser.settled else { return }
        files.preview.close()
        browser.selection = [entry.id]
        if side == .local {
            if workspace.remoteEditors.openLocalEditor(session: session, directory: browser.path, entry: entry) == nil {
                files.note(L("无法打开本机文件编辑器。"))
            }
        } else if workspace.remoteEditors.openEditor(session: session, directory: browser.path, entry: entry) == nil {
            files.note(L("无法打开远程编辑器：缺少主机路由或服务实例。"))
        }
    }

    private func entryForEditor(_ draft: RemoteDraftModel) -> FileEntry? {
        guard draft.fileSide == .local || (remoteEnabled && draft.paneID == session.id) else { return nil }
        let browser = files.browser(draft.fileSide)
        guard browser.settled else { return nil }
        return browser.entries.first {
            $0.kind == .regular && FilePath.join(browser.path, $0.name).utf8.elementsEqual(draft.path.utf8)
        }
    }

    private func editorPreviewAllowed(for draft: RemoteDraftModel) -> Bool {
        guard draft.fileSide == .local || files.canPreview, let entry = entryForEditor(draft) else { return false }
        return entry.size.map { $0 <= FilePreviewPlanner.byteLimit } ?? true
    }

    private func editorPreviewAction(for draft: RemoteDraftModel) -> (() -> Void)? {
        guard editorPreviewAllowed(for: draft), let entry = entryForEditor(draft) else { return nil }
        return {
            guard draft.requestClose() else { return }
            workspace.remoteEditors.activeDraftID = nil
            files.previewFile(draft.fileSide, entry: entry)
        }
    }

    private func editorDownloadAction(for draft: RemoteDraftModel) -> (() -> Void)? {
        guard draft.fileSide == .remote, let entry = entryForEditor(draft), entry.transferable else { return nil }
        return {
            guard draft.requestClose() else { return }
            workspace.remoteEditors.activeDraftID = nil
            self.prepareTransfer(.remote, entries: [entry])
        }
    }

    private func confirmName(_ action: NameAction) {
        guard FilePath.validName(newName) else { return }
        naming = nil
        let path = FilePath.join(action.directory, newName)
        if let entry = action.entry {
            guard !entry.name.utf8.elementsEqual(newName.utf8) else { return }
            files.change(action.side, FileRequest(operation: .rename, path: FilePath.join(action.directory, entry.name), to: path),
                         label: L("已重命名为 \(newName)"))
        } else {
            files.change(action.side, FileRequest(operation: .mkdir, path: path), label: L("已创建目录 \(newName)"))
        }
    }

    private func delete(_ side: FileSide, browser: FileBrowser, entries: [FileEntry]) {
        deleting = DeleteAction(side: side, directory: browser.path, entries: entries)
    }

    private func prepareTransfer(_ side: FileSide, entries: [FileEntry]? = nil, managed: Bool = false) {
        let preview = managed || useParallelTransfers
        do { dispatchTransfer(try files.plan(side, entries: entries, managedPreview: preview), managed: preview) }
        catch { files.report(error) }
    }

    private var useParallelTransfers: Bool {
        canUseBackgroundTransfers && parallelPreference.wrappedValue
    }

    private func canPrepareBackground(from side: FileSide) -> Bool {
        canUseSharedFiles && files.local.settled && files.remote.settled && !files.browser(side).selected.isEmpty &&
            (workspace.remoteServiceName == nil || workspace.backgroundFileTransfers.canPrepare)
    }

    /// A drop already has a validated source and destination. The receiving
    /// column must never be used as the source of a second plan.
    private func dispatchTransfer(_ plan: FileTransferPlan, managed: Bool = false) {
        guard !preparingManagedBatch else { return }
        if managed {
            if workspace.remoteServiceName == nil { prepareManaged(plan) }
            else { prepareBackground(plan) }
        } else if plan.entries.count == 1 || plan.replacing.isEmpty ||
                    (files.canMergeDirectories && plan.entries.contains(where: \.isDirectory)) {
            files.transfer(plan, host: session.host)
        } else {
            replacing = plan
        }
    }

    private var fileDropScope: FilePaneDrop.Scope? {
        guard remoteEnabled, workspace.supportsTerminalFiles, workspace.isPresentedService,
              workspace.terminal?.id == session.id, layout.visible(.files),
              let terminal = files.sessionID, let revision = files.revision, revision == workspace.hostRevision,
              files.local.settled, files.local.error == nil, files.remote.settled, files.remote.error == nil,
              !files.running, !hasOtherFilePrompt, !preparingManagedBatch,
              files.directoryPreview == nil, !files.preview.isPresented, !files.recoveryPresented,
              workspace.remoteEditors.activeDraft == nil else { return nil }
        let managed = useParallelTransfers
        if managed {
            guard workspace.hosts.contains(where: { $0.name == session.host && session.matches($0) }),
                  workspace.remoteServiceName == nil || workspace.backgroundFileTransfers.canPrepare else { return nil }
        } else if (files.directoryRun?.remaining ?? 0) > 0 {
            return nil
        }
        return FilePaneDrop.Scope(paneID: files.paneID, sessionID: terminal, revision: revision,
            workspaceInstance: workspace.instanceToken, daemonInstance: workspace.daemonHealth?.instanceId,
            service: workspace.remoteServiceName, localDirectory: Data(files.local.path.utf8),
            remoteDirectory: Data(files.remote.path.utf8), managed: managed)
    }

    private var dropChangedMessage: String {
        L("拖放已失效：文件或落点已变化，未发送传输。")
    }

    private func startFileDrag(_ side: FileSide, entries: [FileEntry]) {
        guard fileDrop.confirmation == nil else { return }
        fileDrop.cancel()
        gestureID = nil
        guard let scope = fileDropScope,
              let payload = files.dragPayload(side, entries: entries, host: session.host) else { return }
        do {
            let plan = try files.planDrop(payload, targetSide: side.other, managedPreview: scope.managed)
            gestureID = fileDrop.begin(payload, plan: plan, scope: scope)?.id
        } catch {
            files.note(error.localizedDescription)
        }
    }

    private func confirmDrop(_ id: UUID) {
        guard fileDrop.confirmation?.id == id else { return }
        guard let gesture = fileDrop.consumeConfirmation(id, current: fileDropScope) else {
            files.note(dropChangedMessage)
            return
        }
        do {
            let plan = try files.planDrop(gesture.payload, targetSide: gesture.target,
                                          managedPreview: gesture.scope.managed)
            guard gesture.matches(plan) else { files.note(dropChangedMessage); return }
            dispatchTransfer(plan, managed: gesture.scope.managed)
        } catch {
            files.note(error.localizedDescription)
        }
    }

    private func dropDetails(_ gesture: FilePaneDrop.Gesture, destinationID: String) -> some View {
        let source = gesture.payload.side.title
        let target = gesture.target.title
        let count = gesture.entries.count
        let service = gesture.scope.service ?? L("本地 daemon")
        let host = gesture.payload.host
        let destination = gesture.payload.destination
        return VStack(alignment: .leading, spacing: 3) {
            Text(L("\(source) → \(target) · 复制 \(count) 项")).fontWeight(.semibold)
            Text(L("服务：\(service) · 主机：\(host)"))
            Text(L("目标目录：\(destination)"))
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(destination)
                .accessibilityIdentifier(destinationID)
        }
        .font(.caption)
    }

    private func dropConfirmation(_ gesture: FilePaneDrop.Gesture) -> some View {
        HStack(spacing: 8) {
            dropDetails(gesture, destinationID: "file-drop-destination")
            Spacer(minLength: 4)
            Button(L("取消"), action: fileDrop.cancel)
                .accessibilityIdentifier("file-drop-cancel")
            Button(L("复制")) { confirmDrop(gesture.id) }
                .buttonStyle(.borderedProminent)
                .disabled(gesture.scope != fileDropScope)
                .accessibilityIdentifier("file-drop-confirm")
        }
        .padding(8)
        .onExitCommand(perform: fileDrop.cancel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-drop-confirmation")
    }

    private func chooseLocalFolder() {
        guard let window = session.view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = URL(fileURLWithPath: files.local.path, isDirectory: true)
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let path = panel.url?.path { files.navigate(.local, path) }
        }
    }

    private static func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .file)
    }
}

struct TerminalTransferDetailsButton: View {
    let task: TransferTask
    let identifier: String
    var queue: TransferQueuePresentation? = nil
    var stopping = false
    var locatingIssue: Binding<Bool> = .constant(false)
    @State private var showingDetails = false

    var body: some View {
        let presentation = queue ?? TransferQueuePresentation(task: task)
        HStack(spacing: 5) {
            Button(L("详情"), systemImage: "info.circle") { showingDetails.toggle() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(presentation.help)
                .accessibilityIdentifier(identifier)
                .popover(isPresented: Binding(
                    get: { showingDetails || locatingIssue.wrappedValue },
                    set: {
                        if !$0 {
                            showingDetails = false
                            locatingIssue.wrappedValue = false
                        }
                    }
                )) { details(presentation).id(task.id) }
            if let url = task.localDestinationURL {
                Button(L("在 Finder 中显示"), systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(L("在 Finder 中显示"))
                .accessibilityIdentifier(identifier + "-finder")
            }
        }
        .font(.caption)
    }

    private func details(_ presentation: TransferQueuePresentation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.fileName).font(.headline).textSelection(.enabled)
                .lineLimit(2).truncationMode(.middle).help(task.fileName)
                .accessibilityIdentifier(identifier + "-file")
            Text(L("\(task.label) · \(task.endpointRoute)"))
                .lineLimit(1).truncationMode(.middle).help(task.endpointRoute)
                .accessibilityIdentifier(identifier + "-route")
            Text(presentation.statusSummary(stopping: stopping))
                .foregroundStyle(.secondary)
            Text(L("目标")).font(.caption).foregroundStyle(.secondary)
            Text(task.destinationPath).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                .lineLimit(2).truncationMode(.middle).help(task.destinationPath)
                .accessibilityIdentifier(identifier + "-destination-path")
            TransferQueueRows(queue: presentation, identifier: identifier, locatingIssue: locatingIssue.wrappedValue)
                .frame(maxHeight: 295, alignment: .topLeading)
        }
        .frame(width: 375, alignment: .leading)
        .padding(12)
    }
}


/// SwiftUI List rows and HSplitView columns can live in separate hosting
/// views. Measure each target in the window at the time of the gesture.
@MainActor private final class TerminalPaneFrames {
    weak var local: NSView?
    weak var remote: NSView?

    func frame(_ side: FileSide) -> CGRect? {
        guard let pane = side == .local ? local : remote, let content = pane.window?.contentView,
              !pane.isHiddenOrHasHiddenAncestor else { return nil }
        var rect = pane.convert(pane.visibleRect, to: content)
        if !content.isFlipped { rect.origin.y = content.bounds.maxY - rect.maxY }
        return rect
    }

    func contains(_ point: CGPoint, in side: FileSide) -> Bool {
        frame(side)?.contains(point) == true
    }
}

private struct TerminalPaneAnchor: NSViewRepresentable {
    let side: FileSide
    let frames: TerminalPaneFrames

    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        if side == .local { frames.local = view }
        else { frames.remote = view }
    }
}
