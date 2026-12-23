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

/// The always-present top strip. With `nav` open it is the full navigation row;
/// with `nav` folded it shrinks to the minimal resident bar that still carries
/// the mode entry, the approval count and the real input target, so no region
/// ever becomes unreachable by folding another.
struct TopChrome: View {
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    @Binding var page: ConsolePage
    @Binding var paletteOpen: Bool
    let toggleSidebar: () -> Void
    let toggleApprovals: () -> Void
    let leaveFocus: () -> Void
    @State private var gatePopoverOpen = false

    private var mode: LayoutMode { layout.mode }
    private var density: LayoutDensity { mode.density }

    var body: some View {
        HStack(spacing: 10) {
            // Space for the system window buttons, which float over the strip.
            Color.clear.frame(width: 70)
            Button(action: toggleSidebar) {
                Image(systemName: "sidebar.left").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(layout.shown(.side) ? L("收起主机侧栏  ⌥⌘S") : L("显示主机侧栏  ⌥⌘S"))
            .accessibilityLabel(layout.shown(.side) ? L("收起主机侧栏") : L("显示主机侧栏"))
            .accessibilityIdentifier("toggle-hosts")

            if layout.shown(.nav) {
                Text("Agent2SSH")
                    .font(.system(size: density == .compact ? 13 : 14, weight: .semibold))
                    .lineLimit(1)
                pages
            } else {
                residentTarget
            }

            Spacer(minLength: 6)
            if workspace.gate?.paused == true { pausedBadge }
            // The full posture is a standing risk, so its badge lives in the same
            // strip as the paused-gate badge: this row is mounted in every layout
            // mode and every fold state, which is the only way "you are in full"
            // can be true of a window whose sidebar and footer are both folded.
            if workspace.approvalMode.showsFullWarning { fullModeBadge }
            approvalsButton
            modeButton
            if mode == .focus { exitFocusButton }
            // The navigation row carries its own fold entry, at the end of the
            // row next to settings, so folding it never depends on the layout
            // palette. Folded, the same strip keeps `residentTarget` and this
            // button, so the row can always be restored from itself.
            if layout.shown(.nav) { settingsButton }
            RegionFoldButton(region: .nav, shown: layout.shown(.nav)) {
                layout.set(.nav, shown: !layout.shown(.nav))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: stripHeight)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        // Declared as a container so the strip's own id stays on the group:
        // applied to a plain stack, the identifier propagates to every child and
        // overwrites theirs, which is how `fold-nav` and the page buttons lost
        // their ids in the live accessibility tree.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("top-chrome")
    }

    private var stripHeight: CGFloat {
        switch mode {
        case .standard: 46
        case .compact: 38
        case .focus: 34
        }
    }

    private var pages: some View {
        HStack(spacing: 2) {
            ForEach(ConsolePage.allCases) { destination in
                let active = page == destination
                Button {
                    page = destination
                    if destination == .terminal { workspace.terminal?.focus() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: destination.icon)
                            .font(.system(size: 12, weight: .medium))
                        if density != .compact {
                            Text(destination.title).font(.system(size: 13))
                        }
                        if destination == .credentials, credentialsWaiting > 0 {
                            Text(credentialsWaiting, format: .number)
                                .font(.caption2.monospacedDigit())
                        }
                    }
                    .padding(.horizontal, density == .compact ? 8 : 10)
                    .frame(height: density == .compact ? 26 : 28)
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .background(active ? Color.primary.opacity(0.09) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(destination.title)
                .accessibilityLabel(destination.title)
                .accessibilityAddTraits(active ? [.isSelected] : [])
                .accessibilityIdentifier("page-\(destination.id)")
            }
        }
        .fixedSize()
    }

    /// The minimal resident bar: the actual input target plus the folding
    /// entry, so a collapsed navigation never hides where keys will land.
    @ViewBuilder private var residentTarget: some View {
        if let session = workspace.terminal {
            Button {
                page = .terminal
                workspace.selectTerminal(session)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "terminal").font(.system(size: 11))
                    Text(session.title).font(.system(size: 12, weight: .semibold))
                    if density != .compact {
                        Text(session.address).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary).truncationMode(.middle)
                    }
                }
                .lineLimit(1)
            }
            .buttonStyle(.plain)
            .help("\(session.address) · \(session.status)")
            .accessibilityIdentifier("resident-target")
        } else {
            Text(L("没有活动终端")).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    /// Shown only while execution is paused. Opens the shared confirmation
    /// popover so a single click never resumes execution without confirmation.
    private var pausedBadge: some View {
        Button {
            gatePopoverOpen.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "pause.fill").font(.system(size: 10))
                if density != .compact {
                    Text(L("执行已暂停 · 恢复")).font(.system(size: 11))
                }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(!workspace.available || workspace.gateChanging)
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
                if density != .compact {
                    Text(L("审批：完全放行")).font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(Color.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5)
                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1))
        }
        .buttonStyle(.plain)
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
            .frame(height: 24)
        }
        .buttonStyle(.plain)
        .help(count > 0 ? L("\(count) 个待审批请求  ⌥⌘A") : L("审批请求与最近处理记录  ⌥⌘A"))
        .accessibilityLabel(count > 0 ? L("审批，\(count) 个待处理") : L("审批"))
        .accessibilityIdentifier("toggle-approvals")
    }

    private var modeButton: some View {
        Button { paletteOpen.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.3.group").font(.system(size: 11))
                if density != .compact {
                    Text(mode.title).font(.system(size: 12))
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .help(L("布局与工具栏  ⌥⌘L"))
        .accessibilityLabel(L("布局与工具栏，当前\(mode.title)"))
        .accessibilityIdentifier("layout-button")
        .popover(isPresented: $paletteOpen, arrowEdge: .bottom) {
            LayoutPalette(layout: layout)
        }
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
        .help(L("回到进入专注前的布局  ⌥⌘3"))
        .accessibilityIdentifier("exit-focus")
    }

    private var settingsButton: some View {
        SettingsLink {
            Image(systemName: "gearshape").font(.system(size: 12))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(L("打开设置  ⌘,"))
        .accessibilityLabel(L("设置"))
        .accessibilityIdentifier("open-settings")
    }

    private var credentialsWaiting: Int {
        workspace.credentials.pending.filter { workspace.credentials.answerStates[$0.nonce] == nil }.count
    }
}
