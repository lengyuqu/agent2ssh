import AppKit
import SwiftUI

enum ConsolePage: String, CaseIterable, Identifiable {
    case terminal, activity, audit, credentials
    var id: String { rawValue }
    var title: String {
        switch self {
        case .terminal: L("终端")
        case .activity: L("活动")
        case .audit: L("审计")
        case .credentials: L("凭据")
        }
    }
    var icon: String {
        switch self {
        case .terminal: "terminal"
        case .activity: "list.bullet"
        case .audit: "doc.text.magnifyingglass"
        case .credentials: "lock"
        }
    }
    /// The region whose toolbar belongs to this page.
    var toolbarRegion: LayoutRegion? {
        switch self {
        case .terminal: nil
        case .activity: .activity
        case .audit: .audit
        case .credentials: .creds
        }
    }
}

/// The main window's title strip. Session tabs share the row with the window
/// controls, while approval status and the exit from Focus stay within reach.
struct TopChrome: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    @Binding var page: ConsolePage
    @Binding var paletteOpen: Bool
    let toggleSidebar: () -> Void
    let toggleApprovals: () -> Void
    let leaveFocus: () -> Void
    var openMcpOperations: () -> Void = {}
    var relatedNavigation: RelatedNavigation?
    var focusToolsOpen = false
    var toggleFocusTools: () -> Void = {}
    var terminalTabs: AnyView? = nil
    var openTasks: () -> Void = {}
    @State private var gatePopoverOpen = false

    private var mode: LayoutMode { layout.mode }
    private var showsTools: Bool { mode != .focus || focusToolsOpen }

    var body: some View {
        HStack(spacing: 8) {
            // The traffic lights float over this strip in the hidden title bar.
            Color.clear.frame(width: 70).accessibilityHidden(true)
            if showsTools {
                sidebarButton
                if let terminalTabs {
                    terminalTabs.environment(\.terminalTabBarInToolbar, true)
                } else {
                    Text(verbatim: "Agent2SSH")
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityIdentifier("window-title")
                    Spacer(minLength: 0)
                }
                relatedMenu
                filesButton
                mcpButton
            } else {
                focusTarget
                Spacer(minLength: 0)
            }
            if workspace.gate?.paused == true { pausedBadge }
            if workspace.approvalMode.showsFullWarning { fullModeBadge }
            approvalsButton
            if mode == .focus {
                focusToolsButton
                exitFocusButton
            }
        }
        .padding(.horizontal, 10)
        .frame(height: stripHeight)
        .background(NativeAppColors.chrome)
        .overlay(alignment: .bottom) { Divider() }
        .popover(isPresented: $paletteOpen, arrowEdge: .bottom) {
            LayoutPalette(layout: layout)
        }
        // Keep the strip's identifier separate from the child controls.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("top-chrome")
    }

    private var sidebarButton: some View {
        Button(action: toggleSidebar) {
            Image(systemName: "sidebar.left").frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(layout.shown(.side) ? L("收起主机侧栏  ⌥⌘S") : L("显示主机侧栏  ⌥⌘S"))
        .accessibilityLabel(layout.shown(.side) ? L("收起主机侧栏") : L("显示主机侧栏"))
        .accessibilityIdentifier("toggle-hosts")
    }

    private var focusTarget: some View {
        HStack(spacing: 6) {
            Image(systemName: page.icon)
                .accessibilityHidden(true)
            if page == .terminal, let session = workspace.terminal {
                Text(session.title)
                    .fontWeight(.semibold)
                    .truncationMode(.middle)
                    .help(session.address)
                    .accessibilityIdentifier("terminal-host")
                Text(session.status)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("terminal-status")
                if session.recordingId != nil && !session.isClosed {
                    Image(systemName: "record.circle")
                        .foregroundStyle(.red)
                        .help(L("录制中"))
                        .accessibilityLabel(L("录制中"))
                }
            } else {
                Text(page.title).fontWeight(.semibold)
                Text(workspace.available ? L("本地服务已连接") : workspace.status)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("daemon-status")
            }
        }
        .font(.system(size: 12))
        .lineLimit(1)
    }

    @ViewBuilder private var relatedMenu: some View {
        if let navigation = relatedNavigation, !navigation.modules.isEmpty {
            Menu {
                ForEach(navigation.modules) { module in
                    Button(module.title, systemImage: module.icon) {
                        ModuleNavigationInput.afterMenuTracking { navigation.open(module) }
                    }
                    .accessibilityIdentifier("\(navigation.identifier)-\(module.id)")
                }
            } label: {
                Image(systemName: "arrow.up.right.circle")
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(L("关联导航"))
            .accessibilityLabel(L("关联导航"))
            .accessibilityIdentifier(navigation.identifier)
        }
    }

    private var filesButton: some View {
        Button {
            let selected = workspace.remoteWorkflow.active ?? workspace
            selected.fileBrowser.open(selected)
        } label: {
            Image(systemName: "macwindow")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(workspace.remoteWorkflow.busy || workspace.remoteWorkflow.needsReselection)
        .help(L("打开文件管理"))
        .accessibilityLabel(L("文件管理"))
        .accessibilityIdentifier("open-independent-files")
    }

    private var mcpButton: some View {
        Button(action: openMcpOperations) {
            Image(systemName: "puzzlepiece.extension")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("浏览 MCP 操作目录"))
        .accessibilityLabel(L("浏览 MCP 操作目录"))
        .accessibilityIdentifier("mcp-operations-open")
    }

    private var focusToolsButton: some View {
        let title = focusToolsOpen ? L("收起导航与工具") : L("展开导航与工具")
        return Button(action: toggleFocusTools) {
            Image(systemName: focusToolsOpen ? "ellipsis.circle.fill" : "ellipsis.circle")
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("focus-toggle-tools")
    }

    private var stripHeight: CGFloat {
        mode == .standard ? 38 : 34
    }

    /// Shown only while execution is paused. Opens the shared confirmation
    /// popover so a single click never resumes execution without confirmation.
    private var pausedBadge: some View {
        Button {
            gatePopoverOpen.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "pause.fill").font(.system(size: 10))
                if mode == .standard { Text(L("执行已暂停 · 恢复")).font(.system(size: 11)) }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(!workspace.available || workspace.gateChanging)
        .fixedSize()
        .help(L("执行已暂停，新的受控请求会被阻止。点按恢复执行。"))
        .accessibilityLabel(L("执行已暂停，恢复执行"))
        .accessibilityIdentifier("gate-resume-quick")
        .popover(isPresented: $gatePopoverOpen, arrowEdge: .bottom) {
            GateControlPopover(workspace: workspace, paused: true, isPresented: $gatePopoverOpen)
        }
    }

    /// Standing indicator that the agent approval posture is `full`.
    ///
    /// Clicking it does **not** switch back on its own — that would be a silent
    /// mode change from a badge. It asks the panel to open, where leaving `full`
    /// is one visible, confirmable action.
    private var fullModeBadge: some View {
        Button(action: toggleApprovals) {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.shield.fill").font(.system(size: 10))
                if mode == .standard { Text(L("审批：完全放行")).font(.system(size: 11)) }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(L("审批模式为「完全放行」：审批卡片会被跳过，但已阻止的规则、执行门禁和审计仍然生效。点按打开审批侧栏可切回询问。"))
        .accessibilityLabel(L("审批模式为完全放行，点按打开审批侧栏"))
        .accessibilityIdentifier("approval-full-badge")
    }

    private var approvalsButton: some View {
        let count = workspace.approvals.count
        return Button(action: toggleApprovals) {
            HStack(spacing: 4) {
                Image(systemName: layout.shown(.review) ? "sidebar.right" : "checkmark.shield")
                    .font(.system(size: 12))
                if count > 0 {
                    Text(count, format: .number)
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.orange, in: Capsule())
                }
            }
            .frame(minWidth: 24, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(count > 0 ? L("\(count) 个待审批请求  ⌥⌘A") : L("审批请求与最近处理记录  ⌥⌘A"))
        .accessibilityLabel(count > 0 ? L("审批，\(count) 个待处理") : L("审批"))
        .accessibilityIdentifier("toggle-approvals")
    }

    private var exitFocusButton: some View {
        Button(action: leaveFocus) {
            Label(L("退出专注"), systemImage: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 12))
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(L("回到进入专注前的布局  ⌥⌘3"))
        .accessibilityIdentifier("exit-focus")
    }
}
