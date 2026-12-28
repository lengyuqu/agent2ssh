import SwiftUI

struct ConsoleActions {
    let search: () -> Void
    let newTab: () -> Void
    let cycle: (Int) -> Void
    let jump: (Int) -> Void
    let toggleSidebar: () -> Void
    let toggleApprovals: () -> Void
    let split: (TerminalSplitDirection) -> Void
    let canSplit: (TerminalSplitDirection) -> Bool
    let cyclePane: (Int) -> Void
    let paneCount: Int
    let count: Int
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
    let canBroadcast: Bool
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

struct ConsoleCommands: Commands {
    let lifecycle: AppLifecycle
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.consoleActions) private var actions
    @FocusedValue(\.moduleNavigation) private var navigation

    @FocusedValue(\.terminalFilePanel) private var filePanel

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
            Button(L("新建终端标签页")) { actions?.newTab() }.keyboardShortcut("t")
            Divider()
            Button(L("上一个标签页")) { actions?.cycle(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled((actions?.count ?? 0) < 2)
            Button(L("下一个标签页")) { actions?.cycle(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled((actions?.count ?? 0) < 2)
            ForEach(0..<min(9, actions?.count ?? 0), id: \.self) { index in
                Button(L("切换到标签页 \(index + 1)")) { actions?.jump(index) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button(L("向右分屏")) { actions?.split(.right) }
                .keyboardShortcut("d")
                .disabled(actions?.canSplit(.right) != true)
            Button(L("向下分屏")) { actions?.split(.below) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(actions?.canSplit(.below) != true)
            Button(L("聚焦上一个分屏")) { actions?.cyclePane(-1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled((actions?.paneCount ?? 0) < 2)
            Button(L("聚焦下一个分屏")) { actions?.cyclePane(1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled((actions?.paneCount ?? 0) < 2)
            Divider()
            Button(L("打开 / 收起终端文件面板")) { filePanel?.toggle() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(filePanel?.canToggle != true)
            Button(L("显示或隐藏主机侧栏")) { actions?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Button(L("显示或隐藏审批")) { actions?.toggleApprovals() }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Divider()
            Button(L("管理命令片段…")) { actions?.showSnippets() }
            Divider()
            Button(L("广播到已连接终端…")) { actions?.openBroadcast() }
                .disabled(actions?.canBroadcast != true)
                .accessibilityIdentifier("menu-open-broadcast")
        }
        CommandMenu(L("隧道")) {
            Button(L("隧道列表")) { actions?.showTunnels() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button(L("新建隧道…")) { actions?.newTunnel() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            // The menu bar keeps snippets insertable in focus mode, where the
            // terminal toolbar is folded away.
            Menu(L("插入命令片段")) {
                ForEach(actions?.snippetNames ?? [], id: \.self) { name in
                    Button(name) { actions?.insertSnippet(name) }
                }
                if actions?.snippetNames.isEmpty != false {
                    Text(L("还没有命令片段"))
                }
            }
            .disabled(actions?.snippetNames.isEmpty != false)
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
            Button(L("有序文件批处理…")) { actions?.openOrderedSFTPBatch() }
                .accessibilityIdentifier("menu-open-binary-file")
            Divider()
            Button(L("执行命令…")) { actions?.openExecution() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            // ⌘⇧P now belongs to the command palette (PM25); Playbooks moved
            // to the free ⌘⌥P combination.
            Button(L("剧本…")) { actions?.openPlaybooks() }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .accessibilityIdentifier("menu-open-playbooks")
        }
        CommandMenu(L("布局")) {
            Button(L("布局与工具栏…")) { actions?.togglePalette() }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            ForEach(LayoutMode.allCases.filter { $0 != .focus }) { mode in
                Button("\(mode.title)") { actions?.setMode(mode) }
                    .keyboardShortcut(KeyEquivalent(Character(String((LayoutMode.allCases.firstIndex(of: mode) ?? 0) + 1))),
                                      modifiers: [.command, .option])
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
}
