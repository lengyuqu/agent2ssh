import SwiftUI

struct RemoteServiceContainersView: View {
    let workspace: Workspace
    private var store: ContainerStore { workspace.containers }

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Picker(L("运行时"), selection: $store.runtimeFilter) {
                    Text(store.autoRuntimeTitle).tag("auto")
                    ForEach(store.availableRuntimes) { Text($0.displayName).tag($0.id) }
                }
                .accessibilityIdentifier("remote-service-containers-runtime")
                Toggle(L("显示已停止容器"), isOn: $store.includeStopped)
                    .accessibilityIdentifier("remote-service-containers-stopped")
                Spacer()
                Button(L("刷新"), systemImage: "arrow.clockwise") { Task { await store.refresh() } }
                    .disabled(!workspace.available || store.runtimesLoading)
                    .accessibilityIdentifier("remote-service-containers-refresh")
            }
            TextField(L("搜索容器"), text: $store.searchText)
                .accessibilityIdentifier("remote-service-containers-search")
            if store.runtimesLoading || store.containersLoading {
                ProgressView(L("正在读取容器运行时…")).controlSize(.small)
            }
            if let message = store.containersError ?? store.runtimesError ?? store.containersReason ?? store.runtimesReason {
                Text(message).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityIdentifier("remote-service-containers-status")
            }
            if !store.runtimes.isEmpty {
                Text(store.runtimes.filter(\.supported).map { "\($0.displayName) · \($0.statusTitle)" }.joined(separator: "   "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.containersLoaded && store.filteredContainers.isEmpty {
                ContentUnavailableView(L("没有匹配的容器"), systemImage: "shippingbox")
            } else {
                List(store.filteredContainers) { target in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(target.containerName)
                            Text("\(target.platform) · \(target.context) · \(target.status)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        let issue = store.captureIssue(for: target)
                        Button(L("执行命令…"), systemImage: "play.rectangle") {
                            workspace.execution.launch(target: .container(ContainerCaptureTarget(target)))
                        }
                        .disabled(!workspace.available || store.containersLoading || issue != nil)
                        .help(issue ?? L("在执行窗口运行单条命令并捕获输出。"))
                        .accessibilityHint(issue ?? "")
                        .accessibilityIdentifier("remote-service-containers-exec-\(target.id)")
                    }
                }
            }
        }
        .padding(12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-service-containers-panel")
        .task { await store.loadIfNeeded() }
        .onChange(of: store.runtimeFilter) { _, _ in Task { await store.loadContainers(force: true) } }
        .onChange(of: store.includeStopped) { _, _ in Task { await store.loadContainers(force: true) } }
    }
}
