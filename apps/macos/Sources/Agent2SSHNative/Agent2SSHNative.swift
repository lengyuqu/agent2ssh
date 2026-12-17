import AppKit
import SwiftUI

@main
struct Agent2SSHNativeApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var app

    var body: some Scene {
        Window("Agent2SSH Native", id: "main") {
            MainWindow(workspace: app.workspace)
                .frame(minWidth: 950, minHeight: 500)
                .background(WindowCloseHook(workspace: app.workspace))
                .task { app.workspace.start() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    app.workspace.refresh()
                }
        }
        .defaultSize(width: 1_190, height: 680)
        .commands { ConsoleCommands() }
        Settings { SettingsView(workspace: app.workspace) }
    }
}

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate {
    let workspace = Workspace()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { workspace.stop() }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard TerminalClosePrompt.confirm(workspace.tabs.live, quitting: true) else { return .terminateCancel }
        workspace.tabs.endAll()
        return .terminateNow
    }
}

private enum ConsolePage: String, CaseIterable, Identifiable {
    case terminal, activity, audit, credentials
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .terminal: "终端"
        case .activity: "活动"
        case .audit: "审计"
        case .credentials: "凭据"
        }
    }
    var icon: String {
        switch self {
        case .terminal: "terminal"
        case .activity: "list.bullet"
        case .audit: "doc.text.magnifyingglass"
        case .credentials: "lock"
        }
    }
}

private struct MainWindow: View {
    let workspace: Workspace
    @State private var page = ConsolePage.terminal
    @State private var hostAction: HostAction?
    @State private var sidebarVisible = true
    @State private var approvalsVisible = false
    @State private var autoOpened = false
    @State private var gateMenu = false
    @State private var gateReason = ""

    private var promptPollingRevision: UUID? {
        guard workspace.credentials.supported, page == .credentials || workspace.authenticating else { return nil }
        return workspace.credentials.revision
    }

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                if sidebarVisible {
                    HostSidebar(workspace: workspace, action: $hostAction, open: open)
                        .frame(minWidth: 210, idealWidth: 246, maxWidth: 330)
                }
                ZStack {
                    TerminalPage(workspace: workspace, action: $hostAction, open: open,
                                 search: searchHosts, newTab: newTab)
                        .opacity(page == .terminal ? 1 : 0)
                        .allowsHitTesting(page == .terminal)
                        .accessibilityHidden(page != .terminal)
                    switch page {
                    case .terminal: EmptyView()
                    case .activity: ActivityView(review: workspace.review, online: workspace.eventStreamOnline)
                    case .audit: AuditView(workspace: workspace)
                    case .credentials: CredentialsView(workspace: workspace)
                    }
                }
                .frame(minWidth: 445, maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                if approvalsVisible {
                    ApprovalPanel(workspace: workspace)
                        .frame(minWidth: 260, idealWidth: 305, maxWidth: 380)
                }
            }
            Divider()
            footer
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("主机侧栏", systemImage: "sidebar.left") { sidebarVisible.toggle() }
                    .help("显示或隐藏主机侧栏").accessibilityIdentifier("toggle-hosts")
            }
            ToolbarItem(placement: .principal) { navigation }
            ToolbarItemGroup {
                Button { toggleApprovals() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: approvalsVisible ? "sidebar.right" : "checkmark.shield")
                        Text("审批")
                        if !workspace.approvals.isEmpty {
                            Text(workspace.approvals.count.formatted()).font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(.orange, in: Capsule())
                        }
                    }
                }
                .help("审批请求与最近处理记录").accessibilityIdentifier("toggle-approvals")
                Button("刷新", systemImage: "arrow.clockwise") { workspace.retry() }
                    .disabled(workspace.discovering)
                    .help("刷新服务状态、主机与待审批请求")
                    .accessibilityIdentifier("refresh")
                gateControl
                SettingsLink {
                    Label("设置", systemImage: "gearshape")
                }
                .help("打开设置")
                .accessibilityIdentifier("open-settings")
            }
        }
        .focusedSceneValue(\.consoleActions, ConsoleActions(
            search: searchHosts, newTab: newTab, cycle: cycle, jump: jump,
            toggleSidebar: { sidebarVisible.toggle() }, toggleApprovals: toggleApprovals,
            split: { workspace.splitTerminal($0) }, canSplit: { workspace.canSplit($0) },
            cyclePane: { workspace.selectPane($0) },
            paneCount: page == .terminal ? workspace.tabs.currentTab?.sessions.count ?? 0 : 0,
            count: workspace.tabs.tabs.count
        ))
        .sheet(item: $hostAction) { item in
            switch item {
            case .create: HostEditor(workspace: workspace, original: nil)
            case let .edit(host): HostEditor(workspace: workspace, original: host)
            case let .delete(host): HostDeleteSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            case .importConfig: HostImportSheet(workspace: workspace, revision: workspace.hostRevision)
            case let .fingerprint(host): HostFingerprintSheet(workspace: workspace, host: host, revision: workspace.hostRevision)
            }
        }
        .onChange(of: workspace.hostRevision) { _, _ in hostAction = nil }
        .onChange(of: workspace.approvals.map(\.id), initial: true) { previous, pending in
            if pending.isEmpty && autoOpened {
                approvalsVisible = false
                autoOpened = false
            } else if !approvalsVisible && !Set(pending).isSubset(of: previous) {
                approvalsVisible = true
                autoOpened = true
            }
        }
        .task(id: promptPollingRevision) {
            if promptPollingRevision != nil { await workspace.credentials.pollPrompts() }
        }
        .onChange(of: page) { _, current in
            workspace.tabs.displayed = current == .terminal
            if current == .terminal { workspace.terminal?.focus() }
        }
    }

    private var navigation: some View {
        HStack(spacing: 3) {
            ForEach(ConsolePage.allCases) { destination in
                Button {
                    page = destination
                    if destination == .terminal { workspace.terminal?.focus() }
                } label: {
                    HStack(spacing: 4) {
                        Label(destination.title, systemImage: destination.icon)
                            .labelStyle(.titleAndIcon)
                        if destination == .credentials {
                            let count = workspace.credentials.pending.filter {
                                workspace.credentials.answerStates[$0.nonce] == nil
                            }.count
                            if count > 0 { Text(count, format: .number).monospacedDigit() }
                        }
                    }
                    .font(.body.weight(page == destination ? .semibold : .regular))
                    .foregroundStyle(page == destination ? Color.primary : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(page == destination ? Color.primary.opacity(0.09) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(page == destination ? [.isSelected] : [])
                .accessibilityIdentifier("page-\(destination.id)")
            }
        }.fixedSize()
    }

    private func toggleApprovals() {
        approvalsVisible.toggle()
        autoOpened = false
    }

    private func searchHosts() {
        sidebarVisible = true
        Task { @MainActor in
            await Task.yield()
            workspace.searchFocus = UUID()
        }
    }

    private func open(_ host: String, _ newTab: Bool) {
        page = .terminal
        workspace.tabs.displayed = true
        workspace.openTerminal(for: host, newTab: newTab)
    }

    private func newTab() {
        if let current = workspace.terminal {
            guard workspace.hosts.contains(where: current.matches) else { searchHosts(); return }
            open(current.host, true)
        } else if let name = workspace.selected {
            open(name, true)
        } else {
            searchHosts()
        }
    }

    private func cycle(_ offset: Int) {
        if let tab = workspace.tabs.neighbor(offset) {
            page = .terminal
            workspace.tabs.displayed = true
            workspace.selectTab(tab)
        }
    }

    private func jump(_ index: Int) {
        let tabs = workspace.tabs.tabs
        guard tabs.indices.contains(index) else { return }
        page = .terminal
        workspace.tabs.displayed = true
        workspace.selectTab(tabs[index])
    }

    private var gateControl: some View {
        Button {
            gateReason = ""
            gateMenu.toggle()
        } label: {
            Label(workspace.gate?.paused == true ? "已暂停" : "执行控制",
                  systemImage: workspace.gate?.paused == true ? "pause.circle.fill" : "play.circle")
        }
        .disabled(!workspace.available || workspace.gate == nil || workspace.gateChanging)
        .accessibilityIdentifier("gate-control")
        .popover(isPresented: $gateMenu, arrowEdge: .bottom) {
            if let gate = workspace.gate {
                VStack(alignment: .leading, spacing: 11) {
                    Label(gate.paused ? "执行已暂停" : "允许执行",
                          systemImage: gate.paused ? "pause.circle" : "play.circle")
                        .font(.headline)
                    Text(gate.paused ? "恢复后，新的请求将继续遵循当前执行策略。"
                         : "暂停将阻止受执行开关管控的新请求。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if let reason = gate.reason { Text(reason).textSelection(.enabled) }
                    TextField("原因（可选）", text: $gateReason)
                        .accessibilityIdentifier("gate-reason")
                    HStack {
                        Spacer()
                        Button(gate.paused ? "恢复执行" : "暂停执行") {
                            let reason = gateReason.trimmingCharacters(in: .whitespacesAndNewlines)
                            workspace.setGate(paused: !gate.paused, reason: reason.isEmpty ? nil : reason)
                            gateMenu = false
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier(gate.paused ? "gate-resume" : "gate-pause")
                    }
                }
                .padding(15)
                .frame(width: 295)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let failure = workspace.actionError ?? workspace.refreshError {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .help(failure)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("action-error")
            } else if let notice = workspace.actionNotice {
                Text(notice).accessibilityIdentifier("action-notice")
            }
            HStack(spacing: 12) {
                if let session = workspace.terminal {
                    Button {
                        page = .terminal
                        workspace.selectTerminal(session)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "terminal")
                            Text(session.title).fontWeight(.semibold).accessibilityIdentifier("terminal-host")
                            Text(session.address).monospaced().truncationMode(.middle)
                            Text(session.status).foregroundStyle(.secondary).accessibilityIdentifier("terminal-status")
                        }
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help(([session.address, session.terminalId, session.fingerprintSha256].compactMap { $0 }).joined(separator: " · "))
                    .accessibilityIdentifier("return-terminal")
                    if session.recordingId != nil && !session.isClosed {
                        Label("录制中", systemImage: "record.circle").foregroundStyle(.red)
                    }
                }
                Spacer(minLength: 5)
                HStack(spacing: 6) {
                    Circle().fill(workspace.available && workspace.eventStreamOnline ? Color.green : .orange)
                        .frame(width: 7, height: 7)
                    Text(workspace.available ? "本地服务已连接" : workspace.status)
                        .lineLimit(1).help(workspace.status)
                        .accessibilityIdentifier("daemon-status")
                    if !workspace.eventStreamOnline {
                        Label("事件离线", systemImage: "wifi.slash")
                            .foregroundStyle(.orange)
                            .help(workspace.eventError ?? "事件订阅正在重连")
                            .accessibilityIdentifier("events-status")
                    }
                }
                .help(workspace.status + (workspace.syncedAt.map { " · 同步于 \($0.formatted(date: .omitted, time: .standard))" } ?? ""))
                if let gate = workspace.gate {
                    Label(gate.paused ? "执行已暂停" : "允许执行", systemImage: gate.paused ? "pause.fill" : "play.fill")
                        .foregroundStyle(gate.paused ? .orange : .secondary)
                        .help([gate.updatedBy, gate.reason].compactMap { $0 }.joined(separator: " · "))
                        .accessibilityIdentifier("gate-status")
                }
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 7)
        .padding(.horizontal, 12)
    }

}

private struct SettingsView: View {
    let workspace: Workspace

    private var needsManagementUpdate: Bool {
        workspace.available && ![
            workspace.canWriteHosts, workspace.canImportHosts, workspace.canCheckFingerprint,
            workspace.canManageKeys, workspace.canCachePassphrase, workspace.canWriteGroups,
            workspace.canWriteProxies, workspace.canDeleteKeys, workspace.canImportTrust,
            workspace.canForgetSystemTrust, workspace.credentials.supported,
            workspace.credentials.canChangePassword,
        ].allSatisfy { $0 }
    }

    var body: some View {
        TabView {
            Form {
                LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                LabeledContent("本地 daemon", value: workspace.status)
                if needsManagementUpdate {
                    Label("使用缺少的管理功能前，请手动更新 daemon。重启 daemon 会中断活动终端、保持连接和转发，待审批请求也需先处理。",
                          systemImage: "info.circle")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("daemon-upgrade-guidance")
                }
                if let settings = try? DaemonSettings() {
                    LabeledContent("服务地址", value: settings.address)
                    LabeledContent("配置目录", value: settings.directory.path)
                }
            }
            .textSelection(.enabled)
            .padding(20)
            .tabItem { Label("诊断", systemImage: "info.circle") }
            if workspace.canManageKeys {
                ManagedKeysView(workspace: workspace)
                    .tabItem { Label("SSH 密钥", systemImage: "key") }
            }
            if workspace.canWriteGroups {
                ConnectionSettingsView(workspace: workspace, isProxy: false, revision: workspace.hostRevision)
                    .id("groups-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("主机分组", systemImage: "folder") }
            }
            if workspace.canWriteProxies {
                ConnectionSettingsView(workspace: workspace, isProxy: true, revision: workspace.hostRevision)
                    .id("proxies-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("代理", systemImage: "network") }
            }
            if workspace.canImportTrust || workspace.canForgetSystemTrust {
                TrustSettingsView(workspace: workspace, revision: workspace.hostRevision)
                    .id("trust-\(workspace.hostRevision?.uuidString ?? "")")
                    .tabItem { Label("SSH 信任", systemImage: "checkmark.shield") }
            }
        }
        .frame(width: 590, height: workspace.canManageKeys || workspace.canWriteGroups || workspace.canWriteProxies
               || workspace.canImportTrust || workspace.canForgetSystemTrust ? 475 : 240)
    }
}
