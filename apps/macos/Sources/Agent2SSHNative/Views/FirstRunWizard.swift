import AppKit
import SwiftUI

struct FirstRunFlow {
    enum Step { case configure, connect }

    private(set) var step = Step.configure
    private(set) var selection: Host?
    private var configuredHost = false

    mutating func configurationSucceeded() { configuredHost = true }

    mutating func configurationClosed() {
        if configuredHost { showHostChoices() }
    }

    mutating func showHostChoices() {
        configuredHost = false
        selection = nil
        step = .connect
    }

    mutating func back() { self = Self() }

    mutating func select(_ alias: String?, from hosts: [Host]) {
        guard step == .connect else { return }
        selection = hosts.first { $0.name == alias }
    }

    func target(in hosts: [Host]) -> Host? {
        guard let selection else { return nil }
        return hosts.first { $0.name == selection.name && !$0.changesConnection(from: selection) }
    }
}

struct FirstRunWizard: View {
    static let windowID = "first-run-wizard"

    private struct ConfigurationSheet: Identifiable {
        enum Source { case create, ssh, netcatty }
        let id = UUID()
        let source: Source
        let revision: UUID?
    }

    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    let workspace: Workspace
    @State private var flow = FirstRunFlow()
    @State private var configurationSheet: ConfigurationSheet?
    @State private var showsHelp = false
    @State private var consoleError = false
    @State private var connectionError = false

    private var connectionTarget: Host? { flow.target(in: workspace.hosts) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(flow.step == .configure ? L("准备要连接的主机") : L("选择要连接的主机"),
                  systemImage: flow.step == .configure ? "server.rack" : "terminal")
                .font(.title2)
                .accessibilityIdentifier("first-run-step")
            switch flow.step {
            case .configure: configuration
            case .connect: connection
            }
            Spacer(minLength: 8)
            optionalHelp
            Divider()
            HStack {
                Button(L("稍后再说"), action: close)
                    .accessibilityIdentifier("first-run-later")
                Spacer()
                if flow.step == .connect {
                    Button(L("返回")) {
                        connectionError = false
                        flow.back()
                    }
                    .accessibilityIdentifier("first-run-back")
                    Button(L("打开终端"), systemImage: "terminal", action: openTerminal)
                        .buttonStyle(.borderedProminent)
                        .disabled(connectionTarget == nil || !workspace.available || !workspace.isPresentedService)
                        .accessibilityIdentifier("first-run-open-terminal")
                }
            }
        }
        .padding(24)
        .frame(minWidth: 500, minHeight: 345, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("first-run-wizard")
        .sheet(item: $configurationSheet, onDismiss: { flow.configurationClosed() }) { sheet in
            switch sheet.source {
            case .create:
                HostEditor(workspace: workspace, original: nil) { noteSuccess(for: sheet) }
            case .ssh:
                HostImportSheet(workspace: workspace, revision: sheet.revision) { added in
                    if !added.isEmpty { noteSuccess(for: sheet) }
                }
            case .netcatty:
                NetcattyImportSheet(workspace: workspace, revision: sheet.revision) { report in
                    if !report.dryRun && (!report.hostsImported.isEmpty || report.hostsUpdated?.isEmpty == false) {
                        noteSuccess(for: sheet)
                    }
                }
            }
        }
        .onChange(of: workspace.hostRevision) {
            flow.select(nil, from: workspace.hosts)
            connectionError = false
        }
        .onChange(of: workspace.hosts) { _, hosts in
            if flow.target(in: hosts) == nil { flow.select(nil, from: hosts) }
        }
    }

    @ViewBuilder private var configuration: some View {
        switch workspace.hostSidebarState {
        case .waitingService:
            serviceControls
        case .loading:
            ProgressView(L("正在读取主机列表…"))
                .accessibilityIdentifier("first-run-hosts-loading")
        case .failed(let error):
            Text(error).foregroundStyle(.secondary).textSelection(.enabled)
            Button(L("重试")) { workspace.refresh() }
                .accessibilityIdentifier("first-run-hosts-retry")
        case .empty, .hosts:
            if workspace.canWriteHosts {
                Button(L("手动添加主机"), systemImage: "plus") { present(.create) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("first-run-add-host")
            }
            if workspace.canImportHosts || workspace.canImportNetcatty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("从已有配置导入")).font(.headline)
                    HStack {
                        if workspace.canImportHosts {
                            Button(L("导入 SSH 配置")) { present(.ssh) }
                                .accessibilityIdentifier("first-run-import-ssh")
                        }
                        if workspace.canImportNetcatty {
                            Button(L("导入 Netcatty 备份")) { present(.netcatty) }
                                .accessibilityIdentifier("first-run-import-netcatty")
                        }
                    }
                }
            }
            if !workspace.hosts.isEmpty {
                Button(L("选择已配置的主机")) { flow.showHostChoices() }
                    .accessibilityIdentifier("first-run-use-existing")
            } else if !workspace.canWriteHosts && !workspace.canImportHosts && !workspace.canImportNetcatty {
                Text(L("当前 daemon 缺少主机写入与导入能力；更新 daemon 后可从主机栏新增或导入主机。"))
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var connection: some View {
        if !workspace.available {
            serviceControls
        } else if workspace.hosts.isEmpty {
            Text(workspace.hostsReadError ?? L("正在读取主机列表…"))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("first-run-hosts-loading")
            Button(L("重试")) { workspace.refresh() }
                .accessibilityIdentifier("first-run-hosts-retry")
        } else {
            Picker(L("主机"), selection: Binding(
                get: { connectionTarget?.name },
                set: { alias in
                    flow.select(alias, from: workspace.hosts)
                    connectionError = false
                })) {
                Text(L("请选择主机")).tag(String?.none)
                ForEach(workspace.hosts) { host in
                    Text(L("\(host.name) · \(host.address)")).tag(Optional(host.name))
                }
            }
            .accessibilityIdentifier("first-run-host-picker")
            if let host = connectionTarget {
                Text(host.address).monospaced().textSelection(.enabled)
                    .accessibilityIdentifier("first-run-host-address")
            }
            if connectionError {
                Text(L("无法打开所选主机的终端，请检查主机连接配置。"))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("first-run-open-error")
            }
        }
    }

    private var serviceControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(L("本地服务未连接"), systemImage: "wifi.slash")
                .accessibilityIdentifier("first-run-service-state")
            Text(workspace.status).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("重新发现")) { Task { await workspace.rediscoverDaemon() } }
                    .disabled(workspace.lifecycleBusy)
                    .accessibilityIdentifier("first-run-discover")
                Button(L("启动本地服务")) { Task { await workspace.startLocalDaemon() } }
                    .disabled(workspace.lifecycleBusy)
                    .accessibilityIdentifier("first-run-start")
                if workspace.lifecycleBusy { ProgressView().controlSize(.small) }
            }
            if let notice = workspace.lifecycleError ?? workspace.lifecycleNotice {
                Text(notice).foregroundStyle(.secondary)
            }
        }
    }

    private var optionalHelp: some View {
        DisclosureGroup(L("可选帮助"), isExpanded: $showsHelp) {
            VStack(alignment: .leading, spacing: 8) {
                Button(L("打开 SSH 密钥设置")) {
                    workspace.settingsSection = .keys
                    openSettings()
                }
                .disabled(!workspace.canManageKeys)
                .accessibilityIdentifier("first-run-keys")
                Button(L("打开 Web 控制台")) {
                    guard let url = workspace.consoleURL else { return }
                    consoleError = !NSWorkspace.shared.open(url)
                }
                .disabled(!workspace.available || workspace.consoleURL == nil)
                .accessibilityIdentifier("first-run-console")
                if consoleError { Text(L("无法打开 Web 控制台。")).foregroundStyle(.orange) }
            }
            .padding(.top, 8)
        }
        .accessibilityIdentifier("first-run-optional-help")
    }

    private func present(_ source: ConfigurationSheet.Source) {
        configurationSheet = ConfigurationSheet(source: source, revision: workspace.hostRevision)
    }

    private func noteSuccess(for sheet: ConfigurationSheet) {
        guard sheet.revision == workspace.hostRevision else { return }
        flow.configurationSucceeded()
    }

    private func openTerminal() {
        guard let host = connectionTarget, workspace.navigateToInspectedHost(host.name, openTerminal: true) else {
            connectionError = true
            return
        }
        close()
    }

    private func close() {
        flow = FirstRunFlow()
        showsHelp = false
        consoleError = false
        connectionError = false
        dismissWindow(id: Self.windowID)
    }
}
