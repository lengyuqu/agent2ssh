import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NativeFaultDiagnosticsSection: View {
    let recovery: NativeRecovery
    @State private var result: String?
    @State private var exporting = false

    var body: some View {
        if recovery.faultSummary.hasEvidence || recovery.runs.storageError != nil {
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    Label(L("运行中断与崩溃证据"), systemImage: "exclamationmark.circle")
                        .font(.callout.weight(.medium))
                    if let run = recovery.runs.interruption {
                        Text(L("上次运行未留下正常退出记录。"))
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("diag-run-interruption")
                        Text(L("上次启动于 \(run.run.startedAt.formatted(date: .abbreviated, time: .standard))"))
                        if let evidence = run.evidence {
                            Text(L("匹配到 macOS 崩溃报告 · \(evidence.reportedAt.formatted(date: .abbreviated, time: .standard))"))
                                .accessibilityIdentifier("diag-run-crash-evidence")
                            if let type = evidence.exception { Text(type).textSelection(.enabled) }
                            if let signal = evidence.signal { Text(signal).textSelection(.enabled) }
                        } else {
                            Text(L("尚未找到与上次进程匹配的 macOS 崩溃报告。"))
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("diag-run-no-crash-evidence")
                        }
                    }
                    if let failed = recovery.runs.storageError {
                        Text(failed).foregroundStyle(.orange)
                    }
                    HStack {
                        if let run = recovery.runs.interruption, run.evidence == nil {
                            Button(L("重新检查崩溃证据")) { Task { await recovery.runs.refreshCrashEvidence() } }
                                .disabled(recovery.runs.checking)
                                .accessibilityIdentifier("diag-run-refresh-evidence")
                        }
                        if recovery.faultSummary.hasEvidence {
                            Button(L("导出脱敏故障摘要…"), action: export)
                                .disabled(exporting)
                                .accessibilityIdentifier("diag-run-export")
                        }
                        if recovery.runs.pending {
                            Button(L("已查看中断提示")) { recovery.runs.acknowledge() }
                                .accessibilityIdentifier("diag-run-acknowledge")
                        }
                    }
                    if let result {
                        Text(result).accessibilityIdentifier("diag-run-export-result")
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("diag-run-report")
        }
    }

    private func export() {
        let report = recovery.faultSummary
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "agent2ssh-fault.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                _ = try await Task.detached(priority: .utility) {
                    try report.write(to: url)
                }.value
                result = L("已保存脱敏故障摘要。")
            } catch {
                result = L("无法保存故障摘要，请重新选择保存位置。")
            }
        }
    }
}
