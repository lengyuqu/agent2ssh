import AppKit
import SwiftUI

/// Activity → 容器 (PM21).
///
/// Discovery is read-only over `GET /containers/runtimes` and `GET /containers`.
/// Refreshing never starts a service; starting a runtime service is an
/// explicit, confirmed click on a runtime the daemon reports as installed with
/// its service down. Copying the exec command only writes the clipboard. F43
/// adds an explicit "Open in Terminal" action (row action and selected-row
/// details): it snapshots the target and asks the bundled CLI to re-verify it
/// and request Terminal.app; selecting a row or refreshing never launches it.
struct ContainersView: View {
    let workspace: Workspace
    @State private var copiedID: String?
    @State private var copiedMessage: String?
    @State private var selectedID: String?

    private var store: ContainerStore { workspace.containers }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch store.state {
            case .unknown:
                ProgressView(L("正在读取容器运行时…"))
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("containers-loading-initial")
            case .unsupported:
                stateMessage(store.state.message(subject: L("容器发现")) ?? L("当前 daemon 不支持容器发现。"),
                             identifier: "containers-unsupported")
            case .unauthorized:
                stateMessage(store.state.message(subject: L("容器发现")) ?? L("当前令牌无权读取容器。"),
                             identifier: "containers-unauthorized")
            case .offline:
                VStack(spacing: 8) {
                    stateMessage(L("daemon 未连接，暂时无法读取容器信息。"), identifier: "containers-offline")
                    Button(L("重试")) { Task { await store.refresh() } }
                        .accessibilityIdentifier("containers-retry")
                }
            case .failed(let detail):
                VStack(spacing: 8) {
                    stateMessage(L("读取容器信息失败：\(detail)"), identifier: "containers-failed")
                    Button(L("重试")) { Task { await store.refresh() } }
                        .accessibilityIdentifier("containers-retry")
                }
            case .ready:
                ready
            }
        }
        .background(.background)
        .task(id: workspace.instanceToken) {
            await store.loadIfNeeded()
        }
        .confirmationDialog(
            store.pendingStart.map { L("启动 \($0.runtime.displayName) 服务？") } ?? L("启动容器服务？"),
            isPresented: Binding(
                get: { store.pendingStart != nil },
                set: { if !$0 { store.cancelStart() } }),
            presenting: store.pendingStart
        ) { plan in
            Button(L("启动服务")) { Task { await store.confirmStart() } }
                .accessibilityIdentifier("containers-start-confirm")
            Button(L("取消"), role: .cancel) { store.cancelStart() }
                .accessibilityIdentifier("containers-start-cancel")
        } message: { plan in
            Text(L("将在 daemon 所在主机启动 \(plan.runtime.displayName) 服务。\n\n启动命令：\(plan.runtime.startCommand ?? "—")\n\n不会自动启动、停止或修改任何容器；刷新页面也不会自动启动服务。"))
        }
    }

    private func stateMessage(_ text: String, identifier: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier(identifier)
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    runtimeSection
                    NoticeText(text: store.notice, error: false, identifier: "containers-notice")
                    NoticeText(text: store.actionError, error: true, identifier: "containers-action-error")
                    NoticeText(text: store.launchNotice, error: false, identifier: "containers-launch-notice")
                    NoticeText(text: store.launchError, error: true, identifier: "containers-launch-error")
                    NoticeText(text: copiedMessage, error: false, identifier: "containers-copied-notice")
                    listSection
                }
                .padding(12)
            }
        }
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker(L("运行时"), selection: Binding(
                    get: { store.runtimeFilter },
                    set: { store.runtimeFilter = $0 })) {
                    Text(store.autoRuntimeTitle).tag("auto")
                    ForEach(store.availableRuntimes) { runtime in
                        Text(runtime.displayName).tag(runtime.runtime)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 190)
                .accessibilityIdentifier("containers-runtime")
                Toggle(L("包含已停止"), isOn: Binding(
                    get: { store.includeStopped },
                    set: { store.includeStopped = $0 }))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .accessibilityIdentifier("containers-include-stopped")
                Spacer()
                if store.runtimesLoading || store.containersLoading {
                    ProgressView().controlSize(.small)
                        .accessibilityIdentifier("containers-refreshing")
                }
                Button {
                    Task { await store.refresh() }
                } label: {
                    Label(L("刷新"), systemImage: "arrow.clockwise")
                }
                .disabled(store.runtimesLoading || store.containersLoading || store.busy != nil)
                .help(L("重新读取容器运行时与容器列表（不会启动服务或容器）"))
                .accessibilityIdentifier("containers-refresh")
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L("搜索容器名称、ID、镜像、状态或命名空间"), text: Binding(
                    get: { store.searchText }, set: { store.searchText = $0 }))
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("containers-search")
                if !store.searchText.isEmpty {
                    Button(L("清除搜索"), systemImage: "xmark.circle.fill") { store.searchText = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: store.runtimeFilter) { _, _ in
            guard store.state == .ready, !store.runtimesLoading else { return }
            Task { await store.loadContainers(force: true) }
        }
        .onChange(of: store.includeStopped) { _, _ in
            guard store.state == .ready, !store.runtimesLoading else { return }
            Task { await store.loadContainers(force: true) }
        }
    }

    @ViewBuilder private var runtimeSection: some View {
        if let error = store.runtimesError {
            VStack(alignment: .leading, spacing: 4) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L("重试")) { Task { await store.refresh() } }
                    .font(.caption)
            }
            .accessibilityIdentifier("containers-runtimes-error")
        }
        if store.hasNoRuntime {
            VStack(alignment: .leading, spacing: 4) {
                Label(L("当前设备没有可用的容器运行时"), systemImage: "shippingbox")
                    .font(.callout.weight(.medium))
                Text(store.runtimesReason ?? L("没有检测到 Docker、Apple container 或 Kubernetes 等运行时。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("containers-no-runtime")
        }
        ForEach(store.runtimes) { runtime in
            runtimeRow(runtime)
        }
    }

    private func runtimeRow(_ runtime: ContainerRuntimeInfo) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: runtime.available ? "shippingbox.fill" : "shippingbox")
                .foregroundStyle(runtime.available ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(runtime.displayName).font(.caption.weight(.medium))
                    Text(runtime.statusTitle)
                        .font(.caption2)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    if runtime.selected {
                        Text(L("默认")).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let binary = runtime.binary, !binary.isEmpty {
                    Text(binary).font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let reason = runtime.unsupportedReason, !reason.isEmpty {
                    Text(reason).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if runtime.available && runtime.serviceRunning == false {
                    Text(L("已安装但后台服务未启动。点击右侧按钮后才会启动该服务。"))
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let command = runtime.startCommand, !command.isEmpty {
                    Text(L("启动命令：\(command)"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 6)
            if runtime.canStartService {
                Button(L("启动服务…")) { store.beginStartService(runtime) }
                    .disabled(store.busy != nil)
                    .help(L("启动 \(runtime.displayName) 后台服务（需确认，不会启动或修改容器）"))
                    .accessibilityIdentifier("containers-start-service-\(runtime.runtime)")
            } else if store.busy == .start(runtime.runtime) {
                ProgressView().controlSize(.small)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("containers-runtime-row-\(runtime.runtime)")
    }

    @ViewBuilder private var listSection: some View {
        if let error = store.containersError {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("无法读取容器列表"), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium)).foregroundStyle(.orange)
                Text(error)
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("containers-error")
                Button(L("重试")) { Task { await store.loadContainers(force: true) } }
                    .font(.caption)
                    .accessibilityIdentifier("containers-list-retry")
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        } else if store.containersLoading && !store.containersLoaded {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("正在读取容器列表…")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("containers-loading")
        } else if store.containers.isEmpty, let reason = store.containersReason {
            VStack(alignment: .leading, spacing: 4) {
                Label(L("暂时无法发现容器"), systemImage: "exclamationmark.circle")
                    .font(.callout.weight(.medium))
                Text(reason)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityIdentifier("containers-reason")
        } else if store.containersLoaded && store.containers.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(L("没有容器")).font(.callout.weight(.medium))
                Text(store.includeStopped
                     ? L("当前运行时的容器列表为空。")
                     : L("当前没有运行中的容器。打开「包含已停止」可查看已停止的容器。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("containers-empty")
        } else if store.filteredContainers.isEmpty && !store.containers.isEmpty {
            Text(L("没有匹配的容器。清除搜索可看到全部 \(store.containers.count) 个容器。"))
                .font(.caption).foregroundStyle(.secondary)
                .padding(.vertical, 6)
                .accessibilityIdentifier("containers-no-match")
        } else {
            HStack {
                Text(L("容器")).font(.headline)
                Text(store.searchText.isEmpty
                     ? "\(store.containers.count)"
                     : "\(store.filteredContainers.count) / \(store.containers.count)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(L("运行时：\(store.activeRuntimeTitle)"))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let selected = selectedTarget {
                detailCard(selected)
            }
            ForEach(store.filteredContainers) { target in
                containerRow(target)
            }
        }
    }

    private var selectedTarget: ContainerDiscoveryTarget? {
        guard let selectedID else { return nil }
        return store.filteredContainers.first(where: { $0.id == selectedID })
    }

    private func openInTerminalButton(_ target: ContainerDiscoveryTarget,
                                      identifier: String) -> some View {
        Button {
            Task { await store.openInTerminal(target) }
        } label: {
            if store.launchingTargetID == target.id {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text(L("正在请求打开…"))
                }
            } else {
                Label(L("在终端中打开"), systemImage: "terminal")
            }
        }
        .disabled(store.launchingTargetID != nil || store.busy != nil)
        .help(L("请求系统 Terminal.app 打开已核对的容器交互 shell；不通过 /local-exec 捕获执行，也不代表已进入容器"))
        .accessibilityIdentifier(identifier)
    }

    private func captureButton(_ target: ContainerDiscoveryTarget, identifier: String) -> some View {
        let issue = store.captureIssue(for: target)
        return Button(L("执行命令…"), systemImage: "play.rectangle") {
            workspace.execution.launch(target: .container(ContainerCaptureTarget(target)))
        }
        .disabled(issue != nil || store.busy != nil)
        .help(issue ?? L("在执行窗口运行单条命令并捕获输出。"))
        .accessibilityHint(issue ?? "")
        .accessibilityIdentifier(identifier)
    }

    private func detailCard(_ target: ContainerDiscoveryTarget) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(L("容器详情")).font(.caption.weight(.semibold))
                Text(target.containerName).font(.callout.weight(.medium))
                Text(target.status)
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(target.isStopped ? Color.secondary.opacity(0.2) : Color.green.opacity(0.18),
                                in: Capsule())
                Spacer()
                Button(copiedID == target.id ? L("已复制") : L("复制 exec 命令"),
                       systemImage: copiedID == target.id ? "checkmark" : "doc.on.doc") {
                    copyExecCommand(target)
                }
                .help(L("复制 exec 命令到剪贴板；仅复制文本，不会执行"))
                .accessibilityIdentifier("containers-detail-copy-\(target.id)")
                captureButton(target, identifier: "containers-detail-capture-\(target.id)")
                openInTerminalButton(target, identifier: "containers-detail-open-\(target.id)")
            }
            if let issue = store.captureIssue(for: target) {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("containers-capture-unavailable-\(target.id)")
            }
            Text(L("ID：\(target.containerId) · 镜像：\(target.image)"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(L("运行时：\(target.platform) · 上下文：\(target.context)")
                 + (target.namespace.map { L(" · 命名空间：\($0)") } ?? ""))
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Text(target.execCommand)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 4))
            Text(L("在系统终端中打开只请求 Terminal.app 运行已核对的 exec 命令，和 /local-exec 的捕获执行不同；选中一行或刷新不会触发启动，界面只报告“已请求打开终端”。"))
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("containers-detail-\(target.id)")
    }

    private func containerRow(_ target: ContainerDiscoveryTarget) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(target.containerName).font(.callout.weight(.medium))
                Text(target.status)
                    .font(.caption2)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(target.isStopped ? Color.secondary.opacity(0.2) : Color.green.opacity(0.18),
                                in: Capsule())
                Spacer()
                Button(copiedID == target.id ? L("已复制") : L("复制 exec 命令"),
                       systemImage: copiedID == target.id ? "checkmark" : "doc.on.doc") {
                    copyExecCommand(target)
                }
                .help(L("复制 exec 命令到剪贴板；仅复制文本，不会执行"))
                .accessibilityIdentifier("containers-copy-\(target.id)")
                captureButton(target, identifier: "containers-capture-\(target.id)")
                openInTerminalButton(target, identifier: "containers-open-\(target.id)")
            }
            Text(L("ID：\(target.containerId) · 镜像：\(target.image)"))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(2)
                .textSelection(.enabled)
            Text(L("运行时：\(target.platform) · 上下文：\(target.context)")
                 + (target.namespace.map { L(" · 命名空间：\($0)") } ?? ""))
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            Text(target.execCommand)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .textSelection(.enabled)
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 4))
            Text(L("选中一行可查看详情；刷新或选中不会启动终端。复制命令仅写入剪贴板。"))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selectedID == target.id
                    ? Color.accentColor.opacity(0.10)
                    : Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .stroke(selectedID == target.id ? Color.accentColor.opacity(0.55) : Color.clear,
                    lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { selectedID = target.id }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("containers-row-\(target.id)")
    }

    private func copyExecCommand(_ target: ContainerDiscoveryTarget) {
        let command = target.execCommand
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let ok = pasteboard.setString(command, forType: .string)
        if ok {
            copiedID = target.id
            copiedMessage = L("已复制 \(target.containerName) 的 exec 命令（仅复制，未执行）：\n\(command)")
        } else {
            copiedID = nil
            copiedMessage = L("复制 exec 命令失败：无法写入系统剪贴板。")
        }
    }
}

private struct NoticeText: View {
    let text: String?
    let error: Bool
    let identifier: String

    var body: some View {
        if let text, !text.isEmpty {
            Text(text)
                .font(.caption)
                .foregroundStyle(error ? Color.red : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }
}
