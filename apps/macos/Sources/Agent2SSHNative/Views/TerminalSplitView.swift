import SwiftUI

struct TerminalSplitView: View {
    let tab: TerminalTab
    let workspace: Workspace

    var body: some View {
        GeometryReader { geometry in
            let placement = place(in: geometry.size)
            ZStack(alignment: .topLeading) {
                ForEach(placement.panes) { item in
                    TerminalSplitPane(session: item.pane, active: tab.active === item.pane,
                                      grouped: placement.panes.count > 1, workspace: workspace)
                        .frame(width: item.frame.width, height: item.frame.height)
                        .clipped()
                        .position(x: item.frame.midX, y: item.frame.midY)
                }
                ForEach(placement.dividers) { item in
                    TerminalDivider(item: item, layoutOrigin: geometry.frame(in: .global).origin)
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
        tab.layout.place(in: CGRect(origin: .zero, size: size), into: &placement)
        return placement
    }
}

private struct TerminalSplitPane: View {
    let session: TerminalSession
    let active: Bool
    let grouped: Bool
    let workspace: Workspace
    @State private var showStatus = false

    var body: some View {
        VStack(spacing: 0) {
            if grouped { header }
            TerminalPane(terminal: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .task {
                    await Task.yield()
                    if !Task.isCancelled { session.focus() }
                }
        }
        .overlay {
            if grouped && active {
                Rectangle().strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Button { workspace.selectTerminal(session) } label: {
                HStack(spacing: 5) {
                    Image(systemName: active ? "circle.inset.filled" : "circle")
                        .font(.system(size: 10))
                        .foregroundStyle(active ? Color.accentColor : .secondary)
                    Text(session.title)
                        .font(.system(size: 12, weight: active ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel(active ? "\(session.title)，活动分屏" : "聚焦 \(session.title)")
            .accessibilityIdentifier("focus-pane-\(session.host)-\(session.number)")
            .accessibilityAddTraits(active ? [.isSelected] : [])
            .help("\(session.address) · \(session.status)")
            if session.files.transferring {
                Image(systemName: "arrow.up.arrow.down").font(.caption2)
                    .accessibilityLabel("正在传输文件")
            }
            if session.isOpening {
                ProgressView().controlSize(.mini)
            } else if session.isClosed || session.error != nil {
                Button("终端状态", systemImage: session.error == nil ? "bolt.slash" : "exclamationmark.triangle") {
                    showStatus = true
                }
                .foregroundStyle(session.error == nil ? Color.secondary : .orange)
                .help(session.error ?? session.status)
                .accessibilityIdentifier("status-pane-\(session.host)-\(session.number)")
                .popover(isPresented: $showStatus) { status }
            } else if session.hasNewOutput {
                Circle().fill(.blue).frame(width: 5, height: 5).accessibilityLabel("有新输出")
            }
            Button { workspace.requestClosePane(session) } label: {
                Image(systemName: "xmark").frame(width: 18, height: 22).contentShape(Rectangle())
            }
                .accessibilityLabel("关闭分屏 \(session.title)")
                .accessibilityIdentifier("close-pane-\(session.host)-\(session.number)")
                .help("关闭分屏")
        }
        .font(.system(size: 11))
        .buttonStyle(.plain).labelStyle(.iconOnly)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(active ? Color.accentColor.opacity(0.14) : Color(NSColor.windowBackgroundColor))
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(session.title).font(.headline)
            Text(session.error ?? "SSH 连接已结束，仍可查看输出。")
                .textSelection(.enabled)
            if !session.isClosed {
                Text("请核对远端输入行。如需清除残留输入，可按 Control-C。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if workspace.hosts.contains(where: session.matches) {
                Button("重新连接") {
                    showStatus = false
                    workspace.openTerminal(for: session.host, reopening: session)
                }
                .disabled(!workspace.available)
                .accessibilityIdentifier("reopen-pane-\(session.host)-\(session.number)")
            }
        }
        .padding(14).frame(width: 290, alignment: .leading)
    }
}

private struct TerminalDivider: View {
    let item: TerminalPlacement.Divider
    let layoutOrigin: CGPoint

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
            .help("拖动调整分屏大小")
            .accessibilityElement()
            .accessibilityLabel(horizontal ? "左右分屏分隔线" : "上下分屏分隔线")
            .accessibilityIdentifier("terminal-divider-\(item.split.direction.rawValue)")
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
