import SwiftUI

struct RemoteServiceContainersView: View {
    let workspace: Workspace
    @State private var selection: ContainerDiscoveryTarget?
    @State private var confirmClose = false
    @State private var isStarting = false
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
            if !workspace.remoteContainerActions {
                Text(L("远程容器操作需要新版服务、完整管理权限及 HTTPS 或回环连接。"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.startableRuntimes) { runtime in
                    Button(L("启动运行时服务") + " · " + runtime.displayName) { store.beginStartService(runtime) }
                        .disabled(store.busy != nil || store.runtimesLoading)
                        .accessibilityIdentifier("remote-runtime-start-" + runtime.id)
                }
            }
            if let result = store.actionError ?? store.notice { Text(result).textSelection(.enabled) }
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
                        if workspace.remoteContainerActions && workspace.remoteContainerPTY {
                            Button(L("容器终端"), systemImage: "terminal") { selection = target }
                                .disabled(target.isStopped || store.containersLoading || !workspace.available)
                                .accessibilityIdentifier("remote-container-terminal-" + target.id)
                        }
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
        .alert(L("启动运行时服务"), isPresented: Binding(get: { store.pendingStart != nil },
                set: { if !$0 && !isStarting { store.cancelStart() } }), presenting: store.pendingStart) { _ in
            Button(L("取消"), role: .cancel) { store.cancelStart() }
            Button(L("确认启动")) {
                isStarting = true
                Task { _ = await store.confirmStart(); isStarting = false }
            }
        } message: { plan in
            Text([workspace.remoteServiceName ?? "", plan.runtime.displayName, plan.runtime.startCommand ?? ""].joined(separator: "\n"))
        }
        .alert(L("连接远程容器？"), isPresented: Binding(get: { selection != nil },
                set: { if !$0 { selection = nil } }), presenting: selection) { target in
            Button(L("取消"), role: .cancel) {}
            Button(L("连接")) { workspace.openContainerTerminal(target) }
        } message: { target in
            Text([workspace.remoteServiceName ?? "", target.context, target.containerName, target.containerId].joined(separator: "\n"))
        }
        .sheet(item: Binding(get: { workspace.containerTerminal }, set: { if $0 == nil { workspace.closeContainerTerminal() } })) { session in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text([workspace.remoteServiceName ?? "", session.host].joined(separator: " / ")).lineLimit(1)
                    Spacer()
                    Text(session.isAttached ? L("已连接") : session.status)
                    Button(L("关闭")) {
                        if session.isClosed { workspace.closeContainerTerminal() } else { confirmClose = true }
                    }
                    .accessibilityIdentifier("remote-container-terminal-close")
                }
                if let error = session.error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                TerminalPane(terminal: session)
                    .onChange(of: session.isAttached, initial: true) { _, ready in if ready { session.focus() } }
            }
            .padding().frame(minWidth: 680, minHeight: 420)
            .interactiveDismissDisabled()
            .alert(L("结束容器终端会话？"), isPresented: $confirmClose) {
                Button(L("取消"), role: .cancel) { session.focus() }
                Button(L("结束会话"), role: .destructive) { workspace.closeContainerTerminal() }
            }
        }
        .task { await store.loadIfNeeded() }
        .onChange(of: store.runtimeFilter) { _, _ in Task { await store.loadContainers(force: true) } }
        .onChange(of: store.includeStopped) { _, _ in Task { await store.loadContainers(force: true) } }
    }
}
