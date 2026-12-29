import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Window controller

/// The single Playbooks window.
///
/// One instance, like the execution workbench: asking again focuses the window
/// that is already open, so a second entry point (the menu, a host's context
/// menu) can never produce two editors holding different drafts of the same
/// playbook.
@MainActor
final class PlaybooksWindowController: NSWindowController, NSWindowDelegate {
    let workspace: Workspace
    weak var coordinator: PlaybooksCoordinator?
    private let placement: AuxiliaryWindowPlacement

    init(workspace: Workspace, store: PlaybookStore, coordinator: PlaybooksCoordinator) {
        self.workspace = workspace
        self.coordinator = coordinator
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = workspace.remoteServiceName.map { L("剧本 · \($0)") } ?? L("剧本 — Agent2SSH")
        window.minSize = NSSize(width: 900, height: 560)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: PlaybooksWindow(workspace: workspace, store: store,
                                                          coordinator: coordinator).nativeAppTheme())
        host.frame = NSRect(x: 0, y: 0, width: 1120, height: 740)
        window.contentView = host
        placement = AuxiliaryWindowPlacement(window: window, kind: .playbooks)
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Closing must not throw away an unsaved draft. The store parks a question
    /// and the window stays open; answering it lets the close through.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let store = coordinator?.store else { return true }
        if store.requestClose() { return true }
        return false
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { placement.finishFullScreenTransition() }

    func windowWillClose(_ notification: Notification) {
        placement.close()
        coordinator?.playbooksWindowClosed(self)
    }
}

/// Opens (or focuses) the Playbooks window, with an optional host preselected
/// for the run target.
@MainActor
final class PlaybooksCoordinator {
    private weak var workspace: Workspace?
    private var controller: PlaybooksWindowController?
    private var paletteTask: Task<Void, Never>?
    private(set) var store: PlaybookStore?

    init() {}

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
    }

    func seedStoreForTest(_ store: PlaybookStore) {
        self.store = store
    }

    /// Open the window.
    ///
    /// - Parameter host: an SSH host to preselect as the run target. Only a host
    ///   that exists in the current list is taken; a stale alias leaves the
    ///   target unset rather than aiming a playbook at the wrong machine.
    func launch(host: String? = nil) {
        guard let workspace else { return }
        paletteTask?.cancel()
        if store == nil {
            let created = PlaybookStore()
            created.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
            store = created
            created.attachWorkRecovery(workspace.workRecovery)
        } else if let store {
            store.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
        }
        if let store {
            if let host, workspace.hosts.contains(where: { $0.name == host }) {
                store.runHost = host
            } else if let current = store.runHost, !workspace.hosts.contains(where: { $0.name == current }) {
                // The target went away while the window was closed.
                store.runHost = nil
            }
            if store.documents.isEmpty, !store.loading {
                Task {
                    guard store.documents.isEmpty, !store.loading else { return }
                    await store.reload()
                }
            }
        }
        showWindow()
    }

    func openFromPalette(_ section: RemotePaletteRequest.PlaybookSection, name: String?, scope: RemotePaletteScope) {
        guard let workspace, scope.matches(workspace),
              RemotePaletteModel.availability(of: .playbooks(section, name: name), in: workspace).isEnabled else { return }
        if store == nil {
            let created = PlaybookStore()
            created.bind(workspace, revision: scope.revision, canWrite: workspace.canWritePlaybooks)
            created.attachWorkRecovery(workspace.workRecovery)
            store = created
        }
        guard let store else { return }
        paletteTask?.cancel()
        let sourceWindow = NSApp.keyWindow
        paletteTask = Task { [weak self, weak workspace, weak store, weak sourceWindow] in
            guard let self, let workspace, let store else { return }
            while store.loading, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(30)) }
            guard !Task.isCancelled, scope.matches(workspace) else { return }
            if section == .delete || (name.map({ wanted in !store.documents.contains(where: { $0.name == wanted }) })
                ?? store.documents.isEmpty) {
                await store.reload()
            }
            guard !Task.isCancelled, scope.matches(workspace),
                  RemotePaletteModel.availability(of: .playbooks(section, name: name), in: workspace).isEnabled,
                  NSApp.keyWindow === sourceWindow, ModuleNavigationInput.allowsNavigation(),
                  !NativeKeyboardInput.hasMarkedText(controller?.window?.firstResponder),
                  controller?.window?.attachedSheet == nil,
                  controller?.window?.childWindows?.contains(where: \.isVisible) != true else { return }
            if let name, !store.documents.contains(where: { $0.name == name }) {
                workspace.noteAction(store.listError ?? L("当前服务找不到该剧本。"))
                return
            }
            guard store.applyPaletteNavigation(section, name: name) else {
                workspace.noteAction(L("请先处理当前剧本草稿，再使用命令面板导航。"))
                return
            }
            showWindow()
        }
    }

    func restore(_ record: WorkRecoveryRecord, show: Bool) -> Bool {
        guard let workspace, case .playbook(let draft) = record.payload else { return false }
        if store == nil {
            let created = PlaybookStore()
            created.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
            store = created
            created.attachWorkRecovery(workspace.workRecovery)
        }
        guard let store, !store.hasUnsavedChanges, !store.busy, !store.running,
              workspace.workRecovery.activate(record) else { return false }
        store.restoreWorkDraft(draft)
        if show {
            showWindow()
            Task { await store.reload() }
        }
        return true
    }

    func showWindow() {
        if let controller {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        } else {
            guard let workspace, let store else { return }
            let created = PlaybooksWindowController(workspace: workspace, store: store, coordinator: self)
            controller = created
            created.showWindow(nil)
            created.window?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Rebind after the daemon instance or its capabilities changed.
    func sync(with workspace: Workspace) {
        store?.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
    }

    func playbooksWindowClosed(_ closed: PlaybooksWindowController) {
        guard controller === closed else { return }
        paletteTask?.cancel()
        controller = nil
    }
}

// MARK: - Window root

struct PlaybooksWindow: View {
    let workspace: Workspace
    @Bindable var store: PlaybookStore
    let coordinator: PlaybooksCoordinator

    var body: some View {
        // A plain `HStack`, not `NavigationSplitView`: the split view needs a real
        // window's sidebar plumbing and does not lay out in an offscreen host,
        // which made the rendered evidence show an empty detail pane and no
        // labels. The execution workbench is built the same way, so the two tool
        // windows also resize alike.
        VStack(spacing: 0) {
            titleBar
            Divider()
            HStack(spacing: 0) {
                PlaybookListPane(store: store)
                    .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)
                Divider()
                PlaybookDetailPane(workspace: workspace, store: store)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // An explicit window background, as the execution window does: without it
        // the detail pane is transparent, and in dark mode its text is white on
        // whatever is behind the window — unreadable. The offscreen render caught
        // this; a screenshot of the real window would have too, but only by luck.
        .background(NativeAppColors.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playbooks-window")
        .confirmationDialog(store.pending?.title ?? "", isPresented: promptBinding,
                            titleVisibility: .visible, presenting: store.pending) { prompt in
            promptButtons(prompt)
        } message: { prompt in
            Text(prompt.message)
        }
        .safeAreaInset(edge: .bottom) {
            if let notice = store.notice {
                PlaybookNoticeBar(text: notice, isError: store.noticeIsError) { store.dismissNotice() }
            }
        }
        .onChange(of: workspace.hostRevision) { _, _ in
            coordinator.sync(with: workspace)
        }
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.book.closed").foregroundStyle(.secondary)
            Text(workspace.remoteServiceName.map { L("剧本 · \($0)") } ?? L("剧本")).font(.headline)
            VStack(alignment: .leading, spacing: 3) {
                Text(L("编排命令，预演后在所选 SSH 主机上运行。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("playbooks-intro")
                WorkbenchTechnicalDetails(
                    text: L("剧本通过 JSON 接口保存。配置文件为 playbooks.toml。"),
                    identifier: "playbooks-technical")
            }
            Spacer()
            if store.loading { ProgressView().controlSize(.small) }
            Button {
                Task { await store.reload() }
            } label: {
                Label(L("刷新"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(store.loading)
            .help(L("刷新当前服务的剧本列表"))
            .accessibilityIdentifier("playbooks-refresh")
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(NativeAppColors.chrome)
    }

    // SwiftUI dismisses every button by writing false, even on confirm.
    // Only the explicit cancel action may discard the pending decision.
    var promptBinding: Binding<Bool> { .constant(store.pending != nil) }

    @discardableResult
    func confirm(_ prompt: PlaybookStore.PlaybookPrompt) -> Task<Void, Never> {
        Task {
            guard store.pending == prompt else { return }
            await store.confirmPending()
            if case .closeWithDraft = prompt { coordinator.closeWindow() }
        }
    }

    @ViewBuilder private func promptButtons(_ prompt: PlaybookStore.PlaybookPrompt) -> some View {
        switch prompt {
        case .discardDraft(let target):
            Button(L("放弃修改并切换"), role: .destructive) {
                confirm(prompt)
            }
            Button(L("保留草稿"), role: .cancel) { store.cancelPending() }
            Text(L("目标：\(target)"))
        case .closeWithDraft:
            if workspace.workRecovery.profile != nil {
                Button(L("保留草稿并关闭")) {
                    guard workspace.workRecovery.flush() else {
                        store.cancelPending()
                        return
                    }
                    store.cancelPending()
                    coordinator.closeWindow()
                }
                .accessibilityIdentifier("work-recovery-keep-playbook")
            }
            Button(L("放弃并关闭"), role: .destructive) {
                confirm(prompt)
            }
            Button(L("继续编辑"), role: .cancel) { store.cancelPending() }
        case .overwrite:
            Button(L("覆盖保存"), role: .destructive) { confirm(prompt) }
            Button(L("取消"), role: .cancel) { store.cancelPending() }
        case .delete(let name):
            Button(L("删除「\(name)」"), role: .destructive) { confirm(prompt) }
            Button(L("取消"), role: .cancel) { store.cancelPending() }
        case .renameKeepsOriginal(let from, let to):
            Button(L("保存为新剧本「\(to)」")) { confirm(prompt) }
            Button(L("取消"), role: .cancel) { store.cancelPending() }
            Text(L("原剧本「\(from)」不会被删除，也不会被改名。"))
        case .saveAsOverwrite(let from, let to, _):
            Button(L("覆盖「\(to)」"), role: .destructive) { confirm(prompt) }
            Button(L("取消"), role: .cancel) { store.cancelPending() }
            Text(L("目标「\(to)」会被整体替换；原剧本「\(from)」保留。"))
        case .regenerateYAML:
            Button(L("丢弃并重新生成"), role: .destructive) { confirm(prompt) }
                .accessibilityIdentifier("playbook-yaml-regenerate-confirm")
            Button(L("取消"), role: .cancel) { store.cancelPending() }
                .accessibilityIdentifier("playbook-yaml-regenerate-cancel")
        case .replaceFormFromYAML:
            Button(L("用 YAML 替换表单"), role: .destructive) { confirm(prompt) }
                .accessibilityIdentifier("playbook-yaml-replace-form-confirm")
            Button(L("取消"), role: .cancel) { store.cancelPending() }
                .accessibilityIdentifier("playbook-yaml-replace-form-cancel")
        case .conflict:
            Button(L("用我的草稿覆盖"), role: .destructive) { confirm(prompt) }
            Button(L("取消并保留草稿"), role: .cancel) { store.cancelPending() }
        case .run(let plan):
            Button(L("确认正式运行")) { confirm(prompt) }
                .accessibilityIdentifier("playbook-run-confirm")
            Button(L("取消"), role: .cancel) { store.cancelPending() }
            Text(L("目标：\(plan.host)"))
        }
    }
}

extension PlaybooksCoordinator {
    /// Let the close prompt finish a close the user confirmed.
    func closeWindow() {
        guard let controller else { return }
        controller.window?.close()
    }
}

// MARK: - List

private struct PlaybookListPane: View {
    @Bindable var store: PlaybookStore

    var body: some View {
        VStack(spacing: 0) {
            searchField
            Divider()
            if store.listFailed {
                ContentUnavailableView {
                    Label(L("无法读取剧本列表"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(L("请检查所选服务的连接和访问权限。"))
                } actions: {
                    Button(L("重试")) { Task { await store.reload() } }
                    WorkbenchTechnicalDetails(text: store.listError, identifier: "playbooks-list-technical")
                }
                .accessibilityIdentifier("playbooks-list-failed")
            } else if store.visibleDocuments.isEmpty {
                ContentUnavailableView {
                    Label(store.documents.isEmpty ? L("还没有剧本") : L("没有匹配的剧本"),
                          systemImage: "text.book.closed")
                } description: {
                    Text(store.documents.isEmpty
                         ? (store.canWrite ? L("新建剧本并添加要运行的命令。")
                                           : L("请让有编辑权限的人员添加剧本。"))
                         : L("调整搜索词或标签筛选。"))
                }
                .accessibilityIdentifier("playbooks-list-empty")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(store.visibleDocuments, id: \.name) { document in
                            row(document)
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                }
                .accessibilityIdentifier("playbooks-list")
            }
            Divider()
            footer
        }
        .background(NativeAppColors.chrome)
    }

    private var searchField: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField(L("搜索名称、描述、标签"), text: $store.searchText)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("playbooks-search")
                if !store.searchText.isEmpty {
                    Button {
                        store.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("清除搜索"))
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))

            Picker(L("标签"), selection: Binding(get: { store.tagFilter ?? "" },
                                             set: { store.tagFilter = $0.isEmpty ? nil : $0 })) {
                Text(L("全部标签")).tag("")
                ForEach(store.tags, id: \.self) { tag in
                    Text(tag).tag(tag)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("playbooks-tag-filter")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    private func row(_ document: PlaybookDocument) -> some View {
        let selected = store.loadedName == document.name
        return Button {
            _ = store.select(name: document.name)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(document.name).fontWeight(.medium).lineLimit(1)
                    if store.hasUnsavedChanges && selected {
                        Circle().fill(.orange).frame(width: 6, height: 6)
                            .help(L("有未保存的修改"))
                    }
                    Spacer(minLength: 0)
                }
                Text(document.summary).font(.caption2).foregroundStyle(.secondary)
                if !document.tags.isEmpty {
                    Text(document.tags.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("playbook-row-\(document.name)")
        .accessibilityLabel(L("\(document.name)，\(document.summary)"))
        .contextMenu {
            Button(L("打开")) { _ = store.select(name: document.name) }
            Button(L("删除…"), role: .destructive) {
                store.requestDelete(name: document.name)
            }
            .disabled(!store.canWrite)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                _ = store.createNew()
            } label: {
                Label(L("新建"), systemImage: "plus")
            }
            .buttonStyle(.borderless)
            .disabled(!store.canWrite)
            .help(store.canWrite ? L("新建一个未保存的剧本") : L("当前服务未开放剧本编辑"))
            .accessibilityIdentifier("playbooks-new")

            Button {
                if let name = store.loadedName { store.requestDelete(name: name) }
            } label: {
                Label(L("删除"), systemImage: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(!store.canWrite || store.loadedName == nil)
            .accessibilityIdentifier("playbooks-delete")

            Spacer()
            if store.loading { ProgressView().controlSize(.small) }
            Text("\(store.visibleDocuments.count)/\(store.documents.count)")
                .font(.caption2).foregroundStyle(.secondary)
                .accessibilityIdentifier("playbooks-count")
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }
}

// MARK: - Detail

private struct PlaybookDetailPane: View {
    let workspace: Workspace
    @Bindable var store: PlaybookStore

    var body: some View {
        if let draft = store.draft {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        header(draft).id(RemotePaletteRequest.PlaybookSection.edit)
                        if !store.canWrite { readOnlyBanner }
                        metadata(draft).disabled(store.busy)
                        editor(draft).disabled(store.busy)
                        PlaybookPreviewSection(store: store).id(RemotePaletteRequest.PlaybookSection.preview)
                        PlaybookRunSection(workspace: workspace, store: store).id(RemotePaletteRequest.PlaybookSection.run)
                    }
                    .padding(16)
                }
                .onChange(of: store.paletteFocus, initial: true) { _, focus in
                    guard let focus, focus.section != .list else { return }
                    reader.scrollTo(focus.section == .delete ? RemotePaletteRequest.PlaybookSection.edit : focus.section,
                                    anchor: .top)
                }
            }
            .accessibilityIdentifier("playbook-detail")
        } else {
            ContentUnavailableView {
                Label(L("没有打开的剧本"), systemImage: "text.book.closed")
            } description: {
                Text(store.canWrite ? L("从左侧选择一个剧本，或新建一个。")
                                    : L("从左侧选择要查看的剧本。"))
            }
            .accessibilityIdentifier("playbook-detail-empty")
        }
    }

    private func header(_ draft: PlaybookDraft) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(store.loadedName ?? L("新剧本")).font(.title3.weight(.semibold))
                Text(headerStateText)
                    .font(.caption)
                    .foregroundStyle(store.hasUnsavedChanges ? .orange : .secondary)
                    .accessibilityIdentifier("playbook-dirty-state")
                if let version = store.storedVersion {
                    Text(L("已保存版本：\(String(version.prefix(12)))"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .help(version)
                        .accessibilityIdentifier("playbook-saved-version")
                }
            }
            Spacer()
            Picker(L("编辑方式"), selection: Binding(get: { store.editorMode },
                                              set: { store.setEditorMode($0) })) {
                ForEach(PlaybookEditorMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(store.busy)
            .frame(width: 150)
            .accessibilityIdentifier("playbook-editor-mode")

            Button {
                store.requestSave()
            } label: {
                Label(L("保存"), systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canSave || store.busy)
            .help(store.canWrite
                  ? (store.saveBlockedReason ?? L("将剧本保存到当前服务"))
                  : L("当前服务未开放剧本编辑"))
            .accessibilityIdentifier("playbook-save")
        }
    }

    private var headerStateText: String {
        if store.isRename {
            if let loaded = store.loadedName,
               store.documents.contains(where: { $0.name == store.currentName }) {
                return L("将另存为「\(store.currentName)」并覆盖已有剧本；原剧本「\(loaded)」保留")
            }
            return L("将另存为新名称；原剧本保留")
        }
        if store.hasUnappliedYAMLChanges {
            return store.yamlError != nil ? L("YAML 有语法错误，尚未应用") : L("YAML 有未应用的修改")
        }
        if store.hasUnsavedChanges { return L("有未保存的修改") }
        guard let stored = store.storedCopyOfOpenPlaybook else { return L("尚未确认服务端版本") }
        guard stored == store.draft?.original else { return L("服务端版本已变化，请重新选择此剧本。") }
        return store.hasYAMLSource ? L("展开后的剧本与服务端一致，YAML 原文仅在客户端保留") : L("与服务端一致")
    }

    private var readOnlyBanner: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L("当前服务未开放剧本编辑。已保存的剧本仍可查看。"), systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
                .accessibilityIdentifier("playbooks-read-only")
            WorkbenchTechnicalDetails(text: "playbooks.write", identifier: "playbooks-write-technical")
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 7))
    }

    private func metadata(_ draft: PlaybookDraft) -> some View {
        // In YAML mode the editor holds the source of truth. Letting the
        // metadata fields edit the form draft beside unapplied YAML text would
        // split one document into two versions.
        let editable = store.canWrite && store.editorMode == .form
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L("名称")) {
                TextField(L("剧本名称"), text: Binding(get: { store.draft?.name ?? "" },
                                                 set: { store.setName($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!editable)
                    .accessibilityIdentifier("playbook-name")
            }
            LabeledContent(L("描述")) {
                TextField(L("可选描述"), text: Binding(get: { store.draft?.detail ?? "" },
                                                 set: { store.setDetail($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!editable)
                    .accessibilityIdentifier("playbook-description")
            }
            LabeledContent(L("标签")) {
                TextField(L("逗号分隔，例如 运维, 发布"), text: Binding(get: { store.draft?.tagsText ?? "" },
                                                              set: { store.setTags($0) }))
                    .textFieldStyle(.roundedBorder)
                    .disabled(!editable)
                    .accessibilityIdentifier("playbook-tags")
            }
            LabeledContent(L("风险覆盖")) {
                Picker(L("风险覆盖"), selection: Binding(
                    get: { store.draft?.riskOverride?.rawValue ?? "" },
                    set: { store.setRiskOverride(PlaybookRiskOverride(rawValue: $0)) })) {
                    Text(L("不覆盖（按命令分类）")).tag("")
                    ForEach(PlaybookRiskOverride.allCases) { level in
                        Text(level.title).tag(level.rawValue)
                    }
                }
                .labelsHidden()
                .disabled(!editable)
                .accessibilityIdentifier("playbook-risk-override")
            }
            if let unknown = draft.unrecognisedRiskOverride {
                Label(L("风险覆盖的值「\(unknown)」不在本版本认识的范围内，保存时会原样保留。"),
                      systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("playbook-risk-unknown")
            }
            if !draft.extra.isEmpty {
                Label(L("这个剧本还有本版本不认识的顶层字段：\(draft.extra.keys.sorted().joined(separator: L("、")))。它们会原样保留并在保存时一起提交。"),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("playbook-unknown-keys")
            }
        }
    }

    @ViewBuilder private func editor(_ draft: PlaybookDraft) -> some View {
        if store.editorMode == .form {
            PlaybookStepEditor(store: store)
        } else {
            PlaybookYAMLEditor(store: store)
        }
    }
}

// MARK: - Step editor

private struct PlaybookStepEditor: View {
    @Bindable var store: PlaybookStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("步骤")).font(.headline)
                if store.draft?.isParameterised == true {
                    Text(L("参数化")).font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                if store.draft?.isParameterised != true {
                    Button(L("启用参数与说明")) { store.enableParameters() }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(!store.canWrite)
                        .help(L("把普通命令列表转成可带说明和参数的高级步骤，命令与顺序不变"))
                        .accessibilityIdentifier("playbook-enable-params")
                }
                Button {
                    store.addStep()
                } label: {
                    Label(L("添加步骤"), systemImage: "plus")
                }
                .buttonStyle(.borderless).font(.caption)
                .disabled(!store.canWrite)
                .accessibilityIdentifier("playbook-add-step")
            }
            if let refusal = store.draft?.original?.formRefusal {
                Label(L("这个剧本无法用表单安全编辑：\(refusal)请切换到 YAML 查看原文。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("playbook-form-refusal")
            } else {
                VStack(spacing: 6) {
                    ForEach(Array((store.draft?.steps ?? []).enumerated()), id: \.element.id) { index, step in
                        PlaybookStepRow(store: store, index: index, step: step)
                    }
                    if (store.draft?.steps ?? []).isEmpty {
                        Text(L("还没有步骤。至少需要一步才能保存。"))
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                }
            }
        }
    }
}

private struct PlaybookStepRow: View {
    @Bindable var store: PlaybookStore
    let index: Int
    let step: PlaybookStepDraft
    @State private var expanded = false

    private var canEdit: Bool { store.canWrite }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 6) {
                Text("\(index + 1)").font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary).frame(width: 20, alignment: .trailing)
                    .padding(.top, 4)
                VStack(alignment: .leading, spacing: 4) {
                    TextField(L("命令（可用 {{参数名}}）"), text: Binding(
                        get: { step.command },
                        set: { store.setStepCommand(id: step.id, value: $0) }))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .disabled(!canEdit)
                        .accessibilityIdentifier("playbook-step-\(index)")
                    if store.draft?.isParameterised == true {
                        TextField(L("这一步的说明（可选）"), text: Binding(
                            get: { step.detail },
                            set: { store.setStepDetail(id: step.id, value: $0) }))
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .disabled(!canEdit)
                            .accessibilityIdentifier("playbook-step-detail-\(index)")
                    }
                    if !step.placeholders.isEmpty {
                        let captured = (store.draft?.steps ?? []).prefix(index).compactMap {
                            $0.extra["capture_stdout_as"]?.stringValue
                        }
                        let declared = Set(step.params.map(\.name) + captured)
                        let missing = step.placeholders.filter { !declared.contains($0) }
                        HStack(spacing: 4) {
                            Text(L("占位符：\(step.placeholders.map { "{{\($0)}}" }.joined(separator: " "))"))
                                .font(.caption2).foregroundStyle(.secondary)
                            if !missing.isEmpty {
                                Text(L("（未声明：\(missing.joined(separator: L("、")))）"))
                                    .font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        .accessibilityIdentifier("playbook-step-placeholders-\(index)")
                    }
                }
                Button {
                    expanded.toggle()
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .help(step.params.isEmpty ? L("展开参数配置") : L("\(step.params.count) 个参数"))
                .accessibilityIdentifier("playbook-step-expand-\(index)")
                Button {
                    store.removeStep(id: step.id)
                } label: {
                    Image(systemName: "trash").font(.caption)
                }
                .buttonStyle(.plain)
                .disabled(!canEdit)
                .help(L("删除第 \(index + 1) 步"))
                .accessibilityIdentifier("playbook-step-remove-\(index)")
                VStack(spacing: 2) {
                    Button {
                        move(by: -1)
                    } label: { Image(systemName: "chevron.up").font(.caption2) }
                        .buttonStyle(.plain)
                        .disabled(!canEdit || index == 0)
                        .accessibilityLabel(L("上移第 \(index + 1) 步"))
                    Button {
                        move(by: 1)
                    } label: { Image(systemName: "chevron.down").font(.caption2) }
                        .buttonStyle(.plain)
                        .disabled(!canEdit || index >= (store.draft?.steps.count ?? 1) - 1)
                        .accessibilityLabel(L("下移第 \(index + 1) 步"))
                }
            }
            if expanded {
                PlaybookParamEditor(store: store, step: step)
                    .padding(.leading, 26)
            }
        }
        .padding(7)
        .background(.quinary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.quaternary))
        .onDrag {
            NSItemProvider(object: step.id.uuidString as NSString)
        }
        .onDrop(of: [.text], delegate: PlaybookStepDropDelegate(store: store, target: step.id))
    }

    private func move(by offset: Int) {
        let steps = store.draft?.steps ?? []
        guard let from = steps.firstIndex(where: { $0.id == step.id }) else { return }
        let to = from + offset
        guard to >= 0, to < steps.count else { return }
        store.moveSteps(from: IndexSet(integer: from), to: offset > 0 ? to + 1 : to)
    }
}

/// Drag-to-reorder for steps.
///
/// Reordering is a move, not a copy: the item is removed from its old index and
/// inserted at the target, which is why the offsets differ by one when moving
/// down (`IndexSet.move` expects the destination *before* removal).
private struct PlaybookStepDropDelegate: DropDelegate {
    let store: PlaybookStore
    let target: UUID

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let id = UUID(uuidString: text) else { return }
            Task { @MainActor in
                let steps = store.draft?.steps ?? []
                guard let from = steps.firstIndex(where: { $0.id == id }),
                      let to = steps.firstIndex(where: { $0.id == target }),
                      from != to
                else { return }
                store.moveSteps(from: IndexSet(integer: from), to: from < to ? to + 1 : to)
            }
        }
        return true
    }
}

private struct PlaybookParamEditor: View {
    @Bindable var store: PlaybookStore
    let step: PlaybookStepDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("参数")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    store.addParam(stepID: step.id)
                } label: {
                    Label(L("添加参数"), systemImage: "plus")
                }
                .buttonStyle(.borderless).font(.caption2)
                .disabled(!store.canWrite)
                .accessibilityIdentifier("playbook-add-param")
            }
            if store.supportsRuntimeVariables {
                TextField(L("将标准输出保存为变量"), text: Binding(
                    get: { step.extra["capture_stdout_as"]?.stringValue ?? "" },
                    set: { store.setCaptureStdout(id: step.id, value: $0) }))
                    .font(.caption)
                    .disabled(!store.canWrite)
                    .accessibilityIdentifier("playbook-capture-stdout")
            }
            ForEach(step.params) { param in
                HStack(spacing: 5) {
                    TextField(L("名称"), text: Binding(
                        get: { param.name },
                        set: { value in store.updateParam(stepID: step.id, paramID: param.id) { $0.name = value } }))
                        .textFieldStyle(.roundedBorder).font(.caption)
                        .frame(width: 96)
                        .disabled(!store.canWrite)
                    TextField(L("说明"), text: Binding(
                        get: { param.detail },
                        set: { value in store.updateParam(stepID: step.id, paramID: param.id) { $0.detail = value } }))
                        .textFieldStyle(.roundedBorder).font(.caption)
                        .disabled(!store.canWrite)
                    Toggle(L("有默认值"), isOn: Binding(
                        get: { param.hasDefault },
                        set: { value in store.updateParam(stepID: step.id, paramID: param.id) { $0.hasDefault = value } }))
                        .toggleStyle(.checkbox).font(.caption2)
                        .disabled(!store.canWrite)
                    TextField(L("默认值"), text: Binding(
                        get: { param.defaultValue },
                        set: { value in store.updateParam(stepID: step.id, paramID: param.id) { $0.defaultValue = value } }))
                        .textFieldStyle(.roundedBorder).font(.caption)
                        .frame(width: 90)
                        .disabled(!store.canWrite || !param.hasDefault)
                    Toggle(L("必填"), isOn: Binding(
                        get: { param.required },
                        set: { value in store.updateParam(stepID: step.id, paramID: param.id) { $0.required = value } }))
                        .toggleStyle(.checkbox).font(.caption2)
                        .disabled(!store.canWrite)
                    Button {
                        store.removeParam(stepID: step.id, paramID: param.id)
                    } label: {
                        Image(systemName: "minus.circle").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canWrite)
                    .accessibilityLabel(L("删除参数 \(param.name.isEmpty ? L("未命名") : param.name)"))
                }
            }
            if step.params.isEmpty {
                Text(L("这一步没有参数。命令里的 {{名称}} 会作为未声明占位符提示。"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - YAML editor

private struct PlaybookYAMLEditor: View {
    @Bindable var store: PlaybookStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("YAML").font(.headline)
                Spacer()
                Button(L("从表单重新生成")) {
                    store.requestRegenerateYAML()
                }
                .buttonStyle(.borderless).font(.caption)
                .help(L("从当前表单生成 YAML，替换原文"))
                .accessibilityIdentifier("playbook-yaml-regenerate")
                Button(L("应用到表单")) {
                    _ = store.applyYAML(switchingToForm: true)
                }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityIdentifier("playbook-yaml-apply")
            }
            Text(L("别名按值展开，序列作为列表值使用。保存提交展开后的剧本，注释、锚点和别名仅保留在当前编辑器。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("playbook-yaml-expansion")
            if store.yamlEditorShowsOlderSource {
                Label(L("表单内容已变化。这里仍保留之前的 YAML 原文。切回表单可继续操作，或确认重新生成。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("playbook-yaml-source-warning")
            }
            ZStack(alignment: .topLeading) {
                PlaybookYAMLTextView(text: Binding(get: { store.yamlText },
                                                   set: { store.setYAMLText($0) }),
                                     identifier: "playbook-yaml",
                                     editable: !store.busy)
                    .frame(minHeight: 240)
                if store.yamlText.isEmpty {
                    Text(L("在这里编辑 YAML。语法错误会保留原文并给出行列。"))
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                        .allowsHitTesting(false)
                }
            }
            if let error = store.yamlError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("playbook-yaml-error")
                if let line = store.yamlErrorLine {
                    Text(L("错误出现在第 \(line) 行附近。原文已保留，没有覆盖任何内容。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// A plain-text editor for YAML.
///
/// Deliberately not `TextEditor`: that one performs smart quotes, dash and text
/// replacement, which silently rewrites YAML (`--` becomes an en dash, straight
/// quotes become curly ones). Every one of those is turned off here.
struct PlaybookYAMLTextView: NSViewRepresentable {
    @Binding var text: String
    let identifier: String
    let editable: Bool

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlaybookYAMLTextView

        init(_ parent: PlaybookYAMLTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor.textBackgroundColor
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor.separatorColor.cgColor

        let textView = NSTextView()
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.allowsUndo = true
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 7, height: 7)
        textView.string = text
        textView.delegate = context.coordinator
        textView.setAccessibilityIdentifier(identifier)
        textView.setAccessibilityRole(.textArea)
        scroll.documentView = textView
        DispatchQueue.main.async {
            textView.textContainer?.containerSize = NSSize(width: max(1, scroll.contentSize.width),
                                                           height: .greatestFiniteMagnitude)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        textView.isEditable = editable
        guard !textView.string.utf8.elementsEqual(text.utf8) else { return }
        let selection = textView.selectedRange()
        textView.string = text
        let length = (text as NSString).length
        textView.setSelectedRange(NSRange(location: min(selection.location, length),
                                          length: min(selection.length, length - min(selection.location, length))))
    }
}

// MARK: - Preview

private struct PlaybookPreviewSection: View {
    @Bindable var store: PlaybookStore

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("预演")).font(.headline)
                Text(L("只展开模板，不执行任何命令，也不代表授权会通过。"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if store.dryRunning { ProgressView().controlSize(.small) }
                Button {
                    Task { await store.runDryRun() }
                } label: {
                    Label(L("预演命令"), systemImage: "doc.text.magnifyingglass")
                }
                .disabled(store.dryRunning || store.draft == nil || store.previewNeedsSave)
                .help(store.previewNeedsSave
                      ? L("请先保存修改再预演")
                      : L("查看参数替换后的命令"))
                .accessibilityIdentifier("playbook-dry-run")
            }
            if store.previewNeedsSave, store.draft != nil {
                Label(store.yamlEditorShowsOlderSource
                      ? L("请先返回表单，或明确应用 YAML 原文后再预演。")
                      : (store.hasUnappliedYAMLChanges
                         ? L("YAML 中有尚未应用的修改。预演只针对已保存的定义，请先应用到表单并保存。")
                         : L("草稿有未保存的修改或尚未保存。预演只针对已保存的定义，请先保存。")),
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("playbook-preview-needs-save")
            }
            if let reason = store.previewGuardUnavailableReason, store.draft != nil {
                Label(L("当前服务无法核对预演对应的剧本版本。预演仅供参考，请升级服务后重新预演再运行。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-preview-guard-missing")
                WorkbenchTechnicalDetails(text: reason, identifier: "playbook-preview-guard-technical")
            }

            PlaybookParamSection(store: store)

            if let error = store.dryRunError {
                Label(L("预演失败。请查看详情中的原因。"), systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red)
                    .accessibilityIdentifier("playbook-dry-run-error")
                WorkbenchTechnicalDetails(text: error, identifier: "playbook-dry-run-technical")
            }
            if let run = store.dryRun {
                if store.previewIsCurrent {
                    ForEach(run.steps, id: \.step) { step in
                        PlaybookDryRunRow(step: step)
                    }
                } else if store.dryRunUnverified {
                    Label(L("此预演未能核对剧本版本，只供参考。请升级服务并重新预演后再运行。"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("playbook-dry-run-unverified")
                } else {
                    Label(L("预演结果已作废：命令、参数或剧本内容已经变化。请重新预演。"),
                          systemImage: "arrow.clockwise.circle")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("playbook-dry-run-stale")
                }
            }
        }
        .padding(11)
        .background(.quinary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }
}

private struct PlaybookParamSection: View {
    @Bindable var store: PlaybookStore

    var body: some View {
        let definitions = store.paramDefinitions
        if !definitions.isEmpty || !store.undeclaredPlaceholders.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text(L("参数")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(definitions) { definition in
                    HStack(spacing: 6) {
                        Text(definition.name).font(.caption.monospaced())
                            .frame(width: 100, alignment: .leading)
                        TextField(definition.defaultValue.map { L("默认：\($0)") } ?? (definition.required ? L("必填") : L("可选")),
                                  text: Binding(get: { store.paramValues[definition.name] ?? "" },
                                                set: { store.setParamValue(definition.name, $0) }))
                            .textFieldStyle(.roundedBorder).font(.caption)
                            .accessibilityIdentifier("playbook-param-\(definition.name)")
                        if definition.required && definition.defaultValue == nil {
                            Text(L("必填")).font(.caption2).foregroundStyle(.orange)
                        }
                        if !definition.detail.isEmpty {
                            Text(definition.detail).font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                ForEach(store.undeclaredPlaceholders, id: \.self) { name in
                    HStack(spacing: 6) {
                        Text(name).font(.caption.monospaced())
                            .frame(width: 100, alignment: .leading)
                        TextField(L("未在步骤里声明；留空会保留占位符原文"),
                                  text: Binding(get: { store.paramValues[name] ?? "" },
                                                set: { store.setParamValue(name, $0) }))
                            .textFieldStyle(.roundedBorder).font(.caption)
                        Text(L("未声明")).font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}

private struct PlaybookDryRunRow: View {
    let step: PlaybookDryRunStep

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(L("第 \(step.step + 1) 步")).font(.caption.weight(.semibold))
                if step.paramsUsed.isEmpty {
                    Text(L("无参数")).font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(L("使用参数：\(step.paramsUsed.joined(separator: L("、")))"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if step.commandTemplate != step.commandResolved {
                Text(L("模板：\(step.commandTemplate)"))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text(step.commandResolved)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(5)
                .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
            if !step.runtimeVariables.isEmpty {
                Text(L("运行时输出变量：\(step.runtimeVariables.joined(separator: ", "))"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !step.unresolvedPlaceholders.isEmpty {
                Label(L("未替换的占位符：\(step.unresolvedPlaceholders.map { "{{\($0)}}" }.joined(separator: " "))。运行会原样执行它们。"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-dry-run-unresolved-\(step.step)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playbook-dry-run-step-\(step.step)")
    }
}

// MARK: - Run

private struct PlaybookRunSection: View {
    let workspace: Workspace
    @Bindable var store: PlaybookStore

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(L("正式运行")).font(.headline)
                Text(L("命令将在所选 SSH 主机上依次运行。"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if store.running { ProgressView().controlSize(.small) }
                Button {
                    store.requestRun()
                } label: {
                    Label(store.running ? L("运行中…") : L("正式运行…"), systemImage: "play.fill")
                        .frame(minWidth: 108)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.running || store.runBlockedReason != nil || store.pending != nil)
                .help(runBlockedMessage ?? L("核对目标和命令后确认运行"))
                .accessibilityIdentifier("playbook-run")
            }

            HStack(spacing: 10) {
                LabeledContent(L("目标主机")) {
                    Picker(L("目标主机"), selection: Binding(get: { store.runHost ?? "" },
                                                      set: { store.runHost = $0.isEmpty ? nil : $0 })) {
                        Text(L("选择 SSH 主机…")).tag("")
                        ForEach(workspace.hosts) { host in
                            Text("\(host.name) · \(host.address)").tag(host.name)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320, alignment: .leading)
                    .disabled(store.running)
                    .accessibilityIdentifier("playbook-run-host")
                }
                if workspace.remoteServiceName == nil {
                    Toggle(L("跳过人工审批"), isOn: Binding(get: { store.runForce },
                                                      set: { store.runForce = $0 }))
                        .toggleStyle(.checkbox)
                        .disabled(store.running)
                        .help(L("启用后将跳过人工审批。其他执行规则仍然适用，操作会记入审计。"))
                        .accessibilityIdentifier("playbook-run-force")
                }
                Spacer()
            }

            HStack(spacing: 10) {
                LabeledContent(L("原因")) {
                    TextField(L("可选：记录到审计与审批卡"), text: Binding(get: { store.runReason },
                                                              set: { store.runReason = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("playbook-run-reason")
                }
                LabeledContent(L("变更编号")) {
                    TextField(L("可选"), text: Binding(get: { store.runChangeID },
                                                  set: { store.runChangeID = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("playbook-run-change-id")
                }
            }

            if let message = runBlockedMessage {
                Text(message).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-run-blocked")
                if message != store.runBlockedReason {
                    WorkbenchTechnicalDetails(text: store.runBlockedReason, identifier: "playbook-run-blocked-technical")
                }
            }

            if let error = store.runError {
                Label(store.runUncertain
                      ? L("运行结果未知。命令可能已在目标主机上执行，请先核对审计。应用不会自动重发。")
                      : L("运行失败。请查看详情中的原因。"),
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-run-error")
                WorkbenchTechnicalDetails(text: error, identifier: "playbook-run-technical")
            }

            if workspace.supportsShared("playbooks.runs") {
                Text(L("当前服务保留的正式运行也可在任务历史中查看。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-run-history-note")
            }

            if let result = store.runResult {
                PlaybookRunResultView(result: result)
            } else if !store.running, !store.runUncertain, store.runError == nil {
                Text(L("运行后可查看每一步的状态和输出。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("playbook-run-idle")
            }
        }
        .padding(11)
        .background(.quinary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    private var runBlockedMessage: String? {
        guard let reason = store.runBlockedReason else { return nil }
        if !store.previewNeedsSave, workspace.available,
           (!workspace.supportsPlaybookRunGuard || !workspace.supportsPlaybookDryRunGuard) {
            return L("当前服务无法核对预演和实际运行是否使用同一版本。请升级服务，再重新载入并预演。")
        }
        return reason
    }
}

struct PlaybookRunResultView: View {
    let result: PlaybookRunResult

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(L("运行结果")).font(.subheadline.weight(.semibold))
                Label(result.success ? L("整次运行成功") : L("整次运行未成功"),
                      systemImage: result.success ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(result.success ? .green : .red)
                    .accessibilityIdentifier("playbook-run-outcome")
                Text(L("已返回 \(result.stepsCompleted.count) 步 · 总计 \(result.totalDurationMs) ms"))
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
            Text(L("剧本：\(result.playbook) · 主机：\(result.host)"))
                .font(.caption).foregroundStyle(.secondary)
            // The daemon checks every step's authorization *before* the first
            // command runs, so a rejected approval means nothing ran at all.
            if result.stepsCompleted.isEmpty && !result.success {
                Label(L("没有执行任何步骤。所有步骤须在运行前通过授权。"),
                      systemImage: "shield.lefthalf.filled")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playbook-run-zero-executed")
            }
            ForEach(result.stepsCompleted, id: \.step) { step in
                PlaybookStepResultRow(step: step, host: result.host)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playbook-run-result")
    }
}

private struct PlaybookStepResultRow: View {
    let step: PlaybookStepResult
    let host: String

    private var exit: Int? { step.result?.exitCode }

    private var status: (text: String, color: Color, symbol: String) {
        if let error = step.error, !error.isEmpty {
            return (L("执行错误"), .red, "exclamationmark.triangle.fill")
        }
        if step.result == nil {
            return (L("未收到此步骤的结果"), .orange, "questionmark.circle.fill")
        }
        switch exit {
        case .some(0): return (L("成功（退出码 0）"), .green, "checkmark.circle.fill")
        case .some(let code): return (L("失败（退出码 \(code)）"), .red, "xmark.circle.fill")
        case .none: return (L("已完成，无退出码"), .orange, "questionmark.circle.fill")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(L("第 \(step.step + 1) 步")).font(.caption.weight(.semibold))
                Label(status.text, systemImage: status.symbol)
                    .font(.caption).foregroundStyle(status.color)
                    .accessibilityIdentifier("playbook-step-status-\(step.step)")
                if let duration = step.result?.durationMs {
                    Text("\(duration) ms").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text(step.command)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let error = step.error, !error.isEmpty {
                WorkbenchTechnicalDetails(
                    text: "host: \(host)\nstep: \(step.step + 1)\n\(error)",
                    identifier: "playbook-step-error-\(step.step)")
            }
            if let result = step.result {
                if result.isTruncated {
                    Label(L("输出已截断：丢弃中间 \(result.droppedBytes) 字节。"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption2).foregroundStyle(.orange)
                }
                if !result.stdout.isEmpty {
                    PlaybookOutputBlock(title: L("标准输出"), text: result.stdout,
                                        identifier: "playbook-step-stdout-\(step.step)")
                }
                if !result.stderr.isEmpty {
                    PlaybookOutputBlock(title: L("标准错误"), text: result.stderr,
                                        identifier: "playbook-step-stderr-\(step.step)")
                }
            }
        }
        .padding(7)
        .background(.background.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playbook-step-result-\(step.step)")
    }
}

private struct PlaybookOutputBlock: View {
    let title: String
    let text: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .padding(5)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        }
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Notice

private struct PlaybookNoticeBar: View {
    let text: String
    let isError: Bool
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(isError ? .red : .secondary)
            Text(text).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            if isError {
                Button(L("复制详情")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("playbooks-notice-copy")
            }
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("关闭提示"))
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(NativeAppColors.chrome)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("playbooks-notice")
    }
}
