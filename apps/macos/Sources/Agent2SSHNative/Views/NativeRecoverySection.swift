import AppKit
import SwiftUI

struct NativeRecoverySection: View {
    let workspace: Workspace
    @State private var retrying = false
    @State private var copied = false

    var body: some View {
        if let incident = workspace.recovery.latest {
            GroupBox {
                VStack(alignment: .leading, spacing: 7) {
                    Label(incident.kind.title, systemImage: "exclamationmark.triangle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                    if workspace.recovery.previous[incident.kind] != nil {
                        Text(L("上次启动留下了这条恢复提示。请核对服务和相关操作的当前状态。"))
                            .accessibilityIdentifier("diag-recovery-previous")
                    }
                    Text(incident.kind.guidance)
                    Text(incident.date.formatted(date: .abbreviated, time: .standard))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(incident.kind.retryTitle) {
                            guard !retrying else { return }
                            retrying = true
                            Task {
                                await workspace.retryNativeRecovery(incident.kind)
                                retrying = false
                            }
                        }
                        .disabled(workspace.lifecycleBusy || retrying)
                        .accessibilityIdentifier("diag-recovery-retry")
                        Button(L("复制脱敏诊断")) {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            copied = pasteboard.setString(incident.summary(), forType: .string)
                        }
                        .accessibilityIdentifier("diag-recovery-copy")
                        Button(L("关闭恢复提示")) { workspace.recovery.dismiss(incident) }
                            .accessibilityIdentifier("diag-recovery-dismiss")
                    }
                    if copied {
                        Text(L("已复制脱敏恢复诊断。"))
                            .foregroundStyle(.secondary)
                    }
                    if workspace.recovery.storageUnavailable {
                        Text(L("本次无法保存恢复提示。"))
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("diag-recovery")
            .onChange(of: incident) { _, _ in copied = false }
        }
    }
}
