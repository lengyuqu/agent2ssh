import SwiftUI

struct RemoteSyncToolsView: View {
    let workspace: Workspace
    let doctor: Bool

    var body: some View {
        if let target = workspace.registeredSyncToolsTarget {
            if doctor {
                RegisteredServiceDoctorView(workspace: workspace, target: target)
                    .id(target)
            } else {
                SshSyncSectionView(store: workspace.configSync, registeredTarget: target)
                    .task(id: target) { await workspace.configSync.loadSshSyncDiff() }
                    .modifier(ConfigSyncConfirmationView(workspace: workspace))
            }
        } else {
            Text(L("当前登记服务不提供这项设置。"))
                .foregroundStyle(.secondary)
                .padding(14)
                .accessibilityIdentifier("remote-sync-tools-unavailable")
        }
    }
}

private struct RegisteredServiceDoctorView: View {
    let workspace: Workspace
    let target: RegisteredSyncToolsTarget
    @State private var refresh = UUID()
    @State private var loading = false
    @State private var failure: String?
    @State private var report: RegisteredServiceDoctorReport?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("登记服务 Doctor 读取所选服务进程的状态。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button { refresh = UUID() } label: {
                        Label(L("重新运行 Doctor"), systemImage: "arrow.clockwise")
                    }
                    .disabled(loading)
                    .accessibilityIdentifier("registered-doctor-refresh")
                }
                if loading {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityIdentifier("registered-doctor-loading")
                }
                if let failure {
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("registered-doctor-error")
                }
                if let report {
                    Text(L("服务版本：\(report.version)"))
                        .accessibilityIdentifier("registered-doctor-version")
                    Text(L("已运行 \(report.uptimeSecs) 秒"))
                        .accessibilityIdentifier("registered-doctor-uptime")
                    Text(L("体检结果：\(report.overallStatus.label)"))
                        .font(.callout.weight(.medium))
                        .accessibilityIdentifier("registered-doctor-status")
                    ForEach(report.checks) { check in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L("\(check.id.label)：\(check.status.label)"))
                                .font(.callout.weight(.medium))
                            Text(check.detail.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("registered-doctor-check-\(check.id.rawValue)")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .accessibilityIdentifier("registered-doctor-report")
        .task(id: refresh) { await loadReport() }
    }

    private func loadReport() async {
        loading = true
        failure = nil
        report = nil
        defer { loading = false }
        do {
            let current = try await workspace.registeredServiceDoctor(target: target)
            guard !Task.isCancelled, target == workspace.registeredSyncToolsTarget else { return }
            report = current
        } catch {
            guard !Task.isCancelled, target == workspace.registeredSyncToolsTarget else { return }
            let status = (error as? DaemonError)?.status
            switch status {
            case 401, 403: failure = L("当前登记没有运行 Doctor 的权限。")
            case 404: failure = L("当前登记服务不提供 Doctor。")
            default: failure = L("无法读取登记服务 Doctor 结果。")
            }
        }
    }
}
