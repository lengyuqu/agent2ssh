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
        }
    }
}
