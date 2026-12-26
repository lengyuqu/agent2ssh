import SwiftUI

struct LocalDaemonLifecycleControls: View {
    let workspace: Workspace
    private struct StaleReview: Identifiable {
        let id = UUID()
        let status: LocalDaemonStatus
    }

    @State private var service = LocalDaemonLifecycle()
    @State private var staleReview: StaleReview?
    @State private var recordBusy = false
    @State private var recordNotice: String?
    @State private var recordIssue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(L("重新发现")) {
                    Task {
                        recordNotice = nil
                        recordIssue = nil
                        await workspace.rediscoverDaemon()
                        await service.refresh()
                    }
                }
                .disabled(recordBusy || service.busy || workspace.lifecycleBusy)
                .accessibilityIdentifier("daemon-rediscover")
                Button(L("启动本地服务")) {
                    Task {
                        await workspace.startLocalDaemon()
                        await service.refresh()
                    }
                }
                .disabled(recordBusy || service.busy || workspace.lifecycleBusy || workspace.available)
                .accessibilityIdentifier("daemon-start-local")
                Button(L("停止…")) { service.prepare(.stop, workspaceInstance: workspace.instanceToken) }
                    .disabled(recordBusy || workspace.lifecycleBusy || !service.canControl)
                    .accessibilityIdentifier("daemon-stop-local")
                Button(L("重启…")) { service.prepare(.restart, workspaceInstance: workspace.instanceToken) }
                    .disabled(recordBusy || workspace.lifecycleBusy || !service.canControl)
                    .accessibilityIdentifier("daemon-restart-local")
                if recordBusy || service.busy || workspace.lifecycleBusy {
                    ProgressView().controlSize(.small)
                        .accessibilityIdentifier("daemon-lifecycle-busy")
                }
            }
            if let status = service.status {
                let pid = status.pid.map(String.init) ?? "—"
                Text(L("\(status.state.label) · PID \(pid) · \(status.configDir)"))
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("daemon-lifecycle-readback")
                if status.state == .notRunning && !workspace.available {
                    OfflineTokenRotationView().disabled(service.busy || workspace.lifecycleBusy)
                }
                if status.state == .stale, status.pid != nil {
                    Button(L("核对并清理过期记录…")) {
                        staleReview = StaleReview(status: status)
                    }
                    .disabled(recordBusy || service.busy || workspace.lifecycleBusy)
                    .accessibilityIdentifier("daemon-stale-review")
                }
            }
            if let recordIssue {
                Text(recordIssue).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("daemon-stale-status")
            } else if let recordNotice {
                Text(recordNotice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("daemon-stale-status")
            }
            if let outcome = service.outcome {
                Text(outcome.message).font(.caption)
                    .accessibilityIdentifier("daemon-lifecycle-outcome")
            }
            if let notice = workspace.lifecycleNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("daemon-lifecycle-notice")
            }
            if let error = service.error?.message ?? workspace.lifecycleError {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("daemon-lifecycle-error")
            }
            Text(L("关闭窗口或退出应用后，共享 daemon 继续运行。"))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("daemon-lifecycle-note")
        }
        .task { await service.refresh() }
        .onChange(of: workspace.instanceToken) { _, _ in
            service.cancel()
            staleReview = nil
        }
        .sheet(item: $staleReview) { review in
            let status = review.status
            VStack(alignment: .leading, spacing: 12) {
                Text(L("清理过期的本地服务记录")).font(.headline)
                Text(L("操作系统报告 PID \(status.pid.map(String.init) ?? "—") 已不存在。"))
                Text(status.configDir).font(.caption.monospaced()).textSelection(.enabled)
                if let instance = status.staleInstance {
                    Text(L("实例：\(instance)")).font(.caption.monospaced()).textSelection(.enabled)
                }
                Text(L("确认时将再次核对记录和进程状态。"))
                HStack {
                    Spacer()
                    Button(L("取消"), role: .cancel) { staleReview = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("daemon-stale-cancel")
                    Button(L("确认清理"), role: .destructive) {
                        staleReview = nil
                        clearStale(status)
                    }
                    .accessibilityIdentifier("daemon-stale-confirm")
                }
            }
            .padding(18)
            .frame(width: 430)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("daemon-stale-sheet")
            .nativeAppTheme()
        }
        .confirmationDialog(
            service.confirmation?.action.label ?? L("本地服务"),
            isPresented: Binding(get: { service.confirmation != nil },
                                 set: { if !$0 { service.cancel() } }),
            titleVisibility: .visible, presenting: service.confirmation
        ) { plan in
            Button(plan.action.label, role: .destructive) {
                guard let submission = service.submit(plan.id, workspaceInstance: workspace.instanceToken) else { return }
                Task {
                    if let receipt = await submission.value {
                        await workspace.reconcileLocalDaemonLifecycle(previousPID: plan.binding.pid, receipt: receipt)
                    }
                }
            }
            .accessibilityIdentifier("daemon-lifecycle-confirm")
            Button(L("取消"), role: .cancel) { service.cancel() }
                .accessibilityIdentifier("daemon-lifecycle-cancel")
        } message: { plan in
            let target = plan.binding
            Text(L("本地进程 PID \(target.pid) · \(target.address)\n配置目录：\(target.configDir)\n实例：\(target.instanceId)\n\n此操作会中断终端、保持连接、转发与运行中的任务，并影响待审批请求。"))
        }
    }

    private func clearStale(_ status: LocalDaemonStatus) {
        guard !recordBusy, !service.busy, !workspace.lifecycleBusy, service.status == status else { return }
        recordBusy = true
        recordIssue = nil
        recordNotice = nil
        Task {
            defer { recordBusy = false }
            do {
                guard let helper = DaemonManagementCLI.bundled() else {
                    throw OfflineMaintenanceCLI.Issue.missingHelper
                }
                try await OfflineMaintenanceCLI(helper: helper).clearStale(status)
                recordNotice = L("已清理核对过的过期服务记录。")
            } catch let issue as DaemonManagementIssue {
                recordIssue = issue.message
            } catch {
                recordIssue = error.localizedDescription
            }
            await service.refresh()
        }
    }

}
