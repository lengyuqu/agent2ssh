import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsBundleSection: View {
    let workspace: Workspace
    let appVersion: String
    let appBuild: String
    @State private var controller = DiagnosticBundleController()

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label(L("脱敏诊断包"), systemImage: "archivebox")
                    .font(.callout.weight(.medium))
                Text(L("包含应用和服务版本、连接状态、实例、文件元数据与日志尾部摘要。日志仅保留结构化事件字段。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(L("生成诊断包预览")) {
                        let runtime = snapshot()
                        Task { await controller.capture(runtime: runtime, directory: workspace.diagnostics.directory) }
                    }
                    .disabled(controller.capturing || controller.saving)
                    .accessibilityIdentifier("diag-bundle-generate")
                    if controller.capturing || controller.saving {
                        ProgressView().controlSize(.small).accessibilityIdentifier("diag-bundle-busy")
                    }
                }
                if let bundle = controller.preview {
                    preview(bundle)
                    HStack {
                        Button(L("保存诊断包…"), action: chooseDestination)
                            .disabled(controller.saving || controller.capturing)
                            .accessibilityIdentifier("diag-bundle-save")
                        Button(L("取消"), role: .cancel) { controller.cancel() }
                            .disabled(controller.saving)
                            .accessibilityIdentifier("diag-bundle-cancel")
                    }
                }
                if let notice = controller.notice {
                    Text(notice).font(.caption)
                        .foregroundStyle(controller.failed ? Color.orange : Color.secondary)
                        .accessibilityIdentifier("diag-bundle-result")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diag-bundle")
        .onChange(of: workspace.instanceToken) { _, _ in
            if controller.capturing { controller.cancel() }
        }
    }

    private func snapshot() -> DiagnosticBundle.Runtime {
        DiagnosticBundle.Runtime(
            appVersion: appVersion, appBuild: appBuild, os: ProcessInfo.processInfo.operatingSystemVersion,
            daemonVersion: workspace.daemonVersion, daemonPID: workspace.daemonPID,
            revision: workspace.hostRevision, loopbackPort: (try? DaemonSettings())?.baseURL.port,
            healthVerified: workspace.available, streamOnline: workspace.eventStreamOnline,
            hostCount: workspace.hostsLoaded ? workspace.hosts.count : nil,
            pendingApprovals: workspace.review.approvalTime == nil ? nil : workspace.approvals.count,
            recovery: workspace.recovery.latest,
            fault: NativeFaultSummary(interruption: workspace.recovery.runs.interruption, issue: nil))
    }

    private func preview(_ bundle: DiagnosticBundle) -> some View {
        let runtime = bundle.runtime
        let timestamp = bundle.capturedAt.formatted(date: .abbreviated, time: .standard)
        let health = runtime.healthVerified ? L("已连接") : L("离线")
        let stream = runtime.streamOnline ? L("在线") : L("离线")
        return VStack(alignment: .leading, spacing: 5) {
            Text(L("采集于 \(timestamp)"))
            Text(L("应用 \(runtime.appVersion ?? "—") · 构建 \(runtime.appBuild ?? "—") · macOS \(runtime.osVersion)"))
            Text(L("daemon \(runtime.daemonVersion ?? "—") · PID \(runtime.daemonPID.map(String.init) ?? "—") · \(health)"))
            Text(L("客户端实例 \(runtime.clientDaemonRevision?.uuidString ?? "—") · 事件流 \(stream)"))
                .textSelection(.enabled)
            if let fault = runtime.fault, fault.previousRun != nil {
                Text(fault.previousRun?.systemCrashEvidence != nil
                     ? L("附有已匹配的 macOS 崩溃证据") : L("附有上次运行中断摘要"))
                    .accessibilityIdentifier("diag-bundle-fault-summary")
            }
            if bundle.telemetry != nil {
                Text(L("附有本机统计计数"))
                    .accessibilityIdentifier("diag-bundle-telemetry")
            }
            ForEach(bundle.files) { report in
                fileRow(report)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diag-bundle-preview")
    }

    private func fileRow(_ report: DiagnosticBundle.FileReport) -> some View {
        DisclosureGroup {
            if report.file.hasTail {
                if report.truncated {
                    Text(L("日志尾部达到字节或行数上限。"))
                }
                if report.unrecognizedLines > 0 {
                    Text(L("已省略 \(report.unrecognizedLines) 条无法识别的日志行。"))
                }
                if !report.events.isEmpty {
                    ScrollView {
                        let rows = report.events.suffix(8).map(eventLine).joined(separator: "\n")
                        Text(rows).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 105)
                    .accessibilityIdentifier("diag-bundle-tail-\(report.file.rawValue)")
                }
            } else {
                Text(L("只包含文件大小和修改时间。"))
            }
        } label: {
            HStack {
                Text(report.file.rawValue).font(.system(.caption, design: .monospaced))
                Spacer()
                switch report.status {
                case .missing: Text(L("缺失")).foregroundStyle(.secondary)
                case .unavailable: Text(L("不可读取")).foregroundStyle(.orange)
                case .present:
                    if report.file.hasTail {
                        Text(L("\(report.events.count) 条结构化事件"))
                    } else if let bytes = report.bytes {
                        Text(P3Bytes.human(Int64(bytes)))
                    }
                }
            }
        }
        .accessibilityIdentifier("diag-bundle-file-\(report.file.rawValue)")
    }

    private func eventLine(_ event: DiagnosticBundle.Event) -> String {
        [event.timestamp, event.level, event.component, event.action, event.result, event.decision, event.risk]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "agent2ssh-diagnostics.json"
        panel.message = L("保存脱敏诊断包")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await controller.save(to: url) }
    }
}
