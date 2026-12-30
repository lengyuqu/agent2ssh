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
    @Environment(\.controlActiveState) private var windowState

    private var selection: TerminalPaneSelection {
        // Read the console's focus observation so a toolbar button or text
        // field updates the marker even when the current tab stays selected.
        let focus = ConsoleMenuWindowFocus.shared
        _ = focus.terminalInputAvailable
        return TerminalPaneSelection.resolve(
            selected: active, displayed: workspace.tabs.displayed && workspace.isPresentedService,
            attached: session.isAttached, windowIsKey: windowState == .key && focus.keyWindow === session.view.window,
            firstResponder: session.view.holdsFirstResponder)
    }

    private func openCredentialHost() {
        session.view.credentialActions.editMissing { binding in
            guard let onHostAction, workspace.remoteServiceName == nil, workspace.isPresentedService,
                  workspace.daemonHealth?.instanceId.flatMap(UUID.init(uuidString:)) == binding.daemonInstance,
                  let route = workspace.sharedHostRoute(binding.host), session.matches(route.host),
                  workspace.tabs.containing(session) != nil else { return false }
            onHostAction(.edit(route.host))
            return true
        }
    }

    private var selectionColor: Color {
        selection == .receivingInput ? NativeAppColors.accent : .secondary
    }

    private var closeButton: some View {
        TerminalChromeCloseButton(title: L("关闭分屏 \(session.title)"),
                                  identifier: "close-pane-\(session.host)-\(session.number)") {
            workspace.requestClosePane(session)
        }
    }

    /// A grouped pane's header is on only when layout prefers it for this pane.
    /// Folded panes keep their controls in an overlay without resizing the PTY.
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
                    if active && !Task.isCancelled { session.focus() }
                }
        }
        .overlay {
            if grouped && session.recoveryIntent != nil {
                VStack(spacing: 5) {
                    Text(L("已恢复离线布局"))
                        .font(.callout).foregroundStyle(.secondary)
                    if workspace.canReconnectRestoredPane(session) {
                        Button(session.reopenLabel) {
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
            if grouped && selection != .unselected {
                Rectangle()
                    .strokeBorder(selectionColor.opacity(selection == .receivingInput ? 0.95 : 0.55),
                                  lineWidth: selection == .receivingInput ? 2 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .topTrailing) {
            if grouped && !headerShown && layout.mode != .focus {
                HStack(spacing: 4) {
                    if let detail = selection.detail {
                        Image(systemName: selection.icon)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(selectionColor)
                            .accessibilityLabel(detail)
                            .help(detail)
                    }
                    RegionFoldButton(region: .headers, shown: false) {
                        layout.setPaneHeader(session.id, shown: true)
                    }
                    closeButton
                }
                .padding(.horizontal, 4)
                .background(NativeAppColors.floating, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(NativeAppColors.line).allowsHitTesting(false) }
                .padding(.trailing, 6).padding(.top, 4)
                .opacity(hovering || active ? 1 : 0.75)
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
        .overlay(alignment: .bottomTrailing) {
            if let notice = session.credentialNotice {
                VStack(alignment: .leading, spacing: 7) {
                    Text(notice).accessibilityIdentifier("terminal-credential-notice")
                    if session.credentialMissing {
                        TerminalCredentialFallback(
                            canEnter: session.view.credentialActions.canEnterOnce,
                            canEdit: onHostAction != nil,
                            submit: session.view.credentialActions.submitMissing,
                            cancel: session.view.credentialActions.cancelMissing,
                            edit: openCredentialHost
                        )
                    }
                }
                .font(.callout)
                .padding(.vertical, 5)
                .padding(.horizontal, 8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                .padding(6)
                .allowsHitTesting(session.credentialMissing)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if grouped && !headerShown && session.recoveryIntent == nil && (session.isClosed || session.error != nil) {
                Button(session.connectionFailure?.title ?? (session.error == nil ? session.status : L("终端状态")),
                       systemImage: session.error == nil ? "bolt.slash" : "exclamationmark.triangle.fill") {
                    showStatus = true
                }
                .buttonStyle(.bordered).controlSize(.small)
                .help(session.sessionDetail + " · " + (session.connectionFailure?.title ?? session.error ?? session.status))
                .accessibilityValue(session.sessionDetail)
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

    private var paneTarget: some View {
        let spoken: [String?] = [selection.detail, session.status, session.address, session.error]
        let hint: [String?] = [selection.detail, session.sessionDetail, session.address, session.displayCwd, session.status]
        return Button { workspace.selectTerminal(session) } label: {
            HStack(spacing: 5) {
                Image(systemName: selection.icon)
                    .font(.system(size: 12))
                    .foregroundStyle(selectionColor)
                    .accessibilityHidden(true)
                Text(session.sessionDetail)
                    .font(.system(size: 12, weight: active ? .semibold : .regular))
                    .lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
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
        .accessibilityLabel(L("聚焦 \(session.sessionDetail)"))
        .accessibilityValue(spoken.compactMap { $0 }.joined(separator: " · "))
        .accessibilityIdentifier("focus-pane-\(session.host)-\(session.number)")
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .help(hint.compactMap { $0 }.joined(separator: " · "))
    }

    private var header: some View {
        HStack(spacing: 6) {
            paneTarget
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
                .help(session.sessionDetail + " · " + (session.connectionFailure?.title ?? session.error ?? session.status))
                .accessibilityValue(session.sessionDetail)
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
            closeButton
        }
        .font(.system(size: 11))
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background {
            Rectangle().fill(NativeAppColors.chrome)
            if active { selectionColor.opacity(selection == .receivingInput ? 0.14 : 0.07) }
        }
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
                Text(workspace.restoredPaneNotice(session) ?? session.error ?? session.closedMessage)
                    .textSelection(.enabled)
            }
            if !session.isClosed && session.connectionFailure == nil {
                Text(L("请核对输入行。如需清除残留输入，可按 Control-C。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.isClosed, session.recoveryIntent == nil, let id = session.localEnvironmentID,
               let reason = workspace.localTerminalUnavailable(environmentID: id) {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            if session.isClosed && workspace.canReopen(session) {
                Button(session.reopenLabel) {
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



/// The value lives only in the secure control and its one-time dispatch.
private struct TerminalCredentialFallback: View {
    let canEnter: Bool
    let canEdit: Bool
    let submit: (String) -> Void
    let cancel: () -> Void
    let edit: () -> Void
    @State private var entering = false
    @State private var value = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if entering {
                SecureField(L("仅本次输入，不保存"), text: $value)
                    .focused($fieldFocused)
                    .accessibilityIdentifier("terminal-credential-secure-entry")
            }
            HStack {
                if canEnter {
                    if entering {
                        Button(L("发送密码")) {
                            let entry = value
                            value = ""
                            submit(entry)
                        }
                        .disabled(value.isEmpty)
                    } else {
                        Button(L("仅本次输入…")) {
                            entering = true
                            fieldFocused = true
                        }
                    }
                }
                if canEdit { Button(L("前往主机编辑"), action: edit) }
                Button(L("取消"), action: cancel)
            }
        }
        .onDisappear { value = "" }
    }
}
