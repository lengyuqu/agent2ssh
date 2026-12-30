import SwiftUI

/// The footer takes status from the active pane and keeps transfer navigation
/// tied to the session that started the work.
struct FootChrome: View {
    @Environment(\.openSettings) private var openSettings
    let workspace: Workspace
    @Bindable var layout: LayoutPreferences
    let retry: () -> Void
    let openTerminal: () -> Void
    /// Jumps to the pane that started a transfer. Bound to the pane object, so
    /// a same-named new session can never be mistaken for the original.
    let locate: (TerminalSession) -> Void
    let page: ConsolePage
    let revealApprovals: () -> Void
    var showLayout: () -> Void = {}
    var showTasks: () -> Void = {}

    private var approvalContext: ApprovalFeedbackContext {
        workspace.approvalFeedbackContext(page: page.rawValue,
                                          activity: page == .activity ? workspace.activitySection : nil)
    }

    private var focused: Bool { layout.mode == .focus }
    private var feedback: ApprovalDecisionFeedback.Entry? {
        workspace.remoteServiceName == nil ? workspace.approvalFeedback.visible(in: approvalContext) : nil
    }
    private var failure: String? { workspace.actionError ?? workspace.refreshError }
    private var notice: String? { workspace.navigationBlock ?? (focused ? nil : workspace.actionNotice) }
    private var showsRecovery: Bool { workspace.recovery.latest != nil || workspace.recovery.runs.pending }

    var body: some View {
        if workspace.remoteServiceName != nil {
            // The registered approval panel owns its feedback context.
            footer
        } else {
            localFooter
        }
    }

    private var localFooter: some View {
        footer
            .onChange(of: approvalContext, initial: true) { _, context in
                workspace.approvalFeedback.updateContext(context)
            }
            .onDisappear { workspace.approvalFeedback.leaveContext(approvalContext) }
    }

    private var footer: some View {
        let transfers = FooterTransfer.ordered(in: workspace.tabs)
        let pending = workspace.reviewPendingCount
        return VStack(alignment: .leading, spacing: 3) {
            if let entry = feedback {
                ApprovalDecisionBanner(entry: entry) {
                    revealApprovals()
                    if entry.outcome == .accepted { workspace.locateApprovalFeedback(entry) }
                }
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .help(failure)
                    .textSelection(.enabled)
                    .accessibilityIdentifier(workspace.remoteServiceName == nil ? "action-error" : "remote-workflow-action-notice")
            } else if let notice {
                Text(notice)
                    .lineLimit(1)
                    .help(notice)
                    .accessibilityIdentifier(workspace.remoteServiceName == nil ? "action-notice" : "remote-workflow-action-notice")
            }
            ViewThatFits(in: .horizontal) {
                if layout.mode == .standard { status(compact: false, transfers: transfers, pending: pending) }
                status(compact: true, transfers: transfers, pending: pending)
            }
        }
        .font(.system(size: 11))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, focused ? 3 : 6)
        .padding(.horizontal, 10)
        .background(NativeAppColors.chrome)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("foot-chrome")
    }

    private func status(compact: Bool, transfers: [FooterTransfer], pending: Int) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            target
            Spacer(minLength: 5)
            if let primary = transfers.first {
                transferControl(primary, transfers: transfers, compact: compact)
            }
            if workspace.remoteServiceName == nil || workspace.remoteOperationsSupported {
                approvalButton(pending: pending)
            }
            if workspace.remoteServiceName == nil || workspace.hasSharedCapability("exec.tasks") {
                chromeButton(L("任务"), symbol: "list.bullet.rectangle", compact: compact,
                             id: "foot-tasks", action: showTasks)
            }
            service(compact: compact)
            if showsRecovery, workspace.remoteServiceName == nil {
                chromeButton(L("恢复诊断"), symbol: "exclamationmark.circle", compact: compact,
                             id: "open-recovery-diagnostics") {
                    workspace.settingsSection = .diagnostics
                    openSettings()
                }
                .foregroundStyle(.orange)
                .help(workspace.recovery.runs.pending ? L("上次运行异常中断")
                      : workspace.recovery.latest?.kind.title ?? L("恢复诊断"))
            }
            if let gate = workspace.gate {
                let title = gate.paused ? L("执行已暂停") : L("允许执行")
                Label(title, systemImage: gate.paused ? "pause.fill" : "play.fill")
                    .labelStyleForFooter(compact: compact)
                    .lineLimit(1)
                    .foregroundStyle(gate.paused ? .orange : .secondary)
                    .help(([title] + [gate.updatedBy, gate.reason].compactMap { $0 }).joined(separator: " · "))
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("gate-status")
            }
            layoutButton(compact: compact)
        }
    }

    private func approvalButton(pending: Int) -> some View {
        let title = pending > 0 ? L("审批，\(pending) 个待处理") : L("查看待审批")
        return Button(action: revealApprovals) {
            HStack(spacing: 4) {
                ChromeSymbol(name: "checkmark.shield", size: 12)
                if let badge = ChromeMetrics.displayedCount(pending) {
                    Text(verbatim: badge).fontWeight(.semibold).monospacedDigit()
                }
            }
            .padding(.horizontal, 4)
            .frame(minWidth: ChromeMetrics.footerControl, minHeight: ChromeMetrics.footerControl)
        }
        .buttonStyle(ChromeButtonStyle())
        .fixedSize()
        .foregroundStyle(pending > 0 ? Color.orange : .secondary)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier("foot-approvals")
    }

    private func layoutButton(compact: Bool) -> some View {
        let title = L("布局与工具栏，当前\(layout.mode.title)")
        return chromeButton(layout.mode.title, symbol: layout.mode.icon, compact: compact,
                            id: "layout-button", action: showLayout)
            .help(title + "  ⌥⌘L")
            .accessibilityLabel(title)
    }

    private func chromeButton(_ title: String, symbol: String, compact: Bool, id: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyleForFooter(compact: compact)
                .padding(.horizontal, 4)
                .frame(minWidth: ChromeMetrics.footerControl, minHeight: ChromeMetrics.footerControl)
        }
        .buttonStyle(ChromeButtonStyle())
        .fixedSize()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var target: some View {
        if let session = workspace.terminal {
            // The title and status are separate elements, not children of the
            // button's label: a SwiftUI button flattens its label into one
            // accessibility element, which is how `terminal-host` disappeared
            // even while the identifier was still on the `Text`. The whole row
            // stays clickable through the shared tap gesture.
            HStack(spacing: 5) {
                ChromeSymbol(name: "terminal", size: 12)
                // Restored pre-refactor identifier: external scripts and
                // screen-reader assertions look for exactly this id.
                Text(session.title).fontWeight(.semibold)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200, alignment: .leading)
                    .layoutPriority(1)
                    .accessibilityIdentifier("terminal-host")
                if !session.isLocalShell {
                    Text(session.address).monospaced().truncationMode(.middle)
                        .frame(maxWidth: 170, alignment: .leading)
                        .accessibilityIdentifier("terminal-address")
                }
                sessionStatus(session)
                // The return affordance is its own element instead of an id on
                // the row: an id on a container is inherited by every child,
                // which is what replaced `terminal-host` with copies of
                // `return-terminal`.
                Button(action: openTerminal) {
                    ChromeSymbol(name: "arrow.up.left", size: 12)
                        .frame(width: ChromeMetrics.footerControl, height: ChromeMetrics.footerControl)
                }
                .buttonStyle(ChromeButtonStyle())
                .foregroundStyle(.secondary)
                .help(L("返回终端"))
                .accessibilityLabel(L("返回终端"))
                .accessibilityIdentifier("return-terminal")
            }
            .lineLimit(1)
            .contentShape(Rectangle())
            .onTapGesture(perform: openTerminal)
            .help([session.title, session.address, session.status, session.error, session.terminalId, session.fingerprintSha256]
                .compactMap { $0 }.joined(separator: " · "))
            if session.recordingId != nil && !session.isClosed {
                Label(L("录制中"), systemImage: "record.circle")
                    .labelStyleForFooter(compact: layout.mode != .standard)
                    .foregroundStyle(.red)
                    .help(L("录制中"))
                    .accessibilityLabel(L("录制中"))
            }
        } else {
            Text(L("没有活动终端"))
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func sessionStatus(_ session: TerminalSession) -> some View {
        let hasIssue = session.error != nil || (!session.isAttached && !session.isOpening)
        return HStack(spacing: 4) {
            if hasIssue { ChromeSymbol(name: "exclamationmark.circle", size: 12) }
            Text(session.status)
                .frame(maxWidth: 120, alignment: .leading)
                .accessibilityLabel([session.status, session.error].compactMap { $0 }.joined(separator: " · "))
                .accessibilityIdentifier("terminal-status")
        }
        .foregroundStyle(hasIssue ? Color.orange : .secondary)
        .layoutPriority(hasIssue ? 1 : 0)
    }

    /// The menu's summary follows the highest priority transfer. Every row
    /// can return to its own pane, including another pane with the same name.
    private func transferControl(_ primary: FooterTransfer, transfers: [FooterTransfer],
                                 compact: Bool) -> some View {
        let running = transfers.filter { $0.task.isRunning }.count
        let detail = primary.detail
        let help = running > 1 ? L("\(running) 个在途传输") + " · " + detail : detail
        return Group {
            if transfers.count > 1 {
                Menu {
                    ForEach(transfers, id: \.task.id) { entry in
                        Button(entry.menuTitle) {
                            ModuleNavigationInput.afterMenuTracking { locateTransfer(entry) }
                        }
                        .accessibilityIdentifier("foot-transfer-" + entry.task.id.uuidString)
                    }
                } label: {
                    transferLabel(primary, running: running, compact: compact)
                        .modifier(ChromeInteraction())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            } else {
                Button {
                    locateTransfer(primary)
                } label: {
                    transferLabel(primary, running: running, compact: compact)
                }
                .buttonStyle(ChromeButtonStyle())
            }
        }
        .fixedSize()
        .foregroundStyle(primary.needsAttention ? Color.orange : .secondary)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier("foot-transfers")
    }

    private func transferLabel(_ primary: FooterTransfer, running: Int, compact: Bool) -> some View {
        HStack(spacing: 4) {
            ChromeSymbol(name: primary.symbol, size: 12)
            if running > 1, let count = ChromeMetrics.displayedCount(running) {
                if compact || running > ChromeMetrics.countLimit {
                    Text(verbatim: count).monospacedDigit()
                } else {
                    Text(L("\(running) 个在途传输")).monospacedDigit()
                }
            } else {
                if !compact {
                    Text(primary.task.fileName).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 110)
                }
                Text(primary.task.stateLabel).lineLimit(1)
                    .frame(maxWidth: compact ? 80 : 140, alignment: .leading)
            }
        }
        .padding(.horizontal, 4)
        .frame(minWidth: ChromeMetrics.footerControl, minHeight: ChromeMetrics.footerControl)
    }

    private func locateTransfer(_ entry: FooterTransfer) {
        guard workspace.isPresentedService else { return }
        guard entry.isCurrent(in: workspace.tabs) else {
            workspace.noteError(L("这条传输已不在原窗格。"))
            return
        }
        if entry.session.files.localPeer != nil {
            entry.session.files.showsLocalPeer = true
            layout.set(.files, shown: true)
        }
        locate(entry.session)
    }

    private func service(compact: Bool) -> some View {
        let title = workspace.remoteServiceName.map { alias in
            workspace.available ? L("登记服务 \(alias) 在线") : L("登记服务 \(alias) 离线")
        } ?? (workspace.available ? L("本地服务已连接") : workspace.status)
        let statusDetail = workspace.status + (workspace.syncedAt.map { L(" · 同步于 \($0.formatted(date: .omitted, time: .standard))") } ?? "")
        return HStack(spacing: 4) {
            HStack(spacing: 4) {
                ChromeSymbol(name: workspace.available ? "checkmark.circle" : "bolt.horizontal.circle", size: 12)
                    .foregroundStyle(workspace.available ? Color.green : .orange)
                if let alias = workspace.remoteServiceName, compact {
                    Text(alias).truncationMode(.middle)
                        .frame(maxWidth: 120, alignment: .leading)
                } else if !compact || !workspace.available {
                    Text(title).truncationMode(.middle)
                        .frame(maxWidth: compact ? 120 : 180, alignment: .leading)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .help(title == statusDetail ? title : title + " · " + statusDetail)
            .accessibilityLabel(title)
            .accessibilityIdentifier("daemon-status")
            if !workspace.eventStreamOnline {
                Label(L("事件离线"), systemImage: "wifi.slash")
                    .labelStyleForFooter(compact: compact)
                    .foregroundStyle(.orange)
                    .help(workspace.eventError ?? L("事件订阅正在重连"))
                    .accessibilityLabel(L("事件离线"))
                    .accessibilityIdentifier("events-status")
            }
            if let recovery = workspace.systemConnectionRecoveryTitle {
                Label(recovery, systemImage: workspace.systemConnectionNeedsCheck ? "exclamationmark.circle" : "network")
                    .lineLimit(1)
                    .frame(maxWidth: compact ? nil : 140, alignment: .leading)
                    .labelStyleForFooter(compact: compact)
                    .foregroundStyle(workspace.systemConnectionNeedsCheck ? Color.orange : .secondary)
                    .help(workspace.refreshError ?? recovery)
                    .accessibilityLabel(recovery)
                    .accessibilityIdentifier("system-connection-recovery")
            }
            if !workspace.eventStreamOnline || workspace.systemConnectionNeedsCheck {
                chromeButton(L("刷新"), symbol: "arrow.clockwise", compact: compact,
                             id: "refresh", action: retry)
            }
        }
    }
}

@MainActor
struct FooterTransfer {
    let session: TerminalSession
    let task: TransferTask

    static func ordered(in tabs: TerminalTabs) -> [Self] {
        let entries = tabs.sessions.compactMap { session in
            session.files.queueOwner.task.map { Self(session: session, task: $0) }
        }
        return entries.filter { $0.task.isRunning }
            + entries.filter(\.needsAttention)
            + entries.filter { !$0.task.isRunning && !$0.needsAttention }
    }

    func isCurrent(in tabs: TerminalTabs) -> Bool {
        tabs.containing(session) != nil && session.files.queueOwner.task?.id == task.id
    }

    var needsAttention: Bool {
        switch task.state {
        case .failed, .resumable, .restartRequired, .unconfirmed: true
        case .running, .cancelling, .cancelled, .finished: false
        }
    }

    var symbol: String {
        if needsAttention { return "exclamationmark.circle" }
        if task.skippedAll { return "forward.end.circle" }
        if task.state == .finished { return "checkmark.circle" }
        if task.state == .cancelled { return "xmark.circle" }
        return task.direction == .local ? "square.and.arrow.up" : "square.and.arrow.down"
    }

    var menuTitle: String {
        [session.title, task.summary, task.stateLabel].joined(separator: " · ")
    }

    var detail: String {
        let reason = task.batchFailure ?? task.files.first { $0.reason != nil }?.reason
        return [menuTitle, L("目标") + " " + task.destinationPath, reason]
            .compactMap { $0 }.joined(separator: "\n")
    }
}

private extension View {
    func labelStyleForFooter(compact: Bool) -> some View {
        labelStyle(FooterLabelStyle(compact: compact))
    }
}

private struct FooterLabelStyle: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
                .font(.system(size: 12, weight: .medium))
                .frame(width: 14)
                .accessibilityHidden(true)
            if !compact { configuration.title }
        }
    }
}
