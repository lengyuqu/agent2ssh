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
            content(fileLimit: max(210, geometry.size.height - 190))
        }
    }

    private func content(fileLimit: CGFloat) -> some View {
        VStack(spacing: 0) {
            if let session = workspace.terminal {
                TerminalTabBar(workspace: workspace, newTab: newTab, showingFiles: showingFiles) {
                    showingFiles.toggle()
                    if !showingFiles { session.focus() }
                }
                if session.isClosed || session.error != nil {
                    sessionNotice(session)
                }
                TerminalPane(terminal: session)
                    .id(session.id)
                    .clipped()
                    .accessibilityIdentifier("terminal")
                    .task(id: session.id) {
                        await Task.yield()
                        if !Task.isCancelled { session.focus() }
                    }
                    .frame(minHeight: 138, maxHeight: .infinity)
                if showingFiles {
                    divider(fileLimit: fileLimit)
                    TerminalFilesView(session: session, enabled: workspace.supportsTerminalFiles) {
                        showingFiles = false
                        session.focus()
                    }
                    .id(session.id)
                    .frame(height: min(fileLimit, max(210, fileHeight - drawerDrag)))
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
                .onEnded { value in fileHeight = min(fileLimit, max(210, fileHeight - value.translation.height)) })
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
    @State private var renaming: TerminalSession?

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(workspace.tabs.sessions) { session in
                            tab(session).id(session.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: workspace.terminal?.id, initial: true) { _, id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }
            Button("新建标签页", systemImage: "plus", action: newTab)
                .disabled(!workspace.available)
                .help("为 \(workspace.terminal?.host ?? "当前主机") 新建终端标签页  ⌘T")
                .accessibilityIdentifier("new-terminal-tab")
            Button(showingFiles ? "收起文件" : "打开文件", systemImage: showingFiles ? "folder.fill" : "folder",
                   action: toggleFiles)
                .labelStyle(.titleAndIcon)
                .disabled(!showingFiles && !(workspace.supportsTerminalFiles && workspace.terminal?.canUseFiles == true))
                .help(workspace.supportsTerminalFiles ? "当前标签页的文件  ⌘⇧F" : "当前 daemon 不提供终端文件管理")
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .accessibilityIdentifier("toggle-terminal-files")
                .padding(.leading, 13)
            Menu {
                Button("命名当前标签页…") { renaming = workspace.terminal }
                    .accessibilityIdentifier("rename-current-tab")
                Divider()
                ForEach(workspace.tabs.sessions) { session in
                    Button {
                        workspace.selectTerminal(session)
                    } label: {
                        Label("\(session.title)  ·  \(session.address)",
                              systemImage: workspace.terminal === session ? "checkmark" : "terminal")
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
        .sheet(item: $renaming, onDismiss: { workspace.terminal?.focus() }) { session in
            TabTitleEditor(session: session)
        }
    }

    private func tab(_ session: TerminalSession) -> some View {
        let active = workspace.terminal === session
        return HStack(spacing: 4) {
            Button {
                workspace.selectTerminal(session)
            } label: {
                HStack(spacing: 7) {
                    if session.isOpening {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle()
                            .fill(session.isClosed ? Color.secondary : (session.error != nil ? .orange : .mint))
                            .frame(width: 7, height: 7)
                    }
                    Text(session.title)
                        .font(.system(size: 13, weight: active ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    if session.hasNewOutput {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.blue)
                    }
                }
                .frame(minWidth: 74, maxWidth: 168, minHeight: 34, alignment: .leading)
                .contentShape(Rectangle())
            }
            .foregroundStyle(active ? Color.white : Color.white.opacity(0.78))
            .accessibilityIdentifier("tab-\(session.host)-\(session.number)")
            .accessibilityAddTraits(active ? [.isSelected] : [])
            Button {
                workspace.requestClose(session)
            } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                    .frame(width: 21, height: 24).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("关闭 \(session.title)")
            .accessibilityIdentifier(active ? "close-terminal" : "close-tab-\(session.id)")
            .help("关闭 \(session.title)")
        }
        .padding(.leading, 12).padding(.trailing, 5)
        .background(active ? Color(red: 0.055, green: 0.067, blue: 0.086) : Color.white.opacity(0.055),
                    in: UnevenRoundedRectangle(topLeadingRadius: 8, topTrailingRadius: 8))
        .overlay(alignment: .top) {
            if active { Capsule().fill(Color.accentColor).frame(height: 2).padding(.horizontal, 10) }
        }
        .help("\(session.address) · \(session.status)")
        .contextMenu {
            if workspace.hosts.contains(where: session.matches) {
                Button("为 \(session.host) 新建标签页") { workspace.openTerminal(for: session.host, newTab: true) }
            }
            Button("命名标签页…") { renaming = session }
            Divider()
            Button("关闭此标签页") { workspace.requestClose(session) }
        }
    }
}

private struct TabTitleEditor: View {
    let session: TerminalSession
    @State private var draft: String
    @Environment(\.dismiss) private var dismiss

    init(session: TerminalSession) {
        self.session = session
        _draft = State(initialValue: session.nickname)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("命名标签页").font(.headline)
            Text("\(session.defaultTitle)  ·  \(session.address)")
                .font(.callout).foregroundStyle(.secondary)
            TextField("查看日志", text: $draft)
                .accessibilityIdentifier("tab-nickname")
            Text("仅在此标签页显示，留空可恢复默认名称。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("完成") {
                    session.nickname = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("tab-rename-save")
            }
        }
        .padding(20).frame(width: 370)
    }
}
