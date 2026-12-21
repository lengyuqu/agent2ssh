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
    let leaveFocus: () -> Void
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
    /// PM17. The system menu reaches it so broadcast stays usable in focus
    /// mode, where the terminal toolbar is folded.
    let openBroadcast: () -> Void
    let canBroadcast: Bool
}

private struct ConsoleActionsKey: FocusedValueKey {
    typealias Value = ConsoleActions
}

extension FocusedValues {
    var consoleActions: ConsoleActions? {
        get { self[ConsoleActionsKey.self] }
        set { self[ConsoleActionsKey.self] = newValue }
    }
}

struct ConsoleCommands: Commands {
    @FocusedValue(\.consoleActions) private var actions

    var body: some Commands {
        CommandMenu("终端") {
            Button("搜索主机") { actions?.search() }.keyboardShortcut("f")
            Button("新建终端标签页") { actions?.newTab() }.keyboardShortcut("t")
            Divider()
            Button("上一个标签页") { actions?.cycle(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled((actions?.count ?? 0) < 2)
            Button("下一个标签页") { actions?.cycle(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled((actions?.count ?? 0) < 2)
            ForEach(0..<min(9, actions?.count ?? 0), id: \.self) { index in
                Button("切换到标签页 \(index + 1)") { actions?.jump(index) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button("向右分屏") { actions?.split(.right) }
                .keyboardShortcut("d")
                .disabled(actions?.canSplit(.right) != true)
            Button("向下分屏") { actions?.split(.below) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(actions?.canSplit(.below) != true)
            Button("聚焦上一个分屏") { actions?.cyclePane(-1) }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled((actions?.paneCount ?? 0) < 2)
            Button("聚焦下一个分屏") { actions?.cyclePane(1) }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled((actions?.paneCount ?? 0) < 2)
            Divider()
            Button("显示或隐藏主机侧栏") { actions?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Button("显示或隐藏审批") { actions?.toggleApprovals() }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Divider()
            Button("管理命令片段…") { actions?.showSnippets() }
            Divider()
            Button("广播到已连接终端…") { actions?.openBroadcast() }
                .disabled(actions?.canBroadcast != true)
                .accessibilityIdentifier("menu-open-broadcast")
        }
        CommandMenu("隧道") {
            Button("隧道列表") { actions?.showTunnels() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("新建隧道…") { actions?.newTunnel() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Divider()
            // The menu bar keeps snippets insertable in focus mode, where the
            // terminal toolbar is folded away.
            Menu("插入命令片段") {
                ForEach(actions?.snippetNames ?? [], id: \.self) { name in
                    Button(name) { actions?.insertSnippet(name) }
                }
                if actions?.snippetNames.isEmpty != false {
                    Text("还没有命令片段")
                }
            }
            .disabled(actions?.snippetNames.isEmpty != false)
        }
        CommandMenu("工具") {
            Button("执行命令…") { actions?.openExecution() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            Button("Playbooks…") { actions?.openPlaybooks() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .accessibilityIdentifier("menu-open-playbooks")
        }
        CommandMenu("布局") {
            Button("布局与工具栏…") { actions?.togglePalette() }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Divider()
            ForEach(LayoutMode.allCases) { mode in
                Button("\(mode.title)") { actions?.setMode(mode) }
                    .keyboardShortcut(KeyEquivalent(Character(String((LayoutMode.allCases.firstIndex(of: mode) ?? 0) + 1))),
                                      modifiers: [.command, .option])
            }
            Divider()
            Button("退出专注") { actions?.leaveFocus() }
                .disabled(actions?.mode != .focus)
        }
    }
}
