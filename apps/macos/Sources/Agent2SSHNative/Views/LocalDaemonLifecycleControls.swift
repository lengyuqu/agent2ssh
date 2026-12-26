import SwiftUI

struct LocalDaemonLifecycleControls: View {
    let workspace: Workspace
    @State private var service = LocalDaemonLifecycle()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(L("重新发现")) {
                    Task {
                        await workspace.rediscoverDaemon()
                        await service.refresh()
                    }
                }
                .disabled(service.busy || workspace.lifecycleBusy)
                .accessibilityIdentifier("daemon-rediscover")
                Button(L("启动本地服务")) {
                    Task {
                        await workspace.startLocalDaemon()
                        await service.refresh()
                    }
                }
                .disabled(service.busy || workspace.lifecycleBusy || workspace.available)
                .accessibilityIdentifier("daemon-start-local")
                Button(L("停止…")) { service.prepare(.stop, workspaceInstance: workspace.instanceToken) }
                    .disabled(workspace.lifecycleBusy || !service.canControl)
                    .accessibilityIdentifier("daemon-stop-local")
                Button(L("重启…")) { service.prepare(.restart, workspaceInstance: workspace.instanceToken) }
                    .disabled(workspace.lifecycleBusy || !service.canControl)
                    .accessibilityIdentifier("daemon-restart-local")
                if service.busy || workspace.lifecycleBusy {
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
                if status.state == .stale {
                    Text(L("请核对进程状态，再使用 CLI 的 daemon clear-stale 处理旧记录。"))
                        .font(.caption).foregroundStyle(.orange)
                }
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
        .onChange(of: workspace.instanceToken) { _, _ in service.cancel() }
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
}
