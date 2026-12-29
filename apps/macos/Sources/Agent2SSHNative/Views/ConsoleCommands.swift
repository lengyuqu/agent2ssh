import AppKit
import SwiftUI

@MainActor
struct ConsoleActions {
    let workspace: Workspace
    let tabs: ConsoleTabMenu
    let search: () -> Void
    let newTab: () -> Void
    let cycle: (Int) -> Void
    let jump: (UUID) -> Void
    let toggleSidebar: () -> Void
    let toggleApprovals: () -> Void
    let split: (TerminalSplitDirection) -> Void
    let canSplit: (TerminalSplitDirection) -> Bool
    let cyclePane: (Int) -> Void
    let setMode: (LayoutMode) -> Void
    let toggleFocus: () -> Void
    let togglePalette: () -> Void
    let mode: LayoutMode
    /// Tunnels and snippets are reachable from the system menu bar, which is
    /// what keeps them usable in focus mode — every toolbar that would normally
    /// carry them is folded there.
    let showTunnels: () -> Void
    let newTunnel: () -> Void
    let snippetNames: [String]
    let snippetTarget: TerminalSession?
    let allowsSnippets: Bool
    var canInsertSnippet: Bool {
        guard allowsSnippets, let snippetTarget, snippetTarget === workspace.terminal,
              snippetTarget.visible, snippetTarget.isAttached else { return false }
        let focus = ConsoleMenuWindowFocus.shared
        return focus.terminalInputAvailable && focus.focusedTerminal === snippetTarget.view
    }
    let insertSnippet: (String) -> Void
    let showSnippets: () -> Void
    let openExecution: () -> Void
    /// PM14. The menu reaches the Playbooks window so it stays available in focus
    /// mode, where the terminal toolbar is folded away.
    let openPlaybooks: () -> Void
    let openBinaryFile: () -> Void
    let openOrderedSFTPBatch: () -> Void
    /// PM17. The system menu reaches it so broadcast stays usable in focus
    /// mode, where the terminal toolbar is folded.
    let openBroadcast: () -> Void

    var canCreateTab: Bool {
        workspace.available && workspace.remoteAllowsTerminal
            && (!workspace.hosts.isEmpty || workspace.localTerminalUnavailable == nil)
    }
    var canCreateTunnel: Bool { workspace.available && !workspace.hosts.isEmpty }
    var canBroadcast: Bool { workspace.available && workspace.broadcastCandidates().count >= 2 }
}

@MainActor
struct ConsoleTabMenu {
    struct Entry: Identifiable {
        let id: UUID
        let title: String
        let isSelected: Bool
        let shortcut: KeyboardShortcut?
    }

    let entries: [Entry]
    let paneCount: Int

    init(tabs: TerminalTabs, terminalPageDisplayed: Bool) {
        entries = tabs.tabs.enumerated().map { index, tab in
            Entry(id: tab.id, title: tab.title, isSelected: tab === tabs.currentTab,
                  shortcut: index < 9 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1)))) : nil)
        }
        paneCount = terminalPageDisplayed && tabs.displayed ? tabs.currentTab?.visibleSessions.count ?? 0 : 0
    }

    /// Resolve the menu item's identity when invoked. The strip may have been
    /// reordered or the tab closed since AppKit built the menu.
    static func currentIndex(of id: UUID, in tabs: TerminalTabs) -> Int? {
        tabs.tabs.firstIndex { $0.id == id }
    }
}

@MainActor @Observable
final class ConsoleMenuWindowFocus: NSObject {
    static let shared = ConsoleMenuWindowFocus()
    private var revision = 0

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(keyWindowChanged(_:)), name: NSWindow.didResignKeyNotification, object: nil)
    }

    @objc private func keyWindowChanged(_ notification: Notification) { revision += 1 }

    // A text field can become first responder without changing the key window.
    // Never retain a terminal view in the application's long-lived menu.
    private(set) var terminalInputAvailable = false

    var focusedTerminal: TerminalInputView? {
        guard let input = NSApp.keyWindow?.firstResponder as? TerminalInputView,
              input.canZoomTerminal else { return nil }
        return input
    }

    func updateTerminalAvailability() {
        let enabled = focusedTerminal != nil
        if terminalInputAvailable != enabled { terminalInputAvailable = enabled }
    }

    var keyWindow: NSWindow? {
        _ = revision
        return NSApp.keyWindow
    }

    static func ownsCommands(window: NSWindow?, keyWindow: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === keyWindow && window.attachedSheet == nil
    }
}

private struct ConsoleActionsKey: FocusedValueKey {
    typealias Value = ConsoleActions
}

private struct TerminalFilePanelKey: FocusedValueKey {
    typealias Value = TerminalFilePanelAction
}

extension FocusedValues {
    var terminalFilePanel: TerminalFilePanelAction? {
        get { self[TerminalFilePanelKey.self] }
        set { self[TerminalFilePanelKey.self] = newValue }
    }

    var consoleActions: ConsoleActions? {
        get { self[ConsoleActionsKey.self] }
        set { self[ConsoleActionsKey.self] = newValue }
    }
}

@MainActor
struct ConsoleCommands: Commands {
    let lifecycle: AppLifecycle
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.consoleActions) private var focusedActions
    @FocusedValue(\.moduleNavigation) private var focusedNavigation
    @FocusedValue(\.terminalFilePanel) private var focusedFilePanel

    // AppKit-managed auxiliary windows may leave the main SwiftUI scene's
    // focused values installed. Scope the commands to its actual key window.
    private var isMainWindowKey: Bool {
        ConsoleMenuWindowFocus.ownsCommands(window: lifecycle.mainWindow,
                                           keyWindow: ConsoleMenuWindowFocus.shared.keyWindow)
    }

    private var actions: ConsoleActions? {
        guard isMainWindowKey, let focusedActions, focusedActions.workspace.isPresentedService else { return nil }
        return focusedActions
    }

    private var navigation: ModuleNavigationActions? { isMainWindowKey ? focusedNavigation : nil }
    private var filePanel: TerminalFilePanelAction? { isMainWindowKey ? focusedFilePanel : nil }

    var body: some Commands {
        let _ = AppearancePreferences.shared.language
        CommandGroup(after: .appInfo) {
            Button(L("检查更新")) {
                lifecycle.workspace.settingsSection = .about
                lifecycle.openSettings?()
                NativeUpdater.shared.check()
            }
        }
        CommandGroup(after: .help) {
            Button(L("首次使用向导…")) { openWindow(id: FirstRunWizard.windowID) }
                .accessibilityIdentifier("menu-first-run")
        }
        CommandGroup(after: .windowArrangement) {
            Button(L("显示主窗口")) { lifecycle.showMainWindow() }
        }
        CommandMenu(L("终端")) {
            Button(L("搜索主机")) { actions?.search() }.keyboardShortcut("f")
                .disabled(actions == nil)
            Button(L("新建终端标签页")) {
                if let actions, actions.canCreateTab { actions.newTab() }
            }
            .keyboardShortcut("t")
            .disabled(actions?.canCreateTab != true)
            if let actions, actions.workspace.remoteServiceName == nil {
                LocalTerminalEnvironmentMenu(workspace: actions.workspace, source: "menu")
            }
            Divider()
            Button(L("上一个标签页")) { actions?.cycle(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled((actions?.tabs.entries.count ?? 0) < 2)
            Button(L("下一个标签页")) { actions?.cycle(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled((actions?.tabs.entries.count ?? 0) < 2)
            if let actions, !actions.tabs.entries.isEmpty {
                Menu(L("切换到标签页")) {
                    ForEach(actions.tabs.entries) { tab in
                        Toggle(isOn: Binding(get: { tab.isSelected }, set: { _ in
                            ModuleNavigationInput.afterMenuTracking {
                                guard ModuleNavigationInput.allowsNavigation() else { return }
                                self.actions?.jump(tab.id)
                            }
                        })) { Text(verbatim: tab.title) }
                        .keyboardShortcut(tab.shortcut)
                        .accessibilityIdentifier("menu-terminal-tab-\(tab.id.uuidString)")
                    }
                }
            }
            Divider()
            Group {
                Button(L("放大终端文字")) { ConsoleMenuWindowFocus.shared.focusedTerminal?.zoomTerminal(.increase) }
                    .keyboardShortcut("=")
                    .accessibilityIdentifier("menu-terminal-zoom-in")
                Button(L("缩小终端文字")) { ConsoleMenuWindowFocus.shared.focusedTerminal?.zoomTerminal(.decrease) }
                    .keyboardShortcut("-")
                    .accessibilityIdentifier("menu-terminal-zoom-out")
                Button(L("恢复默认终端字号")) { ConsoleMenuWindowFocus.shared.focusedTerminal?.zoomTerminal(.reset) }
                    .keyboardShortcut("0")
                    .accessibilityIdentifier("menu-terminal-zoom-reset")
            }
            .disabled(!ConsoleMenuWindowFocus.shared.terminalInputAvailable)
            Divider()
            Button(L("向右分屏")) { actions?.split(.right) }
                .keyboardShortcut("d")
                .disabled(actions?.canSplit(.right) != true)
            Button(L("向下分屏")) { actions?.split(.below) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(actions?.canSplit(.below) != true)
            Button(L("聚焦上一个分屏")) { actions?.cyclePane(-1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled((actions?.tabs.paneCount ?? 0) < 2)
            Button(L("聚焦下一个分屏")) { actions?.cyclePane(1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled((actions?.tabs.paneCount ?? 0) < 2)
            Divider()
            Button(L("打开 / 收起终端文件面板")) { filePanel?.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(filePanel?.canToggle != true)
            Button(L("显示或隐藏主机侧栏")) { actions?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(actions == nil)
            Button(L("显示或隐藏审批")) { actions?.toggleApprovals() }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(actions == nil)
            Divider()
            Button(L("管理命令片段…")) { actions?.showSnippets() }
                .disabled(actions?.workspace.snippets.supported != true)
            Divider()
            Button(L("广播到已连接终端…")) { actions?.openBroadcast() }
                .disabled(actions?.canBroadcast != true)
                .accessibilityIdentifier("menu-open-broadcast")
        }
        CommandMenu(L("隧道")) {
            Button(L("隧道列表")) { actions?.showTunnels() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(actions == nil)
            Button(L("新建隧道…")) {
                if let actions, actions.canCreateTunnel { actions.newTunnel() }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(actions?.canCreateTunnel != true)
            Divider()
            // The menu bar keeps snippets insertable in focus mode, where the
            // terminal toolbar is folded away.
            Menu(L("插入命令片段")) {
                ForEach(actions?.snippetNames ?? [], id: \.self) { name in
                    Button(name) {
                        if let actions, actions.canInsertSnippet { actions.insertSnippet(name) }
                    }
                }
            }
            .disabled(actions?.canInsertSnippet != true || actions?.snippetNames.isEmpty != false)
        }
        CommandMenu(L("工具")) {
            Button(L("工作草稿恢复…")) {
                lifecycle.showMainWindow()
                (lifecycle.workspace.remoteWorkflow.active ?? lifecycle.workspace).workRecovery.presented = true
            }
            .accessibilityIdentifier("work-recovery-menu")
            Button(L("文件草稿恢复…")) {
                lifecycle.showMainWindow()
                lifecycle.workspace.remoteEditors.openRecoveryList()
            }
            .accessibilityIdentifier("editor-recovery-menu")
            Button(L("全局命令面板…")) { lifecycle.openGlobalCommandPalette() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .accessibilityIdentifier("menu-open-palette")
            Button(L("文件管理…")) {
                let selected = lifecycle.workspace.remoteWorkflow.active ?? lifecycle.workspace
                selected.fileBrowser.open(selected)
            }
            .disabled(lifecycle.workspace.remoteWorkflow.busy || lifecycle.workspace.remoteWorkflow.needsReselection)
            .accessibilityIdentifier("menu-independent-files")
            Button(L("Base64 文件…")) { actions?.openBinaryFile() }
                .disabled(!isAvailable(.binaryFiles))
                .accessibilityIdentifier("menu-open-binary-file")
            Button(L("有序文件批处理…")) { actions?.openOrderedSFTPBatch() }
                .disabled(!isAvailable(.orderedSFTP))
                .accessibilityIdentifier("menu-open-ordered-sftp")
            Divider()
            Button(L("执行命令…")) { actions?.openExecution() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(actions?.workspace.available != true)
            // ⌘⇧P now belongs to the command palette (PM25); Playbooks moved
            // to the free ⌘⌥P combination.
            Button(L("剧本…")) { actions?.openPlaybooks() }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .accessibilityIdentifier("menu-open-playbooks")
                .disabled(actions?.workspace.available != true)
        }
        CommandMenu(L("布局")) {
            Button(L("布局与工具栏…")) { actions?.togglePalette() }
                .keyboardShortcut("l", modifiers: [.command, .option])
                .disabled(actions == nil)
            Divider()
            ForEach(LayoutMode.allCases.filter { $0 != .focus }) { mode in
                Button("\(mode.title)") { actions?.setMode(mode) }
                    .keyboardShortcut(KeyEquivalent(Character(String((LayoutMode.allCases.firstIndex(of: mode) ?? 0) + 1))),
                                      modifiers: [.command, .option])
                    .disabled(actions == nil)
            }
            Button(actions?.mode == .focus ? L("退出专注") : LayoutMode.focus.title) { actions?.toggleFocus() }
                .keyboardShortcut("3", modifiers: [.command, .option])
                .disabled(actions == nil)
                .accessibilityIdentifier("menu-toggle-focus")
        }
        CommandMenu(L("导航")) {
            ForEach(Array(NavigationModule.shortcuts.enumerated()), id: \.element) { index, module in
                Button(module.title) {
                    ModuleNavigationInput.afterMenuTracking { navigation?.open(module) }
                }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))),
                                      modifiers: [.control, .command])
                    .disabled(navigation?.available(module) != true)
                    .accessibilityIdentifier("menu-navigate-\(module.id)")
            }
        }
    }

    private func isAvailable(_ condition: McpPaletteCondition) -> Bool {
        guard let actions else { return false }
        return condition.availability(in: actions.workspace).isEnabled
    }
}
