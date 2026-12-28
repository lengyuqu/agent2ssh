import SwiftUI

/// Bottom status and feedback. Focus keeps actionable notices and moves
/// the ordinary target status to the top strip.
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

    private var approvalContext: ApprovalFeedbackContext {
        workspace.approvalFeedbackContext(page: page.rawValue,
                                          activity: page == .activity ? workspace.activitySection : nil)
    }

    private var transfers: [(TerminalSession, TransferTask)] {
        workspace.tabs.sessions.compactMap { session in
            session.files.task.map { (session, $0) }
        }
    }
    private var transferring: Int { transfers.filter { $0.1.isRunning }.count }

    private var focused: Bool { layout.mode == .focus }
    private var feedback: ApprovalDecisionFeedback.Entry? {
        workspace.approvalFeedback.visible(in: approvalContext)
    }
    private var failure: String? { workspace.actionError ?? workspace.refreshError }
    private var notice: String? { workspace.navigationBlock ?? (focused ? nil : workspace.actionNotice) }
    private var serviceNeedsAttention: Bool {
        (workspace.available && !workspace.eventStreamOnline) || workspace.systemConnectionNeedsCheck
    }
    private var showsRecovery: Bool { workspace.recovery.latest != nil || workspace.recovery.runs.pending }

    var body: some View {
        footer
            .onChange(of: approvalContext, initial: true) { _, context in
                workspace.approvalFeedback.updateContext(context)
            }
            .onDisappear { workspace.approvalFeedback.leaveContext(approvalContext) }
    }

    @ViewBuilder private var footer: some View {
        if !focused || feedback != nil || failure != nil || notice != nil || transferring > 0 || serviceNeedsAttention {
            VStack(alignment: .leading, spacing: 3) {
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
                        .accessibilityIdentifier("action-error")
                } else if let notice {
                    Text(notice).lineLimit(1).accessibilityIdentifier("action-notice")
                }
                if focused {
                    if transferring > 0 || serviceNeedsAttention {
                        HStack(spacing: 10) {
                            if let (session, task) = transfers.first(where: { $0.1.isRunning }) {
                                transferCount(session, task)
                            }
                            if serviceNeedsAttention { service }
                        }
                    }
                } else {
                    fullStatus
                }
            }
            .font(.system(size: 11))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, focused ? 3 : 6)
            .padding(.horizontal, 10)
            .background(NativeAppColors.chrome)
            .overlay(alignment: .top) { Divider() }
            // Keep the strip and its children individually addressable in AX.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("foot-chrome")
        }
    }

    private var fullStatus: some View {
        HStack(spacing: 10) {
            target
            Spacer(minLength: 5)
            if let (session, task) = transfers.first { transferCount(session, task) }
            service
            if showsRecovery {
                Button {
                    workspace.settingsSection = .diagnostics
                    openSettings()
                } label: {
                    Label(L("恢复诊断"), systemImage: "exclamationmark.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
                .help(workspace.recovery.runs.pending ? L("上次运行异常中断")
                      : workspace.recovery.latest?.kind.title ?? L("恢复诊断"))
                .accessibilityIdentifier("open-recovery-diagnostics")
            }
            if let gate = workspace.gate {
                Label(gate.paused ? L("执行已暂停") : L("允许执行"),
                      systemImage: gate.paused ? "pause.fill" : "play.fill")
                    .foregroundStyle(gate.paused ? .orange : .secondary)
                    .help([gate.updatedBy, gate.reason].compactMap { $0 }.joined(separator: " · "))
                    .accessibilityIdentifier("gate-status")
            }
        }
    }

    @ViewBuilder private var target: some View {
        if let session = workspace.terminal {
            // The title and status are separate elements, not children of the
            // button's label: a SwiftUI button flattens its label into one
            // accessibility element, which is how `terminal-host` disappeared
            // even while the identifier was still on the `Text`. The whole row
            // stays clickable through the shared tap gesture.
            HStack(spacing: 5) {
                Image(systemName: "terminal").font(.system(size: 10))
                    .accessibilityHidden(true)
                // Restored pre-refactor identifier: external scripts and
                // screen-reader assertions look for exactly this id.
                Text(session.title).fontWeight(.semibold)
                    .accessibilityIdentifier("terminal-host")
                Text(session.address).monospaced().truncationMode(.middle)
                    .accessibilityIdentifier("terminal-address")
                Text(session.status).foregroundStyle(.secondary)
                    .accessibilityIdentifier("terminal-status")
                // The return affordance is its own element instead of an id on
                // the row: an id on a container is inherited by every child,
                // which is what replaced `terminal-host` with copies of
                // `return-terminal`.
                Button(action: openTerminal) {
                    Image(systemName: "arrow.up.left")
                        .font(.system(size: 9))
                        .frame(width: 14, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L("返回终端"))
                .accessibilityLabel(L("返回终端"))
                .accessibilityIdentifier("return-terminal")
            }
            .lineLimit(1)
            .contentShape(Rectangle())
            .onTapGesture(perform: openTerminal)
            .help(([session.address, session.status, session.terminalId, session.fingerprintSha256].compactMap { $0 })
                .joined(separator: " · "))
            if session.recordingId != nil && !session.isClosed {
                Label(L("录制中"), systemImage: "record.circle").foregroundStyle(.red)
            }
        } else {
            Text(workspace.available ? L("没有活动终端") : workspace.status)
                .foregroundStyle(.secondary).lineLimit(1)
        }
    }

    /// The active transfer names its original target and returns to it. With
    /// several running, the count leads and the menu lists each one.
    private func transferCount(_ session: TerminalSession, _ task: TransferTask) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.up.arrow.down").font(.system(size: 9))
            if transfers.count > 1 {
                Menu {
                    ForEach(transfers, id: \.1.id) { item, itemTask in
                        Button {
                            locate(item)
                        } label: {
                            Label("\(itemTask.summary) · \(item.title)", systemImage: "arrow.turn.down.right")
                        }
                    }
                } label: {
                    Text(L("\(transferring) 个传输")).font(.system(size: 10.5))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            } else {
                Button { locate(session) } label: {
                    Text(task.summary).font(.system(size: 10.5)).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(L("\(task.summary)\n目标 \(task.destinationPath)"))
            }
        }
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("foot-transfers")
    }

    private var service: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(workspace.available && workspace.eventStreamOnline ? Color.green : .orange)
                .frame(width: 6, height: 6)
            Text(workspace.available ? L("本地服务已连接") : workspace.status)
                .lineLimit(1).help(workspace.status)
                .accessibilityIdentifier("daemon-status")
            if !workspace.eventStreamOnline {
                Label(L("事件离线"), systemImage: "wifi.slash")
                    .foregroundStyle(.orange)
                    .help(workspace.eventError ?? L("事件订阅正在重连"))
                    .accessibilityIdentifier("events-status")
            }
            if let recovery = workspace.systemConnectionRecoveryTitle {
                Text(recovery)
                    .lineLimit(1)
                    .foregroundStyle(workspace.systemConnectionNeedsCheck ? Color.orange : .secondary)
                    .help(workspace.refreshError ?? recovery)
                    .accessibilityIdentifier("system-connection-recovery")
            }
            if !workspace.eventStreamOnline || workspace.systemConnectionNeedsCheck {
                Button(L("刷新"), action: retry)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("refresh")
            }
        }
        .help(workspace.status + (workspace.syncedAt.map { L(" · 同步于 \($0.formatted(date: .omitted, time: .standard))") } ?? ""))
    }
}
