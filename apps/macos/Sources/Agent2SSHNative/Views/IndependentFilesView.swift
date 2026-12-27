import SwiftUI

@MainActor
struct IndependentFilesView: View {
    let workspace: Workspace
    @State private var left: IndependentFilePaneModel
    @State private var right: IndependentFilePaneModel
    @State private var choseInitialRight = false
    @State private var queueError: String?

    private var resumable: [SavedDirectoryQueue] {
        guard workspace.remoteServiceName != nil else { return [] }
        return workspace.directoryQueueRecovery.saved.filter {
            if case .terminal = $0.record.plan { return true }
            return false
        }
    }
    @State private var drag = IndependentFileDragSession()

    init(workspace: Workspace) {
        self.workspace = workspace
        _left = State(initialValue: IndependentFilePaneModel(workspace: workspace))
        _right = State(initialValue: IndependentFilePaneModel(workspace: workspace))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: workspace.remoteServiceName == nil ? "desktopcomputer" : "server.rack")
                    .foregroundStyle(.secondary)
                Text(workspace.remoteServiceName.map { L("远程服务 · \($0)") } ?? L("本机服务"))
                    .accessibilityIdentifier("independent-files-service")
                Spacer()
                if !resumable.isEmpty {
                    Menu(L("可恢复的目录队列")) {
                        ForEach(resumable) { queue in
                            if case let .terminal(saved) = queue.record.plan {
                                Button(saved.host + " · " + saved.name + " → " + saved.destination) {
                                    do {
                                        try workspace.fileBrowser.inspect(workspace: workspace, queue: queue) {
                                            left.refresh()
                                            right.refresh()
                                        }
                                    } catch { queueError = error.localizedDescription }
                                }
                            }
                        }
                    }
                    .accessibilityIdentifier("independent-files-restore")
                }
                Button(L("文件传输"), systemImage: "tray.full") {
                    workspace.sharedFiles.openTransferHistory(workspace: workspace)
                }
                .accessibilityIdentifier("independent-files-tasks")
                transferButton(L("复制到左栏"), symbol: "arrow.left", id: "right-to-left", from: right, to: left)
                transferButton(L("复制到右栏"), symbol: "arrow.right", id: "left-to-right", from: left, to: right)
            }
            .padding(10)
            Divider()
            HSplitView {
                IndependentFilePane(model: left, other: right, drag: drag, id: "independent-files-left")
                IndependentFilePane(model: right, other: left, drag: drag, id: "independent-files-right")
            }
        }
        .frame(minWidth: 660, minHeight: 370)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("independent-files")
        .alert(L("无法核对目录队列"), isPresented: Binding(get: { queueError != nil },
                set: { if !$0 { queueError = nil } })) {
            Button(L("关闭")) { queueError = nil }
        } message: { Text(queueError ?? "") }
        .onChange(of: initialRight, initial: true) { _, endpoint in
            guard !choseInitialRight, let endpoint else { return }
            choseInitialRight = true
            right.select(endpoint)
        }
    }

    private var initialRight: IndependentFilePaneModel.EndpointChoice? {
        IndependentFileAPI.listingAvailable(workspace) ? right.options.dropFirst().first : nil
    }

    private func transferButton(_ title: String, symbol: String, id: String,
                                from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> some View {
        Button(title, systemImage: symbol) {
            guard let intent = IndependentFileTransferIntent(from: from, to: to) else { return }
            Task { await from.previewTransfer(to: to, intent: intent) }
        }
        .disabled(!from.canPreviewTransfer(to: to))
        .accessibilityIdentifier("independent-files-" + id)
    }
}

@MainActor
private struct IndependentFilePane: View {
    @Bindable var model: IndependentFilePaneModel
    let other: IndependentFilePaneModel
    let drag: IndependentFileDragSession
    @State private var dropTargeted = false
    let id: String
    @State private var pending: IndependentFilePaneModel.PendingChange?
    @State private var name = ""

    private var browser: FileBrowser { model.browser }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                endpoints
                navigation
                controls
                let problem = model.error ?? browser.failure?.policyExplanation ?? browser.error
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red)
                        .lineLimit(3).help(problem).textSelection(.enabled)
                        .accessibilityIdentifier(id + "-error")
                }
            }
            .padding(8)
            Divider()
            if let request = model.preview.request {
                FilePreviewView(request: request, content: model.preview.content, loading: model.preview.loading,
                    detail: model.preview.detail, clipboard: model.workspace.clipboard, reportCopy: { message, failed in
                        if failed { model.workspace.noteError(message) } else { model.workspace.noteAction(message) }
                    }, close: model.preview.close)
            } else {
                listing
                    .independentFileDrop(drag, from: other, to: model, isTargeted: $dropTargeted)
                    .overlay {
                        if dropTargeted {
                            RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                                .padding(2)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .frame(minWidth: 310, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
        .onChange(of: model.binding, initial: true) { _, _ in model.synchronize() }
        .onDisappear(perform: model.dismiss)
        .sheet(item: $pending) { change in confirmation(change) }
    }

    private var endpoints: some View {
        let choices = model.options
        let validChoice = choices.contains(model.choice)
        return VStack(alignment: .leading, spacing: 3) {
            Picker(L("文件端点"), selection: Binding(get: { model.choice }, set: { model.select($0) })) {
                ForEach(choices, id: \.self) { choice in
                    Text(endpointTitle(choice)).tag(choice)
                }
                if !validChoice { Text(endpointTitle(model.choice)).tag(model.choice) }
            }
            .labelsHidden()
            .disabled(model.busy)
            .accessibilityIdentifier(id + "-endpoint")
            Text(model.address).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(model.address)
                .accessibilityIdentifier(id + "-address")
        }
    }

    private func endpointTitle(_ choice: IndependentFilePaneModel.EndpointChoice) -> String {
        switch choice {
        case .local: L("此 Mac")
        case let .host(alias): alias
        }
    }

    private var navigation: some View {
        @Bindable var browser = browser
        return HStack(spacing: 8) {
            icon(L("返回"), "chevron.left", "back", disabled: browser.history.isEmpty || model.busy, model.back)
            icon(L("返回上级目录"), "arrow.up", "up", disabled: !browser.hasListing || model.directory == "/" || model.busy,
                 model.up)
            icon(L("刷新"), "arrow.clockwise", "refresh", disabled: model.busy, model.refresh)
            TextField(L("目录路径"), text: $browser.draft)
                .font(.system(.body, design: .monospaced))
                .onSubmit { model.navigate(to: browser.draft) }
                .disabled(model.busy)
                .accessibilityIdentifier(id + "-path")
        }
    }

    private var controls: some View {
        @Bindable var browser = browser
        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                TextField(L("筛选文件"), text: $browser.filter)
                    .accessibilityIdentifier(id + "-filter")
                Menu {
                    ForEach(FileSortKey.allCases, id: \.self) { key in
                        Button(key.label) { browser.sort = browser.sort.toggling(key) }
                    }
                } label: {
                    Label(browser.sort.key.label + " " + browser.sort.direction.indicator,
                          systemImage: "arrow.up.arrow.down")
                }
                .accessibilityIdentifier(id + "-sort")
                Toggle(L("显示隐藏文件"), isOn: $browser.showHidden)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier(id + "-hidden")
            }
            HStack(spacing: 9) {
                icon(L("打开"), "folder", "open", disabled: model.selectedDirectory == nil || model.busy) {
                    if let entry = model.selectedDirectory { model.open(entry) }
                }
                icon(L("预览"), "doc.text.magnifyingglass", "preview", disabled: !model.canPreviewFile, model.openPreview)
                icon(L("新建目录"), "folder.badge.plus", "mkdir", disabled: !model.canMkdir) { prepare(.mkdir) }
                icon(L("重命名"), "pencil", "rename", disabled: !model.canChange || model.selectedEntries.count != 1) {
                    prepare(.rename)
                }
                icon(L("删除"), "trash", "delete", disabled: !model.canChange || model.selectedEntries.isEmpty
                     || model.selectedEntries.count > OrderedSFTPRequest.itemLimit) { prepare(.delete) }
                Spacer()
                if model.busy || browser.loading {
                    ProgressView().controlSize(.small).accessibilityIdentifier(id + "-loading")
                }
            }
        }
    }

    private func icon(_ title: String, _ symbol: String, _ suffix: String, disabled: Bool,
                      _ action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(title)
            .disabled(disabled)
            .accessibilityIdentifier(id + "-" + suffix)
    }

    private var listing: some View {
        @Bindable var browser = browser
        return List(selection: $browser.selection) {
            ForEach(browser.visible) { entry in
                row(entry)
                    .independentFileDrag(drag, entry: entry, from: model, to: other)
                    .tag(entry.id)
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: true))
        .contextMenu(forSelectionType: Data.self) { _ in
            EmptyView()
        } primaryAction: { ids in
            guard ids.count == 1, let entry = browser.visible.first(where: { ids.contains($0.id) }) else { return }
            if entry.isDirectory { model.open(entry) }
            if entry.kind == .regular {
                browser.selection = [entry.id]
                model.openPreview()
            }
        }
        .disabled(model.currentLocation == nil)
        .overlay {
            if browser.hasListing, !browser.loading, browser.visible.isEmpty {
                Text(browser.entries.isEmpty ? L("目录为空") : L("没有符合筛选条件的文件"))
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityIdentifier(id + "-list")
    }

    private func row(_ entry: FileEntry) -> some View {
        HStack {
            Image(systemName: symbol(for: entry))
                .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
            Text(entry.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if let size = entry.size, !entry.isDirectory {
                Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let timestamp = entry.modifiedUnix {
                Text(Date(timeIntervalSince1970: timestamp).formatted(date: .numeric, time: .shortened))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + "-row-" + entry.id.map { String(format: "%02x", $0) }.joined())
    }

    private func symbol(for entry: FileEntry) -> String {
        switch entry.kind {
        case .directory: "folder"
        case .regular: "doc"
        case .symlink: "link"
        case .other: "doc.questionmark"
        }
    }

    private func prepare(_ kind: IndependentFilePaneModel.PendingChange.Kind) {
        guard let change = model.prepareChange(kind) else { return }
        name = change.initialName
        pending = change
    }

    private func confirmation(_ change: IndependentFilePaneModel.PendingChange) -> some View {
        let title = switch change.kind {
        case .mkdir: L("新建目录")
        case .rename: L("重命名")
        case .delete: L("确认删除文件")
        }
        return VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(change.address + " · " + change.directory)
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            if change.kind == .delete {
                if change.entries.contains(where: \.isDirectory) { Text(L("所选目录及其内容将被永久删除。")) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(change.entries) { entry in Text(entry.name).frame(maxWidth: .infinity, alignment: .leading) }
                    }
                }
                .frame(maxHeight: 140)
            } else {
                TextField(L("名称"), text: $name).accessibilityIdentifier(id + "-name")
            }
            HStack {
                Spacer()
                Button(L("取消")) { pending = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(id + "-cancel-action")
                Button(change.kind == .delete ? L("删除") : title, role: change.kind == .delete ? .destructive : nil) {
                    let proposed = name
                    pending = nil
                    Task { await model.perform(change, name: proposed) }
                }
                .keyboardShortcut(change.kind == .delete ? nil : .defaultAction)
                .disabled(model.currentLocation != change.location
                          || (change.kind != .delete && !FilePath.validName(name)))
                .accessibilityIdentifier(id + "-confirm-action")
            }
        }
        .padding(18)
        .frame(width: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id + "-confirm")
    }
}
