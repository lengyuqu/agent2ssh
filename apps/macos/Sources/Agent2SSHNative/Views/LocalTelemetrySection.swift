import SwiftUI

struct LocalTelemetrySection: View {
    let model: LocalTelemetry
    @State private var confirmingClear = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 7) {
                Label(L("本机统计"), systemImage: "chart.bar").font(.callout.weight(.medium))
                Toggle(L("在本机记录应用与故障统计"), isOn: Binding(
                    get: { model.enabled },
                    set: { value in Task { await model.toggle(value) } }
                ))
                .disabled(model.busy)
                .accessibilityIdentifier("diag-telemetry-toggle")
                Text(L("默认关闭。启用后仅在此配置记录启动、退出和故障类别。统计最多保留 2 MiB，不会自动外传。关闭后停止新增，可另行清空已有记录。"))
                    .foregroundStyle(.secondary)
                Text(L("旧版程序继续使用原有开关。"))
                    .foregroundStyle(.secondary)
                if let summary = model.summary {
                    Text(L("已用 \(P3Bytes.human(Int64(summary.bytes)))"))
                        .accessibilityIdentifier("diag-telemetry-size")
                    ForEach(summary.counts) { row in
                        Text(L("\(row.kind.title) · \(row.count)"))
                    }
                    if summary.unrecognized > 0 {
                        Text(L("已忽略 \(summary.unrecognized) 条无法识别的统计记录。"))
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button(L("刷新"), action: { Task { await model.refresh() } })
                        .disabled(model.busy)
                        .accessibilityIdentifier("diag-telemetry-refresh")
                    Button(L("清空本机统计…"), role: .destructive) { confirmingClear = true }
                        .disabled(model.busy)
                        .accessibilityIdentifier("diag-telemetry-clear")
                    if model.busy { ProgressView().controlSize(.mini) }
                }
                if let error = model.error {
                    Text(error).foregroundStyle(.orange)
                        .accessibilityIdentifier("diag-telemetry-error")
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await model.refresh() }
        .confirmationDialog(L("清空本机统计？"), isPresented: $confirmingClear) {
            Button(L("清空本机统计"), role: .destructive) { Task { await model.clear() } }
                .accessibilityIdentifier("diag-telemetry-clear-confirm")
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("将清空此配置的历史统计。当前记录开关继续生效。"))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diag-telemetry")
    }
}
