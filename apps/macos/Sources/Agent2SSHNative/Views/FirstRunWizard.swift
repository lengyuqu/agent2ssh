import AppKit
import SwiftUI

struct FirstRunFlow {
    enum Step: Int, CaseIterable {
        case welcome, service, importHosts, keys, webConsole

        var title: String {
            switch self {
            case .welcome: L("欢迎使用 Agent2SSH")
            case .service: L("本地服务")
            case .importHosts: L("导入主机")
            case .keys: L("SSH 密钥")
            case .webConsole: L("Web 控制台")
            }
        }

        var icon: String {
            switch self {
            case .welcome: "sparkles"
            case .service: "server.rack"
            case .importHosts: "square.and.arrow.down"
            case .keys: "key"
            case .webConsole: "globe"
            }
        }
    }

    private(set) var step = Step.welcome
    var atStart: Bool { step == Step.allCases.first }
    var atEnd: Bool { step == Step.allCases.last }

    mutating func advance() {
        if let next = Step(rawValue: step.rawValue + 1) { step = next }
    }

    mutating func back() {
        if let previous = Step(rawValue: step.rawValue - 1) { step = previous }
    }
}

struct FirstRunWizard: View {
    static let windowID = "first-run-wizard"

    private enum ImportSource: String, Identifiable {
        case ssh, netcatty
        var id: Self { self }
    }

    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openSettings) private var openSettings
    let workspace: Workspace
    @State private var flow = FirstRunFlow()
    @State private var importSource: ImportSource?
    @State private var consoleError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(flow.step.title, systemImage: flow.step.icon).font(.title2)
                .accessibilityIdentifier("first-run-step")
            Text(L("第 \(flow.step.rawValue + 1) 步，共 \(FirstRunFlow.Step.allCases.count) 步"))
                .foregroundStyle(.secondary)
            stepContents
            Spacer(minLength: 8)
            Divider()
            HStack {
                Button(L("稍后再说")) { close() }
                    .accessibilityIdentifier("first-run-later")
                Spacer()
                Button(L("返回")) { flow.back() }
                    .disabled(flow.atStart)
                    .accessibilityIdentifier("first-run-back")
                if !flow.atStart && !flow.atEnd {
                    Button(L("跳过此步")) { flow.advance() }
                        .accessibilityIdentifier("first-run-skip-step")
                }
                Button(flow.atEnd ? L("完成") : L("继续")) {
                    if flow.atEnd { close() } else { flow.advance() }
                }
                .accessibilityIdentifier("first-run-next")
            }
        }
        .padding(24)
        .frame(minWidth: 500, minHeight: 345, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("first-run-wizard")
        .sheet(item: $importSource) { source in
            switch source {
            case .ssh: HostImportSheet(workspace: workspace, revision: workspace.hostRevision)
            case .netcatty: NetcattyImportSheet(workspace: workspace, revision: workspace.hostRevision)
            }
        }
    }

    @ViewBuilder private var stepContents: some View {
        switch flow.step {
        case .welcome:
            if workspace.hostsLoaded, !workspace.hosts.isEmpty {
                Text(L("现有主机已可使用。你可以查看设置步骤，也可以直接返回终端。"))
            } else {
                Text(L("先检查本地服务，再按需导入 SSH 主机、管理密钥或打开 Web 控制台。"))
            }
        case .service:
            Label(workspace.available ? L("本地服务已连接") : L("本地服务未连接"),
                  systemImage: workspace.available ? "checkmark.circle" : "wifi.slash")
                .accessibilityIdentifier("first-run-service-state")
            Text(workspace.status).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(L("重新发现")) { Task { await workspace.rediscoverDaemon() } }
                    .disabled(workspace.lifecycleBusy)
                    .accessibilityIdentifier("first-run-discover")
                Button(L("启动本地服务")) { Task { await workspace.startLocalDaemon() } }
                    .disabled(workspace.available || workspace.lifecycleBusy)
                    .accessibilityIdentifier("first-run-start")
                if workspace.lifecycleBusy { ProgressView().controlSize(.small) }
            }
            if let notice = workspace.lifecycleError ?? workspace.lifecycleNotice {
                Text(notice).foregroundStyle(.secondary)
            }
        case .importHosts:
            Text(L("从 OpenSSH 配置或 Netcatty 备份预览主机，确认后导入。"))
            HStack {
                Button(L("导入 SSH 配置")) { importSource = .ssh }
                    .disabled(!workspace.canImportHosts)
                    .accessibilityIdentifier("first-run-import-ssh")
                Button(L("导入 Netcatty 备份")) { importSource = .netcatty }
                    .disabled(!workspace.canImportNetcatty)
                    .accessibilityIdentifier("first-run-import-netcatty")
            }
            if let note = featureNote(workspace.canImportHosts && workspace.canImportNetcatty) {
                Text(note).foregroundStyle(.secondary)
            }
        case .keys:
            Text(L("在 SSH 密钥设置中查看或生成受管密钥，然后可在主机表单里引用。"))
            Button(L("打开 SSH 密钥设置")) {
                workspace.settingsSection = .keys
                openSettings()
            }
            .disabled(!workspace.canManageKeys)
            .accessibilityIdentifier("first-run-keys")
            if let note = featureNote(workspace.canManageKeys) {
                Text(note).foregroundStyle(.secondary)
            }
        case .webConsole:
            Text(L("在默认浏览器打开本地 Web 控制台。"))
            if let address = workspace.consoleAddress {
                Text(address).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            Button(L("打开 Web 控制台")) {
                guard let url = workspace.consoleURL else { return }
                consoleError = !NSWorkspace.shared.open(url)
            }
            .disabled(!workspace.available || workspace.consoleURL == nil)
            .accessibilityIdentifier("first-run-console")
            if consoleError { Text(L("无法打开 Web 控制台。")).foregroundStyle(.orange) }
            else if !workspace.available { Text(L("请先连接本地服务。")).foregroundStyle(.secondary) }
        }
    }

    private func featureNote(_ supported: Bool) -> String? {
        if !workspace.available { return L("请先连接本地服务。") }
        return supported ? nil : L("当前 daemon 缺少部分所需能力。你可以跳过，或更新后再打开向导。")
    }

    private func close() {
        flow = FirstRunFlow()
        consoleError = false
        dismissWindow(id: Self.windowID)
    }
}
