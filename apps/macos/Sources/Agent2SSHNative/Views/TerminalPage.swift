import SwiftUI

struct TerminalPage: View {
    let workspace: Workspace
    @Binding var action: HostAction?
    let open: (String, Bool) -> Void
    let search: () -> Void
    let newTab: () -> Void
    @State private var showingFiles = false
    @State private var fileHeight = 286.0
    @GestureState private var drawerDrag = 0.0

    var body: some View {
        GeometryReader { geometry in
            let paneHeight = workspace.tabs.currentTab?.layout.minimumSize().height ?? 0
            content(fileLimit: max(150, geometry.size.height - max(190, paneHeight + 45)))
        }
    }

    private func content(fileLimit: CGFloat) -> some View {
        VStack(spacing: 0) {
            if let tab = workspace.tabs.currentTab {
                let session = tab.active
                TerminalTabBar(workspace: workspace, newTab: newTab, showingFiles: showingFiles) {
                    showingFiles.toggle()
                    if !showingFiles { session.focus() }
                }
                if tab.sessions.count == 1, session.isClosed || session.error != nil {
                    sessionNotice(session)
                }
                TerminalSplitView(tab: tab, workspace: workspace)
                    .id(tab.id)
                    .frame(minHeight: 138, maxHeight: .infinity)
                if showingFiles {
                    divider(fileLimit: fileLimit)
                    TerminalFilesView(session: session, enabled: workspace.supportsTerminalFiles) {
                        showingFiles = false
                        session.focus()
                    }
                    .id(session.id)
                    .frame(height: min(fileLimit, max(min(210, fileLimit), fileHeight - drawerDrag)))
                }
            } else {
                welcome
            }
        }
    }

    private func divider(fileLimit: CGFloat) -> some View {
        Rectangle().fill(.quaternary)
            .frame(height: 5)
            .contentShape(Rectangle())
            .overlay { Capsule().fill(.secondary).frame(width: 24, height: 2) }
            .gesture(DragGesture(coordinateSpace: .global)
                .updating($drawerDrag) { value, drag, _ in drag = value.translation.height }
                .onEnded { value in fileHeight = min(fileLimit, max(min(210, fileLimit), fileHeight - value.translation.height)) })
            .help("拖动调整文件面板高度")
    }

    private func sessionNotice(_ session: TerminalSession) -> some View {
        HStack(spacing: 10) {
            Image(systemName: session.error == nil ? "terminal" : "exclamationmark.triangle.fill")
                .foregroundStyle(session.error == nil ? Color.secondary : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(session.error ?? "SSH 连接已结束，仍可查看输出。")
                    .textSelection(.enabled)
                    .accessibilityIdentifier("terminal-error")
                if !session.isClosed {
                    Text("请核对远端输入行。如需清除残留输入，可按 Control-C。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if session.isClosed {
                if workspace.hosts.contains(where: session.matches) {
                    Button("重新连接") { workspace.openTerminal(for: session.host, reopening: session) }
                        .disabled(!workspace.available)
                        .accessibilityIdentifier("reopen-terminal")
                } else {
                    Button("选择主机", action: search)
                }
            }
        }
        .padding(10)
        .background(session.error == nil ? Color.secondary.opacity(0.06) : Color.orange.opacity(0.12))
    }

    private var welcome: some View {
        let selected = workspace.hosts.first { $0.name == workspace.selected }
        return VStack(spacing: 16) {
            Image(systemName: "terminal")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 76, height: 76)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 20))
            VStack(spacing: 6) {
                Text(workspace.available ? (selected?.name ?? (workspace.hosts.isEmpty ? "添加第一台主机" : "连接到主机")) : "本地服务")
                    .font(.title2.weight(.semibold)).lineLimit(2)
                if !workspace.available {
                    Text(workspace.status).textSelection(.enabled)
                } else if let selected {
                    Text(selected.address).monospaced().textSelection(.enabled).foregroundStyle(.secondary)
                } else if workspace.hosts.isEmpty {
                    Text(workspace.canWriteHosts ? "填写 SSH 连接信息，或从已有配置导入。" : "请在现有桌面版中添加主机。")
                } else {
                    Text("双击左侧主机，或搜索后按回车连接。").foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                if !workspace.available {
                    if workspace.discovering { ProgressView().controlSize(.small) }
                    else { Button("重试") { workspace.retry() } }
                } else if let selected {
                    Button("打开终端", systemImage: "terminal") { open(selected.name, false) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("welcome-connect")
                } else if !workspace.hosts.isEmpty {
                    Button("搜索主机  ⌘F", systemImage: "magnifyingglass", action: search)
                        .buttonStyle(.borderedProminent)
                }
                if workspace.available && selected == nil {
                    if workspace.canWriteHosts {
                        Button("新增主机", systemImage: "plus") { action = .create }
                            .accessibilityIdentifier("welcome-create")
                    }
                    if workspace.canImportHosts && workspace.hosts.isEmpty {
                        Button("导入 SSH 配置") { action = .importConfig }
                            .accessibilityIdentifier("welcome-import")
                    }
                }
            }.controlSize(.large)
            if workspace.available && !workspace.hosts.isEmpty {
                HStack(spacing: 18) {
                    hint("⌘T", "新建标签页")
                    hint("⌘1–9", "切换标签页")
                }.padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hint(_ key: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Text(key).padding(.horizontal, 5).padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            Text(text)
        }.font(.callout).foregroundStyle(.secondary)
    }
}

private struct TerminalTabBar: View {
    let workspace: Workspace
    let newTab: () -> Void
    let showingFiles: Bool
    let toggleFiles: () -> Void
    @State private var renaming: TerminalTab?

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(workspace.tabs.tabs) { item in
                            tab(item).id(item.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: workspace.tabs.currentTab?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }
            Button("新建标签页", systemImage: "plus", action: newTab)
                .disabled(!workspace.available)
                .help("为 \(workspace.terminal?.host ?? "当前主机") 新建终端标签页  ⌘T")
                .accessibilityIdentifier("new-terminal-tab")
            splitMenu
                .padding(.leading, 13)
            Button(showingFiles ? "收起文件" : "打开文件", systemImage: showingFiles ? "folder.fill" : "folder",
                   action: toggleFiles)
                .labelStyle(.titleAndIcon)
                .disabled(!showingFiles && !(workspace.supportsTerminalFiles && workspace.terminal?.canUseFiles == true))
                .help(workspace.supportsTerminalFiles ? "当前终端的文件  ⌘⇧F" : "当前 daemon 不提供终端文件管理")
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .accessibilityIdentifier("toggle-terminal-files")
                .padding(.leading, 13)
            Menu {
                Button("命名当前标签页…") { renaming = workspace.tabs.currentTab }
                    .accessibilityIdentifier("rename-current-tab")
                Divider()
                ForEach(workspace.tabs.tabs) { tab in
                    Button {
                        workspace.selectTab(tab)
                    } label: {
                        Label("\(tab.title)  ·  \(tab.address)",
                              systemImage: workspace.tabs.currentTab === tab ? "checkmark" : "terminal")
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .help("全部终端标签页")
            .accessibilityIdentifier("terminal-list")
            .padding(.leading, 13).padding(.trailing, 7)
        }
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 7).padding(.top, 6)
        .frame(height: 40, alignment: .bottom)
        .background(Color(red: 0.12, green: 0.135, blue: 0.155))
        .environment(\.colorScheme, .dark)
        .sheet(item: $renaming, onDismiss: { workspace.terminal?.focus() }) { tab in
            TabTitleEditor(tab: tab)
        }
    }

    private var splitMenu: some View {
        let selected = workspace.selected.flatMap { name in workspace.hosts.first { $0.name == name } }
        return Menu {
            ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                Button(direction.title, systemImage: direction.icon) { workspace.splitTerminal(direction) }
                    .disabled(!workspace.canSplit(direction))
            }
            if let selected, workspace.terminal?.matches(selected) != true {
                Divider()
                ForEach(TerminalSplitDirection.allCases, id: \.self) { direction in
                    Button("\(direction.title)：\(selected.name)", systemImage: direction.icon) {
                        workspace.splitTerminal(direction, host: selected.name)
                    }
                    .disabled(!workspace.canSplit(direction, host: selected.name))
                }
            }
        } label: {
            Image(systemName: "rectangle.split.2x1")
                .accessibilityLabel("终端分屏")
        }
        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
        .help(TerminalSplitDirection.allCases.allSatisfy(workspace.tabs.canSplit)
              ? "终端分屏  ⌘D / ⌘⇧D" : "空间不足时可放大窗口或收起侧栏、文件面板")
        .accessibilityIdentifier("terminal-split-menu")
    }

    private func tab(_ tab: TerminalTab) -> some View {
        let active = workspace.tabs.currentTab === tab
        let sessions = tab.sessions
        let transferring = sessions.filter { $0.files.transferring }.count
        return HStack(spacing: 4) {
            Button {
                workspace.selectTab(tab)
            } label: {
                HStack(spacing: 7) {
                    if sessions.contains(where: \.isOpening) {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle()
                            .fill(sessions.allSatisfy(\.isClosed) ? Color.secondary : (sessions.contains { $0.error != nil } ? .orange : .mint))
                            .frame(width: 7, height: 7)
                    }
                    Text(tab.title)
                        .font(.system(size: 13, weight: active ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    if sessions.count > 1 {
                        Text(sessions.count.formatted()).font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("\(sessions.count) 个终端")
                    }
                    if transferring > 0 {
                        Image(systemName: "arrow.up.arrow.down").font(.caption2)
                            .accessibilityLabel("\(transferring) 个文件传输")
                    }
                    if sessions.contains(where: \.hasNewOutput) {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.blue)
                    }
                }
                .frame(minWidth: 74, maxWidth: 168, minHeight: 34, alignment: .leading)
                .contentShape(Rectangle())
            }
            .foregroundStyle(active ? Color.white : Color.white.opacity(0.78))
            .accessibilityIdentifier("tab-\(tab.originHost)-\(tab.originNumber)")
            .accessibilityAddTraits(active ? [.isSelected] : [])
            Button {
                workspace.requestCloseTab(tab)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                    .frame(width: 21, height: 24).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("关闭 \(tab.title)")
            .accessibilityIdentifier(active ? "close-terminal" : "close-tab-\(tab.id)")
            .help("关闭 \(tab.title)")
        }
        .padding(.leading, 12).padding(.trailing, 5)
        .background(active ? Color(red: 0.055, green: 0.067, blue: 0.086) : Color.white.opacity(0.055),
                    in: UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8))
        .overlay(alignment: .top) {
            if active { Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 10) }
        }
        .help("\(tab.address) · \(tab.active.status)")
        .contextMenu {
            if workspace.hosts.contains(where: tab.active.matches) {
                Button("为 \(tab.active.host) 新建标签页") { workspace.openTerminal(for: tab.active.host, newTab: true) }
            }
            Button("命名标签页…") { renaming = tab }
            Divider()
            Button("关闭此标签页") { workspace.requestCloseTab(tab) }
        }
    }
}

private struct TabTitleEditor: View {
    let tab: TerminalTab
    @State private var draft: String
    @Environment(\.dismiss) private var dismiss

    init(tab: TerminalTab) {
        self.tab = tab
        _draft = State(initialValue: tab.nickname)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("命名标签页").font(.headline)
            Text("\(tab.defaultTitle)  ·  \(tab.address)")
                .font(.callout).foregroundStyle(.secondary)
            TextField("查看日志", text: $draft)
                .accessibilityIdentifier("tab-nickname")
            Text("仅在此标签页显示，留空可恢复默认名称。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("完成") {
                    tab.nickname = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("tab-rename-save")
            }
        }
        .padding(20).frame(width: 370)
    }
}
