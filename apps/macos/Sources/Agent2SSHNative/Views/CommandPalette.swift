import AppKit
import SwiftUI

/// Only the built-in page shortcuts repeat a generic caption. A host,
/// task or MCP destination can carry essential targeting information.
enum PalettePresentation {
    static func showsDetail(group: PaletteGroup, destination: PaletteDestination) -> Bool {
        if group == .pages, case .module = destination { return false }
        return true
    }

    static func scrollAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.12)
    }
}

/// ⌘⇧P — the global command palette. It only navigates, selects existing
/// objects and pre-fills existing surfaces; it has no action that approves,
/// rejects, deletes, resets config or runs a command by itself.
struct CommandPalette: View {
    let workspace: Workspace
    let onChoose: (PaletteDestination) -> Void
    let onClose: () -> Void
    let mcpDirectory: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var state: PaletteState
    @State private var notice: String?
    @State private var showMcpGroups = false
    @State private var paletteWindow: NSWindow?
    @State private var keyMonitor: Any?
    @FocusState private var searchFocused: Bool

    init(workspace: Workspace, initialQuery: String = "", mcpDirectory: Bool = false,
         onChoose: @escaping (PaletteDestination) -> Void = { _ in },
         onClose: @escaping () -> Void = {}) {
        self.workspace = workspace
        self.onChoose = onChoose
        self.onClose = onClose
        self.mcpDirectory = mcpDirectory
        _state = State(initialValue: PaletteState(query: initialQuery, openedRevision: workspace.hostRevision))
    }

    private var mcpQuery: String? { PaletteSearch.mcpQuery(state.query, directory: mcpDirectory) }

    private var commands: [PaletteCommand] {
        if let mcpQuery {
            return PaletteModel.mcpCommands(query: mcpQuery, workspace: workspace)
        }
        return PaletteSearch.filter(PaletteModel.commands(for: workspace, query: state.query), query: state.query)
    }

    private func grouped(_ results: [PaletteCommand]) -> [(PaletteGroup, [PaletteCommand])] {
        return PaletteGroup.allCases.compactMap { group in
            let rows = results.filter { $0.group == group }
            return rows.isEmpty ? nil : (group, rows)
        }
    }

    var body: some View {
        let results = commands
        let groups = grouped(results)
        ZStack(alignment: .top) {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture { closeFromBackdrop() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                searchField
                Divider()
                if groups.isEmpty {
                    emptyState
                } else {
                    resultList(groups)
                }
                Divider()
                footer
            }
            .frame(maxWidth: 620, maxHeight: 460)
            .background(NativeAppColors.raised)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(contrast == .increased ? 0.48 : 0.16)))
            .shadow(color: .black.opacity(0.28), radius: 22, x: 0, y: 10)
            .padding(.horizontal, 16)
            .padding(.top, 40)
            .padding(.bottom, 24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("command-palette")
        }
        .background(WindowAccessor { window in
            if paletteWindow !== window { paletteWindow = window }
        })
        .onAppear {
            syncSelection()
            installKeyMonitor()
            DispatchQueue.main.async {
                if ModuleNavigationInput.blocker(destination: paletteWindow) == nil { searchFocused = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            guard let window = event.object as? NSWindow, window === paletteWindow,
                  !searchFocused, ModuleNavigationInput.blocker(destination: window) == nil else { return }
            searchFocused = true
        }
        .onDisappear { removeKeyMonitor() }
        .onChange(of: workspace.hostRevision) { _, revision in
            state.syncRevision(revision)
            syncSelection()
        }
        .onChange(of: results) { _, _ in
            syncSelection()
        }
        .onChange(of: state.query) { _, _ in
            notice = nil
            syncSelection()
        }
    }

    private func syncSelection() {
        let results = commands
        state.refresh(results: results)
    }

    // MARK: Search field

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: mcpQuery != nil ? "puzzlepiece.extension" : "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(mcpDirectory ? L("按名称搜索 MCP 工具，可附加定位参数") :
                      L("搜索页面、主机、动作、设置或片段，输入 > 查找 MCP 工具"), text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($searchFocused)
                .accessibilityIdentifier("palette-search")
            if !state.query.isEmpty {
                Button { state.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(L("清空搜索")).accessibilityLabel(L("清空搜索"))
                    .accessibilityIdentifier("palette-clear")
            }
            Text(mcpQuery != nil ? L("MCP 工具名") : "⌘⇧P")
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
    }

    // MARK: Results

    private func resultList(_ groups: [(PaletteGroup, [PaletteCommand])]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: []) {
                    ForEach(groups, id: \.0) { group, rows in
                        Text(group.title)
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 3)
                            .accessibilityIdentifier("palette-group-\(group.rawValue)")
                        ForEach(rows) { command in
                            row(command)
                                .id(command.id)
                        }
                    }
                }
                .padding(.bottom, 6)
            }
            .frame(maxHeight: 360)
            .onChange(of: state.selectedID) { _, id in
                guard let id else { return }
                withAnimation(PalettePresentation.scrollAnimation(reduceMotion: reduceMotion)) {
                    proxy.scrollTo(id)
                }
            }
            .accessibilityIdentifier("palette-results")
        }
    }

    private func row(_ command: PaletteCommand) -> some View {
        let selected = state.selectedID == command.id
        return Button {
            choose(command)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: command.systemImage)
                    .font(.system(size: 13))
                    .frame(width: 20)
                    .foregroundStyle(command.isEnabled ? NativeAppColors.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(command.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(command.isEnabled ? Color.primary : Color.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if PalettePresentation.showsDetail(group: command.group, destination: command.destination) {
                        Text(command.detail)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if case .disabled(let reason) = command.availability {
                        Text(L("不可用：\(reason)"))
                            .font(.caption2).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                if let shortcut = command.shortcut {
                    Text(shortcut)
                        .font(.caption.monospaced())
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(selected ? .primary : .secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? NativeAppColors.selected(fallback: .accentColor.opacity(0.16)) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(NativeAppColors.accent).frame(width: 3)
                        .padding(.vertical, 5).allowsHitTesting(false)
                }
            }
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(rowLabel(command))
        .accessibilityLabel(rowLabel(command))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .accessibilityIdentifier("palette-row-\(command.id)")
    }

    private func rowLabel(_ command: PaletteCommand) -> String {
        var parts = [command.title, command.group.title, command.detail]
        if let shortcut = command.shortcut { parts.append(shortcut) }
        if case .disabled(let reason) = command.availability { parts.append(L("不可用：\(reason)")) }
        return parts.joined(separator: L("，"))
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: mcpQuery != nil ? "puzzlepiece.extension" : "magnifyingglass")
                .font(.title3).foregroundStyle(.secondary)
            if mcpQuery != nil {
                Text(L("没有匹配的 MCP 工具名")).font(.callout)
                Text(L("输入 > 后跟工具名片段，例如 >ssh_exec、>resident_session。MCP 工具只映射到已有原生界面，不会在面板中执行。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(L("没有匹配的动作或主机")).font(.callout)
                Text(state.query.isEmpty ? L("当前没有可用动作。") : L("尝试更短的关键词，或输入 > 查找 MCP 工具对应的原生功能。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 26)
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("palette-empty")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let notice {
                Text(notice).font(.caption2).foregroundStyle(.orange).lineLimit(1)
                    .accessibilityIdentifier("palette-notice")
            } else {
                Text(mcpDirectory ? L("↑↓ 选择 · ↵ 确认 · Esc 清空/关闭") :
                    L("↑↓ 选择 · ↵ 确认 · Esc 清空/关闭 · 输入 > 查找 MCP 工具名"))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if mcpQuery != nil, workspace.remoteServiceName == nil {
                Button(L("工具组…")) { showMcpGroups.toggle() }
                    .font(.caption)
                    .accessibilityIdentifier("palette-mcp-groups")
                    .popover(isPresented: $showMcpGroups, arrowEdge: .bottom) {
                        McpToolGroupsHelp()
                            .padding(14)
                            .frame(width: 420)
                    }
            }
            Text(L("\(commands.count) 项")).font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
                .accessibilityIdentifier("palette-count")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: Key handling

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window === paletteWindow else { return event }
            return handleKey(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the event was consumed. During IME composition the
    /// event always passes through so the input method can commit or cancel.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let key = PaletteEventRouter.paletteKey(forKeyCode: event.keyCode, modifiers: event.modifierFlags)
        else { return false }
        let composing = NativeKeyboardInput.hasMarkedText(event.window?.firstResponder)
        if !composing, showMcpGroups || ModuleNavigationInput.blocker(destination: event.window) != nil {
            return false
        }
        if !composing, state.openedRevision != workspace.hostRevision {
            state.syncRevision(workspace.hostRevision)
            notice = L("导航来源已变化，请重新选择。")
            return true
        }
        let results = commands
        let decision = PaletteKeyPolicy.decide(key, isComposing: composing, query: state.query,
                                               hasSelection: state.selectedID != nil,
                                               resultCount: results.count, isRepeat: event.isARepeat)
        switch decision {
        case .handledByIME, .passThrough:
            return false
        case .suppressRepeat:
            return true
        case .move(let delta):
            state.move(delta, results: results)
            notice = nil
            return true
        case .execute:
            guard let selected = state.selected(in: results) else { return true }
            choose(selected)
            return true
        case .clearQuery:
            state.query = ""
            notice = nil
            return true
        case .close:
            onClose()
            return true
        }
    }

    private func closeFromBackdrop() {
        guard !showMcpGroups, ModuleNavigationInput.blocker(destination: paletteWindow) == nil else { return }
        onClose()
    }

    private func choose(_ command: PaletteCommand) {
        guard workspace.isPresentedService else {
            notice = L("请重新选择服务。")
            return
        }
        if let blocker = ModuleNavigationInput.blocker(destination: paletteWindow) {
            notice = blocker.message
            return
        }
        guard !showMcpGroups else {
            notice = ModuleNavigationBlocker.popover.message
            return
        }
        guard state.openedRevision == workspace.hostRevision,
              commands.contains(command) else {
            state.syncRevision(workspace.hostRevision)
            syncSelection()
            notice = L("导航来源已变化，请重新选择。")
            return
        }
        guard command.isEnabled else {
            notice = command.availability.reason ?? L("该动作当前不可用")
            return
        }
        onChoose(command.destination)
    }
}

/// Reports the hosting window once the view is in the hierarchy, so the local
/// key monitor only consumes keys sent to the palette's own window.
private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in onWindow(view?.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in onWindow(nsView?.window) }
    }
}
