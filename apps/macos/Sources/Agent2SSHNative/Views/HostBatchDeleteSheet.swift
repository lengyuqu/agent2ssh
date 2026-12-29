import SwiftUI

/// Confirms and runs a batch host deletion.
///
/// Two states in one sheet, deliberately: the plan (what will be deleted, what
/// will be skipped and why) and the result (what each host ended up as). A
/// separate result sheet would let the plan be forgotten, and the plan is the
/// only thing that makes a partial batch comprehensible.
struct HostBatchDeleteSheet: View {
    let workspace: Workspace
    let plan: HostBatchPlan
    let revision: UUID?
    /// Called when the user leaves, so the sidebar can drop its ticks.
    let finished: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var running = false
    @State private var progress: (done: Int, total: Int)?
    @State private var report: HostBatchReport?
    @State private var message: String?
    /// A second click while running must not start a second pass.
    @State private var started = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(report == nil ? L("删除所选主机") : L("删除结果")).font(.title2.bold())
            if let report {
                resultBody(report)
            } else {
                planBody
            }
        }
        .padding(20).frame(width: 560)
        .interactiveDismissDisabled(running)
        .onAppear {
            // The confirmation opens with the destructive action unarmed: the
            // cancel button carries the default action, so Return never deletes.
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    // MARK: Plan

    private var planBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(plan.summary).font(.callout.weight(.medium))
                .accessibilityIdentifier("batch-summary")
            if !plan.hidden.isEmpty {
                Text(L("当前筛选隐藏了 \(plan.hidden.count) 台已选主机：\(plan.hidden.joined(separator: L("、")))。它们仍在本次范围内。"))
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("batch-hidden-warning")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if plan.targets.isEmpty {
                        Text(L("没有可删除的主机。")).font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(plan.targets) { target in
                        row(target.host, note: L("将删除"), tint: .red)
                    }
                    ForEach(plan.skips) { skip in
                        row(skip.host, note: L("跳过：\(skip.reason.text)"), tint: .orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            Text(L("删除按主机逐台执行，不是一次事务：中途失败或结果未知时，已经删除的主机不会恢复。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            sessionsNote
            if let message { HostOperationMessage(text: message) }
            HStack {
                if let progress, running {
                    ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
                        .frame(width: 120)
                    Text(L("正在删除 \(progress.done) / \(progress.total)"))
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("batch-progress")
                }
                Spacer()
                Button(L("取消"), role: .cancel) { cancel() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("batch-cancel")
                if !running {
                    Button(L("删除 \(plan.targets.count) 台"), role: .destructive) { run() }
                        .disabled(started || plan.targets.isEmpty)
                        .accessibilityIdentifier("batch-confirm")
                }
            }
        }
    }

    private func row(_ host: Host, note: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name).fontWeight(.medium)
                if !host.address.isEmpty {
                    Text(host.address).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            Text(note).font(.caption).foregroundStyle(tint)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("\(host.name)，\(host.address)，\(note)"))
        .accessibilityIdentifier("batch-row-\(host.name)")
    }

    /// What the live terminals are doing, stated for the whole selection: the
    /// batch does not close terminals or cancel transfers, so saying which ones
    /// keep running is the honest counterpart to deleting their profiles.
    @ViewBuilder private var sessionsNote: some View {
        let names = Set(plan.targets.map(\.host.name))
        let sessions = workspace.tabs.live.filter { $0.sshHost.map(names.contains) == true }
        if !sessions.isEmpty {
            let addresses = Set(sessions.map(\.address)).sorted().joined(separator: L("、"))
            Text(L("\(sessions.count) 个已打开的终端会继续连接原地址 \(addresses)；删除主机不会关闭终端，也不会取消文件传输。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("batch-sessions-note")
        }
    }

    // MARK: Result

    private func resultBody(_ report: HostBatchReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(report.summary).font(.callout.weight(.medium))
                .accessibilityIdentifier("batch-report-summary")
            ScrollView {
                Text(report.detail)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("batch-report-detail")
            }
            .frame(maxHeight: 260)
            if !report.unknown.isEmpty {
                Text(L("标为「结果待确认」的主机：删除请求的回复丢失，服务端可能已经删除。已重新读取列表核对，未自动重试；如仍不确定，请再点一次「删除」前先刷新。"))
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(L("完成")) { dismiss(); finished() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("batch-done")
            }
        }
    }

    // MARK: Actions

    private func cancel() {
        // Nothing has been sent in the plan state, so cancelling is genuinely
        // zero writes. Once running, the sheet is not dismissible.
        if !started { dismiss(); finished() }
    }

    private func run() {
        guard !started else { return }
        started = true
        running = true
        message = nil
        Task {
            let result = await workspace.deleteHosts(plan, revision: revision) { done, total in
                progress = (done, total)
            }
            progress = nil
            running = false
            report = result
            workspace.refreshHostsAfterBatch()
        }
    }
}
