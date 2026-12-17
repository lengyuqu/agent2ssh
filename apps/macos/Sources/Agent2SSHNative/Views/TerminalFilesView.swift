import SwiftUI

struct TerminalFilesView: View {
    let session: TerminalSession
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
            HStack(spacing: 9) {
                Label("文件", systemImage: "folder").font(.headline)
                Text(session.title).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("返回终端", systemImage: "arrow.up.left") { session.focus() }
                    .labelStyle(.iconOnly)
                    .help("将焦点移回终端")
                    .accessibilityIdentifier("focus-terminal")
                Button("收起文件", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("close-files")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            HSplitView {
                pane(.local).frame(minWidth: 170, maxWidth: .infinity, maxHeight: .infinity)
                pane(.remote).frame(minWidth: 195, maxWidth: .infinity, maxHeight: .infinity)
            }
            if hasPrompt {
                Divider()
                prompt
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
                files.transfer(plan)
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

    private func pane(_ side: FileSide) -> some View {
        @Bindable var browser = files.browser(side)
        let sideEnabled = side == .local || remoteEnabled
        return VStack(spacing: 0) {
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
            if let error = browser.error {
                Text(error).font(.caption).foregroundStyle(.red)
                    .lineLimit(2).help(error).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.bottom, 4)
                    .accessibilityIdentifier("file-\(side.rawValue)-error")
            }
            Divider()
            if side == .remote && !sideEnabled && !browser.hasListing {
                Text(session.isClosed ? "SSH 已断开" : "等待终端连接")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $browser.selection) {
                    ForEach(browser.visible) { entry in
                        row(entry, side: side, browser: browser, enabled: sideEnabled)
                            .tag(entry.id)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
                .accessibilityIdentifier("file-\(side.rawValue)-list")
                .overlay {
                    if browser.loading && !browser.hasListing {
                        ProgressView().controlSize(.small)
                    } else if browser.hasListing && browser.visible.isEmpty {
                        Text("空目录").font(.callout).foregroundStyle(.secondary).allowsHitTesting(false)
                    }
                }
            }
        }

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

    private func row(_ entry: FileEntry, side: FileSide, browser: FileBrowser, enabled: Bool) -> some View {
        let path = FilePath.join(browser.path, entry.name)
        return HStack(spacing: 6) {
            Image(systemName: symbol(entry)).foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            if let size = entry.size, entry.kind == .regular {
                Spacer(minLength: 4)
                Text(Self.bytes(size)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .contentShape(Rectangle())
        .help(entry.modifiedUnix.map {
            "\(entry.name) · \(Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened))"
        } ?? entry.name)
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

    private func transferButton(_ side: FileSide) -> some View {
        Button(side == .local ? "上传" : "下载", systemImage: side == .local ? "square.and.arrow.up" : "square.and.arrow.down") {
            prepareTransfer(side)
        }
        .disabled(!remoteEnabled || hasPrompt || files.running || files.browser(side).selected.isEmpty || !files.browser(side).settled || !files.browser(side.other).settled)
        .accessibilityIdentifier("file-\(side.rawValue)-transfer")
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
            if plan.replacing.isEmpty { files.transfer(plan) }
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
