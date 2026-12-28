import SwiftUI

struct TerminalSplitView: View {
    let tab: TerminalTab
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    var onHostAction: ((HostAction) -> Void)? = nil

    var body: some View {
        GeometryReader { geometry in
            let placement = place(in: geometry.size)
            ZStack(alignment: .topLeading) {
                ForEach(placement.panes) { item in
                    TerminalSplitPane(session: item.pane, active: tab.active === item.pane,
                                      grouped: tab.hasMultipleSlots, workspace: workspace,
                                      layout: layout, tab: tab, slot: item.slot, onHostAction: onHostAction)
                        .frame(width: item.frame.width, height: item.frame.height)
                        .clipped()
                        .position(x: item.frame.midX, y: item.frame.midY)
                }
                ForEach(placement.emptySlots) { item in
                    TerminalSlotMenu(tab: tab, slot: item.id, workspace: workspace)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(NativeAppColors.canvas)
                        .frame(width: item.frame.width, height: item.frame.height)
                        .clipped()
                        .position(x: item.frame.midX, y: item.frame.midY)
                }
                ForEach(placement.dividers) { item in
                    TerminalDivider(item: item, layoutOrigin: geometry.frame(in: .global).origin,
                                    identifier: dividerIdentifier(item))
                        .frame(width: item.frame.width, height: item.frame.height)
                        .position(x: item.frame.midX, y: item.frame.midY)
                }
            }
            .onChange(of: geometry.size, initial: true) { _, size in
                guard workspace.tabs.currentTab === tab else { return }
                workspace.tabs.viewport = size
            }
        }
    }

    private func place(in size: CGSize) -> TerminalPlacement {
        var placement = TerminalPlacement()
        tab.displayLayout.place(in: CGRect(origin: .zero, size: size), slots: tab.slots, into: &placement)
        return placement
    }

    private func dividerIdentifier(_ item: TerminalPlacement.Divider) -> String {
        let base = "terminal-divider-\(item.split.direction.rawValue)"
        guard tab.preset == .grid, item.split.direction == .right else { return base }
        return base + (item.frame.minY == 0 ? "-top" : "-bottom")
    }
}

private struct TerminalSplitPane: View {
    let session: TerminalSession
    let active: Bool
    let grouped: Bool
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    let tab: TerminalTab
    let slot: Int?
    let onHostAction: ((HostAction) -> Void)?
    @State private var showStatus = false
    @State private var hovering = false

    /// A grouped pane's header is on only when layout prefers it for this pane.
    /// Hovering a folded pane never expands the header row (which would resize
    /// the PTY); it reveals a lightweight floating capsule overlay instead.
    private var headerShown: Bool {
        grouped && layout.mode != .focus && layout.headerShown(for: session.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            if headerShown { header }
            TerminalPane(terminal: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .task {
                    await Task.yield()
                    if !Task.isCancelled { session.focus() }
                }
        }
        .overlay {
            if grouped && session.recoveryIntent != nil {
                VStack(spacing: 5) {
                    Text(L("已恢复离线布局"))
                        .font(.callout).foregroundStyle(.secondary)
                    if workspace.canReconnectRestoredPane(session) {
                        Button(L("重新连接")) {
                            workspace.openTerminal(for: session.host, reopening: session)
                        }
                        .accessibilityIdentifier("work-recovery-reconnect")
                        .help(L("重新连接将打开一个新终端。"))
                    } else {
                        Text(workspace.restoredPaneNotice(session) ?? "")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .overlay {
            if grouped && active {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            // A folded header keeps a lightweight floating capsule in the
            // corner so hovering never changes TerminalPane height or PTY size.
            if grouped && !headerShown && layout.mode != .focus {
                HStack(spacing: 4) {
                    RegionFoldButton(region: .headers, shown: false) {
                        layout.setPaneHeader(session.id, shown: true)
                    }
                    Button { workspace.requestClosePane(session) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .medium))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("关闭分屏 \(session.title)"))
                    .accessibilityIdentifier("close-pane-\(session.host)-\(session.number)")
                    .help(L("关闭分屏"))
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.quaternary))
                .padding(.trailing, 6).padding(.top, 4)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .accessibilityIdentifier("pane-hover-capsule-\(session.host)-\(session.number)")
            }
        }
        .overlay(alignment: .topLeading) {
            if let slot, !headerShown, layout.mode != .focus {
                TerminalSlotMenu(tab: tab, slot: slot, workspace: workspace)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.leading, 3).padding(.top, 3)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if grouped && !headerShown && session.recoveryIntent == nil && (session.isClosed || session.error != nil) {
                Button(session.connectionFailure?.title ?? (session.error == nil ? session.status : L("终端状态")),
                       systemImage: session.error == nil ? "bolt.slash" : "exclamationmark.triangle.fill") {
                    showStatus = true
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(session.connectionFailure?.title ?? session.error ?? session.status)
                .accessibilityIdentifier("status-pane-\(session.host)-\(session.number)")
                .popover(isPresented: $showStatus) { status }
                .padding(6)
            }
        }
        .overlay {
            if active, let mode = session.commandPanel {
                GeometryReader { geometry in
                    TerminalCommandPanel(session: session, workspace: workspace, mode: mode,
                                         panelID: session.commandPanelID)
                        .id(session.commandPanelID)
                        .frame(width: min(450, max(180, geometry.size.width - 16)),
                               height: min(420, max(120, geometry.size.height - 16)))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(8)
                }
            }
        }
        .overlay(alignment: .bottom) {
            if active, let request = session.clipboardRequest {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("终端请求写入剪贴板")).font(.callout.bold())
                    Text(L("「\(session.title)」请求复制 \(request.byteCount) 字节。确认后将脱敏并替换剪贴板中的内容。"))
                        .font(.caption)
                    HStack {
                        Button(L("拒绝")) { session.denyClipboardRequest(request.id) }
                            .accessibilityIdentifier("terminal-osc52-deny")
                        Button(L("脱敏并复制")) {
                            Task { await session.confirmClipboardRequest(request.id) }
                        }
                        .accessibilityIdentifier("terminal-osc52-allow")
                    }
                }
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("terminal-osc52-request")
            }
        }
        .onHover { hovering = $0 }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Button { workspace.selectTerminal(session) } label: {
                HStack(spacing: 5) {
                    Image(systemName: active ? "circle.inset.filled" : "circle")
                        .font(.system(size: 10))
                        .foregroundStyle(active ? Color.accentColor : .secondary)
                    Text(session.sessionDetail)
                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    // The real connection target, so two panes of the same
                    // alias are still distinguishable at a glance.
                    Text(session.address)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    // The shell's own reported directory, when it sends OSC 7.
                    // Absent otherwise — never a placeholder, and never probed.
                    if let cwd = session.displayCwd {
                        Text(cwd)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1).truncationMode(.middle)
                            .accessibilityIdentifier("pane-cwd-\(session.host)-\(session.number)")
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(active ? L("\(session.sessionDetail)，活动分屏") : L("聚焦 \(session.sessionDetail)"))
            .accessibilityValue(session.status)
            .accessibilityIdentifier("focus-pane-\(session.host)-\(session.number)")
            .accessibilityAddTraits(active ? [.isSelected] : [])
            .help("\(session.address) · \(session.status)")
            if let slot {
                TerminalSlotMenu(tab: tab, slot: slot, workspace: workspace)
            }
            if session.files.transferring {
                Image(systemName: "arrow.up.arrow.down").font(.caption2)
                    .accessibilityLabel(L("正在传输文件"))
            }
            if session.isOpening {
                ProgressView().controlSize(.mini)
            } else if session.isClosed || session.error != nil {
                Button(L("终端状态"), systemImage: session.error == nil ? "bolt.slash" : "exclamationmark.triangle") {
                    showStatus = true
                }
                .foregroundStyle(session.error == nil ? Color.secondary : .orange)
                .help(session.connectionFailure?.title ?? session.error ?? session.status)
                .accessibilityIdentifier("status-pane-\(session.host)-\(session.number)")
                .popover(isPresented: $showStatus) { status }
            }
            if session.hasNewOutput {
                Circle().fill(.blue).frame(width: 5, height: 5)
                    .help(L("有新输出"))
                    .accessibilityLabel(L("有新输出"))
            }
            RegionFoldButton(region: .headers, shown: true) {
                layout.setPaneHeader(session.id, shown: false)
            }
            .help(L("收起此格标题（本次会话）"))
            Button { workspace.requestClosePane(session) } label: {
                Image(systemName: "xmark").frame(width: 18, height: 22).contentShape(Rectangle())
            }
                .accessibilityLabel(L("关闭分屏 \(session.title)"))
                .accessibilityIdentifier("close-pane-\(session.host)-\(session.number)")
                .help(L("关闭分屏"))
        }
        .font(.system(size: 11))
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(active ? Color.accentColor.opacity(0.14) : Color(NSColor.windowBackgroundColor))
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.sessionDetail).font(.headline)
            if let failure = session.connectionFailure {
                let identifier = "terminal-error-\(session.host)-\(session.number)"
                SSHFailureSummary(failure: failure, identifier: identifier)
                HStack(spacing: 6) {
                    SSHFailureDetailsButton(failure: failure, identifier: identifier)
                    if let onHostAction {
                        TerminalSSHFailureActions(session: session, workspace: workspace, failure: failure,
                                                  identifier: identifier, onHostAction: { action in
                            showStatus = false
                            onHostAction(action)
                        })
                    }
                }
                .controlSize(.small)
            } else {
                Text(workspace.restoredPaneNotice(session) ?? session.error ?? L("SSH 连接已结束，仍可查看输出。"))
                    .textSelection(.enabled)
            }
            if !session.isClosed && session.connectionFailure == nil {
                Text(L("请核对远端输入行。如需清除残留输入，可按 Control-C。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.isClosed && (workspace.canReconnectRestoredPane(session)
                                    || (session.recoveryIntent == nil && workspace.hosts.contains(where: session.matches))) {
                Button(L("重新连接")) {
                    showStatus = false
                    workspace.openTerminal(for: session.host, reopening: session)
                }
                .disabled(!workspace.available)
                .accessibilityIdentifier(session.recoveryIntent == nil ? "reopen-pane-\(session.host)-\(session.number)" : "work-recovery-reconnect")
            }
        }
        .padding(14).frame(width: 290, alignment: .leading)
    }
}

private struct TerminalSlotMenu: View {
    let tab: TerminalTab
    let slot: Int
    let workspace: Workspace

    var body: some View {
        let current = tab.slots.indices.contains(slot) ? tab.slots[slot] : nil
        let others = workspace.tabs.tabs.filter { $0 !== tab }
        Menu {
            ForEach(tab.sessions) { session in
                Button {
                    assign(session)
                } label: {
                    Label("\(session.title) · \(session.address)",
                          systemImage: session === current ? "checkmark" : "terminal")
                }
                .accessibilityIdentifier("terminal-slot-\(slot + 1)-session-\(session.host)-\(session.number)")
            }
            if !others.isEmpty {
                Menu(L("从其他标签移入")) {
                    ForEach(others) { source in
                        Section(source.title) {
                            ForEach(source.sessions) { session in
                                Button("\(session.title) · \(session.address)") { assign(session) }
                                    .accessibilityIdentifier("terminal-slot-\(slot + 1)-session-\(session.host)-\(session.number)")
                            }
                        }
                    }
                }
            }
            if current != nil {
                Divider()
                Button(L("将此格留空")) { assign(nil) }
                    .disabled(tab.visibleSessions.count <= 1)
                    .accessibilityIdentifier("terminal-slot-\(slot + 1)-empty")
            }
        } label: {
            if current == nil {
                Label(L("分配已有终端"), systemImage: "plus.rectangle")
                    .lineLimit(1)
                    .labelStyle(.titleAndIcon)
            } else {
                Image(systemName: "arrow.left.arrow.right")
                    .frame(width: 18, height: 18)
            }
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .font(.caption)
        .accessibilityLabel(L("分配已有终端"))
        .accessibilityIdentifier("terminal-slot-\(slot + 1)")
        .help(L("分配已有终端"))
    }

    private func assign(_ session: TerminalSession?) {
        if workspace.tabs.assign(session, to: slot, in: tab), let active = workspace.terminal {
            workspace.selectTerminal(active)
        }
    }
}

private struct TerminalDivider: View {
    let item: TerminalPlacement.Divider
    let layoutOrigin: CGPoint
    let identifier: String

    var body: some View {
        let horizontal = item.split.direction.horizontal
        Rectangle().fill(.quaternary)
            .overlay {
                Capsule().fill(.secondary)
                    .frame(width: horizontal ? 2 : 24, height: horizontal ? 24 : 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    let position = horizontal
                        ? value.location.x - layoutOrigin.x - item.frame.midX
                        : value.location.y - layoutOrigin.y - item.frame.midY
                    item.move(to: item.position + position)
                })
            .help(L("拖动调整分屏大小"))
            .accessibilityElement()
            .accessibilityLabel(horizontal ? L("左右分屏分隔线") : L("上下分屏分隔线"))
            .accessibilityIdentifier(identifier)
            .accessibilityValue(item.length > 0 ? "\(Int(100 * item.position / item.length))%" : "")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: item.move(to: item.position + 24)
                case .decrement: item.move(to: item.position - 24)
                @unknown default: break
                }
            }
    }
}
