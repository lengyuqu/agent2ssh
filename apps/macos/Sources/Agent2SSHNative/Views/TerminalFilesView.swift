import SwiftUI

struct TerminalFilesView: View {
    let session: TerminalSession
    @Bindable var layout: LayoutPreferences
    let enabled: Bool
    let close: () -> Void
    @State private var naming: NameAction?
    @State private var deleting: DeleteAction?
    @State private var replacing: FileTransferPlan?
    @State private var newName = ""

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
    private var remoteEnabled: Bool { enabled && session.canUseFiles }

    var body: some View {
        VStack(spacing: 0) {
            if layout.shown(.filebar) { fileBar }
            else { foldedFileBar }
            Divider()
            // The columns are budgeted from the *file area's* width, not each
            // side's: the spec's thresholds are about the panel as a whole, and
            // measuring per side would hide the size column at the default
            // window size while the design shows all four columns there.
            GeometryReader { geometry in
                let columns = FileColumnBudget(width: geometry.size.width)
                HSplitView {
                    pane(.local, columns: columns)
                        .frame(minWidth: 170, maxWidth: .infinity, maxHeight: .infinity)
                    pane(.remote, columns: columns)
                        .frame(minWidth: 195, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if hasPrompt {
                Divider()
                prompt
            }
            // The transfer strip is resident whenever this pane has a task, so
            // progress stays visible while the file list is scrolled or a
            // prompt is open. Folding `queue` collapses it to a one-line
            // summary instead of removing it, and never cancels the transfer.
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
        .task(id: remoteEnabled) {
            if remoteEnabled || !files.local.hasListing { files.loadInitial() }
        }
    }

    private var hasPrompt: Bool { naming != nil || deleting != nil || replacing != nil }

    /// The full file bar: the read-only binding header plus the panel actions.
    private var fileBar: some View {
        HStack(spacing: 8) {
            Label("文件", systemImage: "folder").font(.headline)
            Text(session.title).foregroundStyle(.secondary).lineLimit(1)
            Label("跟随当前窗格", systemImage: "link")
                .font(.caption).foregroundStyle(.tertiary).labelStyle(.titleAndIcon)
                .help("文件面板始终跟随当前活动终端的 SSH 连接")
            Spacer()
            Button("返回终端", systemImage: "arrow.up.left") { session.focus() }
                .labelStyle(.iconOnly)
                .help("将焦点移回终端")
                .accessibilityIdentifier("focus-terminal")
            Button("收起文件", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("close-files")
            RegionFoldButton(region: .filebar, shown: true) { layout.set(.filebar, shown: false) }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    /// With the file bar folded the panel keeps a read-only target, the restore
    /// entry and the close button — the three things a user still needs.
    private var foldedFileBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
            Text("文件 · \(session.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Button("收起文件", systemImage: "xmark", action: close)
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("close-files")
            RegionFoldButton(region: .filebar, shown: false) { layout.set(.filebar, shown: true) }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    @ViewBuilder private var prompt: some View {
        if let action = naming {
            HStack(spacing: 8) {
                Text(action.entry == nil ? "新建目录" : "重命名").fontWeight(.semibold)
                TextField("名称", text: $newName)
                    .accessibilityIdentifier("file-name-input")
                Spacer()
                Button("取消") { naming = nil }.accessibilityIdentifier("file-prompt-cancel")
                Button("确定") { confirmName(action) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!FilePath.validName(newName) || (action.side == .remote && !remoteEnabled))
                    .accessibilityIdentifier("file-name-commit")
            }.padding(8)
        } else if let plan = replacing {
            let names = plan.entries.filter { plan.replacing.contains($0.id) }.map(\.name).joined(separator: "、")
            confirmation(title: "覆盖目标文件？", detail: "\(plan.direction.other.title) · \(plan.destination) · \(names)",
                         button: "覆盖", id: "file-confirm-replace", enabled: remoteEnabled,
                         cancel: { replacing = nil }) {
                replacing = nil
                files.transfer(plan, host: session.host)
            }
        } else if let action = deleting {
            let names = action.entries.map(\.name).joined(separator: "、")
            confirmation(title: "永久删除？", detail: "\(action.side.title) · \(action.directory) · \(names)",
                         button: action.hasDirectory ? "删除目录及内容" : "删除", id: "file-confirm-delete",
                         enabled: action.side == .local || remoteEnabled, cancel: { deleting = nil }) {
                deleting = nil
                let paths = action.entries.map { FilePath.join(action.directory, $0.name) }
                let directories = Set(action.entries.filter(\.isDirectory).map { FilePath.join(action.directory, $0.name) })
                files.remove(action.side, paths: paths, directories: directories, recursive: action.hasDirectory)
            }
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
            Button("取消", action: cancel).accessibilityIdentifier("file-prompt-cancel")
            Button(button, role: .destructive, action: confirm)
                .buttonStyle(.bordered).tint(.red).disabled(!enabled).accessibilityIdentifier(id)
        }
        .padding(8)
        .background(.orange.opacity(0.10))
    }

    private func pane(_ side: FileSide, columns: FileColumnBudget) -> some View {
        @Bindable var browser = files.browser(side)
        let sideEnabled = side == .local || remoteEnabled
        return paneBody(side, browser: browser, sideEnabled: sideEnabled, columns: columns)
    }

    /// The file list's columns are chosen from the width the file area really
    /// has, per the spec: type above 960, modification time above 760, size
    /// from 550. A column that does not fit is hidden, never clipped.
    private func paneBody(_ side: FileSide, browser: FileBrowser, sideEnabled: Bool,
                          columns: FileColumnBudget) -> some View {
        @Bindable var browser = browser
        return VStack(spacing: 0) {
            if layout.shown(side == .local ? .local : .remote) {
            HStack(spacing: 8) {
                Text(side.title).font(.subheadline.weight(.semibold))
                Spacer()
                if side == .remote {
                    Button("终端目录", systemImage: "scope") {
                        if let cwd = session.cwd { files.navigate(.remote, cwd) }
                    }.disabled(session.cwd == nil || !sideEnabled)
                        .help(session.cwd.map { "打开终端报告的目录 \($0)" } ?? "远端 Shell 尚未报告工作目录")
                        .accessibilityIdentifier("file-terminal-directory")
                } else {
                    Button("选目录", systemImage: "folder.badge.gearshape") { chooseLocalFolder() }
                        .help("用 Finder 选取本机目录")
                        .accessibilityIdentifier("file-local-choose")
                }
                TextField("筛选名称", text: $browser.filter)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .frame(minWidth: 50, idealWidth: 100, maxWidth: 115)
                    .accessibilityIdentifier("file-\(side.rawValue)-filter")
                transferButton(side)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8).padding(.vertical, 4)
            HStack(spacing: 6) {
                Button("后退", systemImage: "chevron.left") {
                    if let previous = browser.history.last { files.navigate(side, previous, back: true) }
                }.disabled(browser.history.isEmpty || !sideEnabled)
                Button("上一级", systemImage: "arrow.up") {
                    files.navigate(side, FilePath.parent(browser.path))
                }.disabled(browser.path == "/" || !browser.hasListing || !sideEnabled)
                    .accessibilityIdentifier("file-\(side.rawValue)-up")
                TextField(side == .local ? "本机绝对路径" : "远端绝对路径", text: $browser.draft)
                    .font(.system(.caption, design: .monospaced))
                    .accessibilityIdentifier("file-\(side.rawValue)-path")
                    .onSubmit { if !hasPrompt { files.navigate(side, browser.draft) } }
                    .disabled(!sideEnabled || hasPrompt)
                Button("前往目录", systemImage: "arrow.right") { files.navigate(side, browser.draft) }
                    .disabled(!sideEnabled || hasPrompt).accessibilityIdentifier("file-\(side.rawValue)-go")
                Button("刷新", systemImage: "arrow.clockwise") { files.navigate(side, browser.path) }
                    .disabled(!sideEnabled)
                    .accessibilityIdentifier("file-\(side.rawValue)-refresh")
                actions(side, browser: browser, enabled: sideEnabled && browser.settled)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 8).padding(.bottom, 4)
            } else {
                foldedToolbar(side, browser: browser)
            }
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
                Text(session.isClosed ? "SSH 已断开" : "等待终端连接")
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
                List(selection: $browser.selection) {
                    ForEach(browser.visible) { entry in
                        row(entry, side: side, browser: browser, enabled: sideEnabled, columns: columns)
                            .tag(entry.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .accessibilityIdentifier("file-\(side.rawValue)-list")
                .overlay {
                    if browser.loading && !browser.hasListing {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }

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
                 ? (session.isClosed ? "SSH 已断开，无法浏览远端文件。" : "等待终端连接后浏览远端文件。")
                 : (policy ?? "无法读取此目录"))
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .accessibilityIdentifier("file-\(side.rawValue)-unavailable-text")
            if side == .remote && remoteEnabled && policy == nil {
                Button("重试") { files.navigate(side, browser.path) }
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
            Text(browser.filter.isEmpty ? "空目录" : "没有匹配的项目")
                .font(.callout).foregroundStyle(.secondary)
            if !browser.filter.isEmpty {
                Button("清除筛选") { browser.filter = "" }.buttonStyle(.link).font(.caption)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("file-\(side.rawValue)-empty")
    }

    /// One side's toolbar folded: the confirmed path and the list stay, and the
    /// side's primary direction remains available from the row context menu.
    private func foldedToolbar(_ side: FileSide, browser: FileBrowser) -> some View {
        HStack(spacing: 6) {
            Image(systemName: side == .local ? "laptopcomputer" : "server.rack")
                .font(.caption).foregroundStyle(.secondary)
            Text(browser.path).font(.system(.caption, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            Spacer()
            RegionFoldButton(region: side == .local ? .local : .remote, shown: false) {
                layout.set(side == .local ? .local : .remote, shown: true)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .help("\(side.title)工具栏已收起，路径仍为 \(browser.path)")
    }

    private func actions(_ side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        Menu {
            Button("新建目录…", systemImage: "folder.badge.plus") { name(side, browser: browser) }
                .disabled(!enabled || !browser.hasListing || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-mkdir")
            Button("重命名…", systemImage: "pencil") { name(side, browser: browser, entry: browser.selected.first) }
                .disabled(!enabled || browser.selected.count != 1 || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-rename")
            Button("删除…", systemImage: "trash", role: .destructive) { delete(side, browser: browser, entries: browser.selected) }
                .disabled(!enabled || browser.selected.isEmpty || hasPrompt || files.running)
                .accessibilityIdentifier("file-\(side.rawValue)-delete")
            if side == .remote {
                Button("插入路径到终端", systemImage: "terminal") {
                    if let entry = browser.selected.first { session.insertRemotePath(FilePath.join(browser.path, entry.name)) }
                }.disabled(!enabled || browser.selected.count != 1)
            }
            Divider()
            Toggle("显示隐藏文件", isOn: Binding(get: { browser.showHidden }, set: { browser.showHidden = $0 }))
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("\(side.title)文件操作")
        .accessibilityIdentifier("file-\(side.rawValue)-actions")
    }

    /// One file row. Name and icon always show; size, type and modification
    /// time appear as the file area's width allows, per the spec's thresholds.
    private func row(_ entry: FileEntry, side: FileSide, browser: FileBrowser, enabled: Bool,
                     columns: FileColumnBudget) -> some View {
        let path = FilePath.join(browser.path, entry.name)
        return HStack(spacing: 6) {
            Image(systemName: symbol(entry)).foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if columns.showsSize, let size = entry.size, entry.kind == .regular {
                Text(Self.bytes(size))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .frame(width: 62, alignment: .trailing)
                    .accessibilityIdentifier("file-\(side.rawValue)-size-\(entry.name)")
            }
            if columns.showsType {
                Text(Self.kind(entry))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(width: 62, alignment: .leading)
                    .accessibilityIdentifier("file-\(side.rawValue)-type-\(entry.name)")
            }
            if columns.showsModified {
                Text(Self.modified(entry))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    .frame(width: 108, alignment: .trailing)
                    .accessibilityIdentifier("file-\(side.rawValue)-modified-\(entry.name)")
            }
        }
        .contentShape(Rectangle())
        .help(entry.modifiedUnix.map {
            "\(entry.name) · \(Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened))"
        } ?? entry.name)
        // The row is a container so its id stays on the row while the column
        // cells keep their own ids underneath it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-\(side.rawValue)-entry-\(entry.name)")
        .onTapGesture(count: 2) {
            guard enabled else { return }
            if entry.isDirectory { files.navigate(side, path) }
            else if side == .local && entry.kind == .regular { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        }
        .contextMenu {
            if entry.isDirectory {
                Button("打开目录") { files.navigate(side, path) }.disabled(!enabled)
            }
            Button(side == .local ? "上传到远端" : "下载到本机") { prepareTransfer(side, entries: [entry]) }
                .disabled(!remoteEnabled || !browser.settled || !files.browser(side.other).settled || !entry.transferable || hasPrompt || files.running)
            if side == .remote {
                Button("插入路径到终端") { session.insertRemotePath(path) }
                    .disabled(!enabled || FilePath.shellQuoted(path) == nil)
            } else {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            }
            Divider()
            Button("重命名…") { name(side, browser: browser, entry: entry) }
                .disabled(!enabled || !browser.settled || hasPrompt || files.running)
            Button("删除…", role: .destructive) { delete(side, browser: browser, entries: [entry]) }
                .disabled(!enabled || !browser.settled || hasPrompt || files.running)
        }
    }

    /// The column labels. They appear and disappear with their column, so a
    /// narrow file area never shows a heading with nothing under it.
    private func columnHeader(_ side: FileSide, columns: FileColumnBudget) -> some View {
        HStack(spacing: 6) {
            Text("名称")
            Spacer(minLength: 4)
            if columns.showsSize {
                Text("大小").frame(width: 62, alignment: .trailing)
            }
            if columns.showsType {
                Text("类型").frame(width: 62, alignment: .leading)
            }
            if columns.showsModified {
                Text("修改时间").frame(width: 108, alignment: .trailing)
            }
        }
        .font(.caption2).foregroundStyle(.tertiary)
        .padding(.horizontal, 10).padding(.vertical, 3)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.25))
        .accessibilityIdentifier("file-\(side.rawValue)-columns")
        .accessibilityHidden(true)
    }

    private func transferButton(_ side: FileSide) -> some View {
        Button(side == .local ? "上传" : "下载", systemImage: side == .local ? "square.and.arrow.up" : "square.and.arrow.down") {
            prepareTransfer(side)
        }
        .disabled(!remoteEnabled || hasPrompt || files.running || files.browser(side).selected.isEmpty || !files.browser(side).settled || !files.browser(side.other).settled)
        .accessibilityIdentifier("file-\(side.rawValue)-transfer")
    }

    /// The transfer strip. It names the original target, keeps its own cancel,
    /// and disappears without cancelling anything when folded.
    private func queueBar(_ task: TransferTask) -> some View {
        HStack(spacing: 9) {
            Image(systemName: task.direction == .local ? "square.and.arrow.up" : "square.and.arrow.down")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                session.focus()
            } label: {
                Text(task.summary).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help("\(task.summary)\n目标 \(task.destination)")
            .accessibilityIdentifier("queue-target")
            if task.isRunning {
                if let bytes = task.bytes, let total = task.total, total > 0 {
                    ProgressView(value: Double(min(bytes, total)), total: Double(total))
                        .frame(width: 80)
                    Text("\(Self.bytes(bytes)) / \(Self.bytes(total))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.mini)
                }
            } else {
                Text(Self.taskState(task.state))
                    .font(.caption)
                    .foregroundStyle(task.state == .failed ? .orange : .secondary)
            }
            Spacer(minLength: 4)
            if files.transferring {
                Button(files.stopping ? "正在取消…" : "取消") { files.cancelTransfer() }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(files.stopping)
                    .accessibilityIdentifier("file-cancel-transfer")
            } else {
                Button { files.dismissTask(task.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 9))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("清除这条传输摘要")
                .accessibilityIdentifier("queue-dismiss")
            }
            RegionFoldButton(region: .queue, shown: true) { layout.set(.queue, shown: false) }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .accessibilityIdentifier("queue-bar")
    }

    private static func taskState(_ state: TransferTask.State) -> String {
        switch state {
        case .running: "进行中"
        case .finished: "已完成"
        case .failed: "已失败"
        case .cancelled: "已取消"
        }
    }

    /// The folded transfer strip: one line with the frozen target and the
    /// percentage, plus the restore entry. A running transfer stays cancellable
    /// from here, because folding the strip must not take away the only way to
    /// stop the work.
    private func foldedQueueBar(_ task: TransferTask) -> some View {
        HStack(spacing: 8) {
            Image(systemName: task.direction == .local ? "square.and.arrow.up" : "square.and.arrow.down")
                .font(.caption2).foregroundStyle(.secondary)
            Button { locateTransfer(task) } label: {
                Text(task.summary).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help("\(task.summary)\n目标 \(task.destination)")
            .accessibilityIdentifier("queue-target-folded")
            if task.isRunning, let bytes = task.bytes, let total = task.total, total > 0 {
                Text("\(Int((Double(min(bytes, total)) / Double(total) * 100).rounded()))%")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text(Self.taskState(task.state)).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if files.transferring {
                Button(files.stopping ? "正在取消…" : "取消") { files.cancelTransfer() }
                    .buttonStyle(.borderless).font(.caption2)
                    .disabled(files.stopping)
                    .accessibilityIdentifier("file-cancel-transfer-folded")
            }
            RegionFoldButton(region: .queue, shown: false) { layout.set(.queue, shown: true) }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .accessibilityIdentifier("queue-bar-folded")
    }

    private func locateTransfer(_ task: TransferTask) {
        session.focus()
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
            if files.transferring {
                Button(files.stopping ? "正在取消…" : "取消传输") { files.cancelTransfer() }
                    .disabled(files.stopping).accessibilityIdentifier("file-cancel-transfer")
            }
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 4)
    }

    private func symbol(_ entry: FileEntry) -> String {
        switch entry.kind {
        case .directory: "folder.fill"
        case .regular: "doc"
        case .symlink: "link"
        case .other: "questionmark.square"
        }
    }

    /// The "类型" column. It reports the kind the daemon actually sent and, for
    /// a regular file, its extension — never a guess about the content.
    private static func kind(_ entry: FileEntry) -> String {
        switch entry.kind {
        case .directory:
            return "文件夹"
        case .symlink:
            return "链接"
        case .other:
            return "其他"
        case .regular:
            let suffix = (entry.name as NSString).pathExtension
            return suffix.isEmpty ? "文件" : "\(suffix.uppercased()) 文件"
        }
    }

    /// The modification time, when the server reported one. No placeholder is
    /// invented for a listing that carries no timestamp.
    private static func modified(_ entry: FileEntry) -> String {
        guard let unix = entry.modifiedUnix else { return "—" }
        return Date(timeIntervalSince1970: unix).formatted(date: .numeric, time: .shortened)
    }

    private func name(_ side: FileSide, browser: FileBrowser, entry: FileEntry? = nil) {
        newName = entry?.name ?? ""
        naming = NameAction(side: side, directory: browser.path, entry: entry)
    }

    private func confirmName(_ action: NameAction) {
        guard FilePath.validName(newName) else { return }
        naming = nil
        let path = FilePath.join(action.directory, newName)
        if let entry = action.entry {
            guard !entry.name.utf8.elementsEqual(newName.utf8) else { return }
            files.change(action.side, FileRequest(operation: .rename, path: FilePath.join(action.directory, entry.name), to: path),
                         label: "已重命名为 \(newName)")
        } else {
            files.change(action.side, FileRequest(operation: .mkdir, path: path), label: "已创建目录 \(newName)")
        }
    }

    private func delete(_ side: FileSide, browser: FileBrowser, entries: [FileEntry]) {
        deleting = DeleteAction(side: side, directory: browser.path, entries: entries)
    }

    private func prepareTransfer(_ side: FileSide, entries: [FileEntry]? = nil) {
        do {
            let plan = try files.plan(side, entries: entries)
            if plan.replacing.isEmpty { files.transfer(plan, host: session.host) }
            else { replacing = plan }
        } catch { files.report(error) }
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
