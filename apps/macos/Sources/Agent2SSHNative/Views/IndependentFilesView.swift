import AppKit
import SwiftUI

@MainActor
struct IndependentFilesView: View {
    let workspace: Workspace
    let left: IndependentFilePaneModel
    let right: IndependentFilePaneModel
    @State private var queueError: String?

    private var resumable: [SavedDirectoryQueue] {
        guard workspace.remoteServiceName != nil else { return [] }
        return workspace.directoryQueueRecovery.saved.filter {
            if case .terminal = $0.record.plan { return true }
            return false
        }
    }
    @State private var drag = IndependentFileDragSession()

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
            if let location = workspace.fileBrowser.paletteLocation {
                paletteControls(location)
                Divider()
            }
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
        .onChange(of: workspace.fileBrowser.completedBatch) { _, _ in
            workspace.fileBrowser.refreshDestination(left)
            workspace.fileBrowser.refreshDestination(right)
        }
    }

    private func paletteControls(_ location: RemotePaletteFileLocation) -> some View {
        HStack {
            Text(location.target.alias).fontWeight(.medium)
            if let path = location.path { Text(path).textSelection(.enabled) }
            Spacer()
            if let directory = location.directory {
                Button(L("打开远端目录")) {
                    guard location.isCurrent(right) else { return }
                    right.navigate(to: directory)
                }
                .disabled(!location.isCurrent(right) || right.busy)
                .accessibilityIdentifier("remote-mcp-file-locate")
            }
            if let transfer = location.transfer {
                let from = transfer == .upload ? left : right
                let to = transfer == .upload ? right : left
                let intent = location.intent(left: left, right: right)
                Button(transfer == .upload ? L("预览上传…") : L("预览下载…")) {
                    guard let intent, location.isCurrent(right) else { return }
                    Task { await from.previewTransfer(to: to, intent: intent) }
                }
                .disabled(intent == nil)
                .accessibilityIdentifier(transfer == .upload ? "remote-mcp-upload-preview" : "remote-mcp-download-preview")
            }
            Button(L("关闭")) { workspace.fileBrowser.clearPaletteLocation() }
                .accessibilityIdentifier("remote-mcp-file-close")
        }
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-mcp-file-target")
    }

    private func transferButton(_ title: String, symbol: String, id: String,
                                from: IndependentFilePaneModel, to: IndependentFilePaneModel) -> some View {
        Button(title, systemImage: symbol) {
            guard let intent = IndependentFileTransferIntent(from: from, to: to, includingAppended: true) else { return }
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
    let id: String
    @State private var pending: IndependentFilePaneModel.PendingChange?
    @State private var name = ""
    @State private var directoryChoice: IndependentRemoteDirectoryPicker.Target?
    @FocusState private var pathFocused: Bool

    private var browser: FileBrowser { model.browser }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                endpoints
                navigation
                if let failure = model.directoryFailure {
                    IndependentDirectoryFailureView(failure: failure, listedDirectory: browser.hasListing ? model.directory : nil,
                        canReturn: model.canReturnToListedDirectory, id: id,
                        returnToDirectory: model.returnToListedDirectory, editPath: { pathFocused = true })
                        .id(failure.id)
                }
                controls
                if !model.appendedFiles.isEmpty { appendedFiles }
                if let problem = model.error {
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
                if model.canEdit {
                    Button(L("编辑"), systemImage: "square.and.pencil") { Task { await model.openEditor() } }
                        .accessibilityIdentifier(id + "-preview-edit")
                }
            } else {
                listing
            }
        }
        .relatedNavigation(.files, workspace: model.workspace, host: model.endpoint?.route?.host.name,
                           identifier: "\(id)-related-navigation")
        .frame(minWidth: 310, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
        .onChange(of: model.binding, initial: true) { _, _ in
            model.synchronize()
            pending = nil
            directoryChoice = nil
        }
        .onChange(of: model.permissionTarget) { _, _ in model.permissions.invalidate(ifChanged: model) }
        .onDisappear(perform: model.dismiss)
        .sheet(item: $pending) { change in confirmation(change) }
        .sheet(isPresented: Binding(get: { model.permissions.presented },
                                    set: { if !$0 { model.permissions.close() } })) {
            IndependentFilePermissionsView(pane: model, id: id)
        }
        .sheet(item: $directoryChoice) { target in
            IndependentRemoteDirectoryPicker(model: model, target: target, id: id) { directoryChoice = nil }
        }
    }

    private var endpoints: some View {
        let choices = model.options
        let targets = Dictionary(choices.compactMap { choice in
            if case let .host(alias) = choice {
                return (choice, IndependentFileHostTarget(workspace: model.workspace, alias: alias))
            }
            return nil
        }, uniquingKeysWith: { first, _ in first })
        let staleHost = model.hostTarget != nil && model.endpoint == nil
        return VStack(alignment: .leading, spacing: 3) {
            Picker(L("文件端点"), selection: Binding(get: { staleHost ? nil : model.choice }, set: { choice in
                guard let choice else { return }
                model.workspace.fileBrowser.selectEndpoint(choice, host: targets[choice], in: model)
            })) {
                ForEach(choices, id: \.self) { choice in
                    Text(endpointTitle(choice)).tag(Optional(choice))
                }
                if staleHost {
                    Text(endpointTitle(model.choice) + " · " + L("主机已不可用"))
                        .tag(nil as IndependentFilePaneModel.EndpointChoice?)
                }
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
            icon(L("返回"), "chevron.left", "back",
                 disabled: model.busy || (browser.history.isEmpty && !model.canReturnToListedDirectory), model.back)
            icon(L("返回上级目录"), "arrow.up", "up", disabled: !browser.hasListing || model.directory == "/" || model.busy,
                 model.up)
            icon(L("刷新"), "arrow.clockwise", "refresh", disabled: model.busy, model.refresh)
            icon(L("选择目录"), "folder.badge.gearshape", "choose-directory",
                 disabled: model.busy || model.currentLocation == nil, chooseDirectory)
            TextField(L("目录路径"), text: $browser.draft)
                .font(.system(.body, design: .monospaced))
                .focused($pathFocused)
                .onSubmit { model.navigate(to: browser.draft) }
                .onKeyPress(.escape) {
                    guard model.canReturnToListedDirectory else { return .ignored }
                    model.returnToListedDirectory()
                    return .handled
                }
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
                Picker(L("类型"), selection: $model.typeFilter) {
                    ForEach(IndependentFilePaneModel.TypeFilter.allCases, id: \.self) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier(id + "-type-filter")
                Toggle(L("显示隐藏文件"), isOn: $browser.showHidden)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier(id + "-hidden")
            }
            HStack(spacing: 9) {
                icon(L("打开"), "folder", "open", disabled: model.selectedDirectory == nil || model.busy) {
                    if let entry = model.selectedDirectory { model.open(entry) }
                }
                icon(L("预览"), "doc.text.magnifyingglass", "preview", disabled: !model.canPreviewFile, model.openPreview)
                icon(L("编辑"), "square.and.pencil", "edit", disabled: !model.canEdit) {
                    Task { await model.openEditor() }
                }
                if model.choice != .local {
                    icon(L("远端权限"), "key", "permissions", disabled: model.permissionTarget == nil) {
                        model.permissions.open(in: model)
                    }
                }
                if model.choice == .local {
                    icon(L("追加本机文件"), "doc.badge.plus", "append-files",
                         disabled: model.busy || model.currentLocation == nil, appendFiles)
                }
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
        IndependentFileTable(model: model, other: other, drag: drag, id: id,
                             entries: model.visibleEntries, selection: browser.selection,
                             enabled: model.currentLocation != nil)
            .overlay {
                if browser.hasListing, !browser.loading, model.visibleEntries.isEmpty {
                    Text(browser.entries.isEmpty ? L("目录为空") : L("没有符合筛选条件的文件"))
                        .foregroundStyle(.secondary)
                        .allowsHitTesting(false)
                }
            }
    }

    private var appendedFiles: some View {
        DisclosureGroup(L("已追加 \(model.appendedFiles.count) 个本机文件")) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.appendedFiles) { file in
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle)
                                .help(file.path).textSelection(.enabled)
                            Spacer()
                            Button(L("移除"), systemImage: "minus.circle") { model.removeAppendedFile(file.id) }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                                .help(L("移除"))
                        }
                    }
                }
            }.frame(maxHeight: 92)
        }
        .font(.caption)
        .accessibilityIdentifier(id + "-appended-files")
    }

    private func chooseDirectory() {
        guard let location = model.currentLocation else { return }
        if model.choice == .local {
            let panel = NSOpenPanel()
            panel.title = L("选择目录")
            panel.prompt = L("选择目录")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = URL(fileURLWithPath: model.directory, isDirectory: true)
            panel.begin { response in
                if response == .OK, let url = panel.url { model.chooseLocalDirectory(url, at: location) }
            }
        } else {
            directoryChoice = .init(location: location, directory: model.directory)
        }
    }

    private func appendFiles() {
        guard let location = model.currentLocation, model.choice == .local else { return }
        let panel = NSOpenPanel()
        panel.title = L("追加本机文件")
        panel.prompt = L("追加本机文件")
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.directoryURL = URL(fileURLWithPath: model.directory, isDirectory: true)
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { await model.appendLocalFiles(urls, at: location) }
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

private struct IndependentDirectoryFailureView: View {
    let failure: IndependentFilePaneModel.DirectoryFailure
    let listedDirectory: String?
    let canReturn: Bool
    let id: String
    let returnToDirectory: () -> Void
    let editPath: () -> Void
    @State private var showingDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(failure.message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .accessibilityIdentifier(id + "-path-error")
            let input = failure.input.isEmpty ? L("空") : failure.input
            path(L("失败路径 \(input)"), value: input, suffix: "failed-path")
            if let listedDirectory {
                path(L("列表目录 \(listedDirectory)"), value: listedDirectory, suffix: "listed-directory")
            }
            HStack {
                if canReturn {
                    Button(L("返回原目录"), action: returnToDirectory)
                        .accessibilityIdentifier(id + "-return-directory")
                }
                Button(L("修改路径"), action: editPath)
                    .accessibilityIdentifier(id + "-edit-path")
                Button(L("详情")) { showingDetails = true }
                    .accessibilityIdentifier(id + "-error-details")
                    .popover(isPresented: $showingDetails) {
                        ScrollView {
                            Text(failure.detail).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier(id + "-error-detail-text")
                        }
                        .frame(width: 360, height: 160)
                        .padding(12)
                    }
            }
            .controlSize(.small)
        }
        .font(.caption)
    }

    private func path(_ label: String, value: String, suffix: String) -> some View {
        Text(label).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(value).textSelection(.enabled)
            .accessibilityIdentifier(id + "-" + suffix)
    }
}
