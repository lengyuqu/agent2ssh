import SwiftUI

struct HealthCollectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let service: ServiceMonitorService
    let load: () async throws -> HealthCollectionOptions
    let submit: (HealthCollectionPlan) -> Void
    @State private var options: HealthCollectionOptions?
    @State private var issue: HealthCollectionIssue?
    @State private var selected: Set<String> = []
    @State private var timeout = "10"
    @State private var review: HealthCollectionPlan?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(review == nil ? L("采集 SSH 健康快照") : L("确认 SSH 健康采集"))
                .font(.title2.weight(.semibold))
            LabeledContent(L("目标服务"), value: service.label)
            if let issue {
                Text(issue.label).foregroundStyle(.orange)
                    .accessibilityIdentifier("monitor-collect-options-error")
            } else if let review {
                confirmation(review)
            } else if let options {
                selection(options)
            } else {
                ProgressView(L("正在读取 SSH 目标…"))
            }
            HStack {
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("monitor-collect-cancel")
                Spacer()
                if let review {
                    Button(L("返回")) { self.review = nil }
                    Button(L("确认采集")) {
                        submit(review)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("monitor-collect-confirm")
                } else if let options {
                    let plan = Int(timeout).flatMap { try? options.plan(hosts: selected, timeout: $0) }
                    Button(L("核对采集目标")) { review = plan }
                        .keyboardShortcut(.defaultAction)
                        .disabled(plan == nil)
                        .accessibilityIdentifier("monitor-collect-review")
                }
            }
        }
        .padding(20)
        .frame(width: 500)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("monitor-collect-sheet")
        .task {
            do { options = try await load() }
            catch { if !Task.isCancelled { issue = .init(error) } }
        }
    }

    @ViewBuilder private func selection(_ options: HealthCollectionOptions) -> some View {
        if options.targets.isEmpty {
            Text(L("此服务没有可采集的 SSH 主机。")).foregroundStyle(.secondary)
        } else {
            Toggle(L("全选主机"), isOn: Binding(
                get: { selected.count == options.targets.count },
                set: { enabled in selected = enabled ? Set(options.targets.map(\.id)) : [] }
            ))
            .accessibilityIdentifier("monitor-collect-select-all")
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(options.targets) { target in
                        Toggle(target.id, isOn: Binding(
                            get: { selected.contains(target.id) },
                            set: { if $0 { selected.insert(target.id) } else { selected.remove(target.id) } }
                        ))
                        .accessibilityIdentifier("monitor-collect-host-\(target.id)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 145)
            HStack {
                Text(L("每台主机超时（秒）"))
                TextField(L("每台主机超时（秒）"), text: $timeout)
                    .labelsHidden()
                    .frame(width: 80)
                    .accessibilityIdentifier("monitor-collect-timeout")
                Text("1–120").foregroundStyle(.secondary)
            }
        }
    }

    private func confirmation(_ plan: HealthCollectionPlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let count = plan.targets.count
            let seconds = plan.timeout
            Text(L("将连接 \(count) 台 SSH 主机。每台主机的超时为 \(seconds) 秒。"))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(plan.targets) { target in
                        let host = target.route.host
                        LabeledContent(host.name, value: "\(host.host) : \(host.port ?? 22)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 145)
        }
    }
}
