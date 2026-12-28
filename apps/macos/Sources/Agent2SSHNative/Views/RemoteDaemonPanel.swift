import Observation
import SwiftUI

@MainActor @Observable
final class RemoteDaemonPanelNavigation {
    fileprivate static let shared = RemoteDaemonPanelNavigation()

    struct Request {
        let id = UUID()
        var showVersion = false
        var alias: String?
    }

    @ObservationIgnored private weak var workspace: Workspace?
    private var request: Request?

    static func request(for workspace: Workspace, showVersion: Bool = false, alias: String? = nil) {
        workspace.settingsSection = .diagnostics
        shared.workspace = workspace
        shared.request = Request(showVersion: showVersion, alias: alias)
    }

    fileprivate func request(for workspace: Workspace) -> Request? {
        self.workspace === workspace ? request : nil
    }

    fileprivate func clear(for workspace: Workspace) {
        if self.workspace === workspace { request = nil }
    }
}

struct RemoteDaemonPanelEntry: View {
    let workspace: Workspace
    @State private var store = RemoteDaemonPanelStore()
    @State private var opened = false

    private func presentation(requested: Bool) -> Binding<Bool> {
        Binding {
            opened || requested
        } set: { isPresented in
            opened = isPresented
            if !isPresented { RemoteDaemonPanelNavigation.shared.clear(for: workspace) }
        }
    }

    var body: some View {
        let request = RemoteDaemonPanelNavigation.shared.request(for: workspace)
        GroupBox {
            HStack {
                Label(L("远程服务"), systemImage: "server.rack")
                    .font(.callout.weight(.medium))
                Spacer()
                Button(L("远程服务…")) { opened = true }
                    .accessibilityIdentifier("remote-daemon-open")
            }
        }
        .sheet(isPresented: presentation(requested: request != nil), onDismiss: { store.cancelPreview() }) {
            RemoteDaemonPanel(store: store, workflow: workspace.remoteWorkflow, navigation: request)
        }
    }
}

private struct RemoteDaemonPanel: View {
    private enum Section: Hashable { case version, preview, progress, receipt, error }

    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteDaemonPanelStore
    let workflow: RemoteWorkflowStore
    let navigation: RemoteDaemonPanelNavigation.Request?
    @State private var registry = RemoteRegistryStore()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(L("远程服务"), systemImage: "server.rack").font(.title2)
                    .accessibilityIdentifier("remote-daemon-panel")
                Spacer()
                Button(L("刷新服务"), systemImage: "arrow.clockwise") {
                    Task { await store.read(.catalog) }
                }
                .disabled(store.reading != nil || registry.busy)
                .accessibilityIdentifier("remote-daemon-refresh")
                Button(L("关闭")) { dismiss() }
                    .disabled(store.busy || registry.busy)
            }
            .padding(16)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        services.disabled(registry.busy)
                        versionDetails.disabled(registry.busy).id(Section.version)
                        RemoteRegistryManagementView(registry: registry, onChange: { store.invalidateRegistry() })
                            .disabled(store.busy)
                            .task { await registry.refresh() }
                            .task(id: registry.snapshot?.revision) {
                                if registry.snapshot != nil {
                                    await workflow.refreshServiceAvailability(afterConfigurationChange: true)
                                }
                            }
                        if let service = store.service {
                            remoteDetails(service).disabled(registry.busy)
                            execution(service).disabled(registry.busy)
                        }
                        if store.busy { executionProgress.id(Section.progress) }
                        if let receipt = store.receipt { result(receipt).id(Section.receipt) }
                        if let error = store.error {
                            Label(error.message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("remote-daemon-error")
                            .id(Section.error)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .task(id: navigation?.id) {
                    guard let navigation, navigation.showVersion else { return }
                    await store.locateVersion(alias: navigation.alias)
                    guard !Task.isCancelled else { return }
                    scroll.scrollTo(Section.version, anchor: .center)
                }
                .onChange(of: store.pending?.id) { _, id in
                    if id != nil { scroll.scrollTo(Section.preview, anchor: .center) }
                }
                .onChange(of: store.busy) { _, busy in
                    if busy { scroll.scrollTo(Section.progress, anchor: .bottom) }
                }
                .onChange(of: store.receipt?.plan.id) { _, id in
                    if id != nil { scroll.scrollTo(Section.receipt, anchor: .top) }
                }
                .onChange(of: store.error) { _, error in
                    if error != nil { scroll.scrollTo(Section.error, anchor: .bottom) }
                }
            }
        }
        .frame(minWidth: 620, idealWidth: 680, minHeight: 500, idealHeight: 620)
        .interactiveDismissDisabled(store.busy || registry.busy)
        .task(id: store.pending?.id) {
            guard let id = store.pending?.id else { return }
            while !Task.isCancelled, store.pending?.id == id {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await store.checkPreview(id)
            }
        }
    }

    private var services: some View {
        GroupBox(L("服务列表")) {
            VStack(alignment: .leading, spacing: 8) {
                if let local = store.localService {
                    HStack {
                        Label(L("本地服务"), systemImage: "desktopcomputer")
                        Spacer()
                        Text(local.origin ?? "—").foregroundStyle(.secondary)
                        connection(local.connected)
                    }
                    .accessibilityIdentifier("remote-daemon-local")
                }
                if !store.remoteServices.isEmpty {
                    Picker(L("远程服务"), selection: Binding(
                        get: { store.serviceAlias }, set: { store.selectService($0) }
                    )) {
                        Text(L("请选择远程服务")).tag(nil as String?)
                        ForEach(store.remoteServices) { service in
                            Text(L("\(service.alias) · \(service.connected ? L("已连接") : L("不可达"))"))
                                .tag(Optional(service.alias))
                        }
                    }
                    .accessibilityIdentifier("remote-daemon-service-picker")
                } else if store.loaded {
                    Text(L("remotes.toml 中没有配置远程服务。"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-daemon-empty")
                } else if store.reading == .catalog {
                    ProgressView().controlSize(.small)
                } else {
                    Text(L("点击「刷新服务」读取 remotes.toml 并检查连接。"))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var versionDetails: some View {
        GroupBox(L("版本兼容性")) {
            VStack(alignment: .leading, spacing: 6) {
                if let service = store.service {
                    HStack {
                        Text(service.alias).foregroundStyle(.secondary)
                        Spacer()
                        if store.reading == .version { ProgressView().controlSize(.small) }
                        Button(L("检查 daemon 版本兼容性")) { Task { await store.read(.version) } }
                            .disabled(store.reading != nil || store.busy || service.origin == nil)
                            .accessibilityIdentifier("remote-daemon-version-check")
                    }
                    versionReport(service.versionCompatibility)
                } else {
                    Text(store.versionLocationError ?? L("选择远程服务后检查版本。"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("remote-daemon-version-status")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-daemon-version")
    }

    @ViewBuilder
    private func versionReport(_ report: RemoteDaemonService.Compatibility?) -> some View {
        if let failure = store.versionError {
            Text(failure.message).foregroundStyle(.orange)
                .accessibilityIdentifier("remote-daemon-version-status")
        } else if let report {
            let remote = RemoteDaemonCLI.displayVersion(report.remoteVersion) ?? L("未知")
            let local = RemoteDaemonCLI.displayVersion(report.localVersion) ?? L("未知")
            Text(report.decision).font(.callout.weight(.medium))
                .accessibilityIdentifier("remote-daemon-version-status")
            Text(L("远程版本 \(remote) · CLI 版本 \(local)"))
                .accessibilityIdentifier("remote-daemon-version-values")
            Text(report.difference).foregroundStyle(.secondary)
                .accessibilityIdentifier("remote-daemon-version-difference")
            Text(report.nextStep).foregroundStyle(.secondary)
                .accessibilityIdentifier("remote-daemon-version-next")
        } else {
            Text(L("远程服务版本未核实。")).foregroundStyle(.secondary)
                .accessibilityIdentifier("remote-daemon-version-status")
        }
    }

    private func remoteDetails(_ service: RemoteDaemonService) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(service.alias, systemImage: "network")
                        .accessibilityIdentifier("remote-daemon-selected-service")
                    Spacer()
                    if let origin = service.origin { Text(origin).foregroundStyle(.secondary) }
                    connection(store.summary?.connected ?? service.connected)
                }
                if let summary = store.summary?.health,
                   let version = RemoteDaemonCLI.displayVersion(summary.version),
                   let uptime = summary.uptimeSecs {
                    Text(L("健康摘要 · 版本 \(version) · 已运行 \(uptime) 秒"))
                        .foregroundStyle(.secondary)
                }
                if let count = store.summary?.hostCount {
                    Text(L("服务返回 \(count) 台主机")).foregroundStyle(.secondary)
                }
                HStack {
                    Button(L("刷新健康摘要")) { Task { await store.read(.summary) } }
                        .disabled(store.reading != nil)
                        .accessibilityIdentifier("remote-daemon-summary")
                    Button(L("诊断远程服务")) { Task { await store.read(.diagnostics) } }
                        .disabled(store.reading != nil || service.origin == nil)
                        .accessibilityIdentifier("remote-daemon-diagnose")
                    if store.reading == .diagnostics || store.reading == .summary {
                        ProgressView().controlSize(.small)
                    }
                }
                if let diagnostics = store.diagnostics {
                    Text(L("诊断结果 · \(diagnostics.overallStatus.label)"))
                        .font(.callout.weight(.medium))
                        .accessibilityIdentifier("remote-daemon-diagnostic-status")
                    ForEach(Array(diagnostics.checks.enumerated()), id: \.offset) { _, check in
                        if let label = check.label {
                            Text(L("\(label) · \(check.status.label)"))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func execution(_ service: RemoteDaemonService) -> some View {
        GroupBox(L("通过远程服务执行")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button(L("读取远程主机")) { Task { await store.read(.hosts) } }
                        .disabled(store.reading != nil || !service.canReadRemoteHosts)
                        .accessibilityIdentifier("remote-daemon-load-hosts")
                    if store.reading == .hosts { ProgressView().controlSize(.small) }
                }
                if let hosts = store.hostProfiles {
                    if hosts.isEmpty {
                        Text(L("该远程服务没有返回可选主机。")).foregroundStyle(.secondary)
                    } else {
                        Picker(L("远程主机"), selection: Binding(
                            get: { store.hostAlias }, set: { store.selectHost($0) }
                        )) {
                            Text(L("请选择远程主机")).tag(nil as String?)
                            ForEach(hosts) { host in
                                Text(L("\(host.name) · \(host.address)")).tag(Optional(host.name))
                            }
                        }
                        .accessibilityIdentifier("remote-daemon-host-picker")
                    }
                }
                if !store.canExecute {
                    Text(L("执行前需要确认远程服务版本兼容。")).foregroundStyle(.secondary)
                }
                if store.host != nil {
                    Text(L("命令"))
                    TextEditor(text: $store.command)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 64)
                        .border(.quaternary)
                        .accessibilityIdentifier("remote-daemon-command")
                    if !store.commandFits {
                        Text(L("命令不可包含空字符，最多 16 KiB。")).foregroundStyle(.orange)
                    }
                    Button(L("预览命令")) { store.preview() }
                        .disabled(!store.canPreview)
                        .accessibilityIdentifier("remote-daemon-preview")
                }
                if let plan = store.pending {
                    Divider()
                    Text(L("核对待提交命令")).font(.headline).id(Section.preview)
                    target(plan)
                    output(plan.command)
                    Text(L("远程服务会按该服务的 scope、执行门禁与审批规则处理。"))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button(L("确认并提交")) { Task { await store.confirm(plan.id) } }
                            .disabled(store.reading != nil)
                            .accessibilityIdentifier("remote-daemon-confirm")
                        Button(L("取消")) { store.cancelPreview() }
                            .accessibilityIdentifier("remote-daemon-cancel-preview")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var executionProgress: some View {
        HStack {
            ProgressView().controlSize(.small)
            if let plan = store.submitting {
                Text(L("等待 \(plan.service.alias) 返回。若需要审批，请在该远程服务处理。"))
            } else {
                Text(L("正在重新核对远程主机…"))
            }
        }
    }

    private func result(_ receipt: RemoteDaemonPanelStore.Receipt) -> some View {
        GroupBox(L("最近提交结果")) {
            VStack(alignment: .leading, spacing: 8) {
                target(receipt.plan)
                switch receipt.result.status {
                case .completed(let status):
                    Text(L("退出码 \(status)"))
                case .refused(let refusal):
                    Text(refusal.message).foregroundStyle(.orange)
                case .stopped:
                    Text(L("执行超时，服务已确认进程停止。")).foregroundStyle(.orange)
                case .unknown:
                    Text(L("结果待确认。请在该远程服务查看审批、审计或进程状态，再决定是否重新提交。"))
                        .foregroundStyle(.orange)
                }
                if let actual = receipt.result.actualCommand {
                    Text(L("远程审批后的命令")).font(.callout.weight(.medium))
                    output(actual)
                }
                Text(L("提交的命令")).font(.callout.weight(.medium))
                output(LogTailSanitizer.sanitize(receipt.plan.command))
                if receipt.result.truncated {
                    Text(L("服务已截断部分输出。")).foregroundStyle(.secondary)
                }
                if !receipt.result.stdout.isEmpty {
                    Text(L("标准输出")).font(.callout.weight(.medium))
                    output(receipt.result.stdout)
                        .accessibilityIdentifier("remote-daemon-stdout")
                }
                if !receipt.result.stderr.isEmpty {
                    Text(L("标准错误")).font(.callout.weight(.medium))
                    output(receipt.result.stderr)
                        .accessibilityIdentifier("remote-daemon-stderr")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("remote-daemon-result")
    }

    private func target(_ plan: RemoteDaemonExecutionPlan) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(L("服务 \(plan.service.alias) · \(plan.service.origin ?? "—")"), systemImage: "server.rack")
            Label(L("主机 \(plan.host.name) · \(plan.host.address)"), systemImage: "terminal")
        }
    }

    private func connection(_ connected: Bool) -> some View {
        Label(connected ? L("已连接") : L("不可达"),
              systemImage: connected ? "checkmark.circle" : "wifi.slash")
            .foregroundStyle(connected ? Color.green : Color.secondary)
    }

    private func output(_ value: String) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Text(value)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
        }
        .frame(minHeight: 30, maxHeight: 112)
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
    }
}
