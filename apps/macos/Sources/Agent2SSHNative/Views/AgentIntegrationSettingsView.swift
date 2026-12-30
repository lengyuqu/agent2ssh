import AppKit
import SwiftUI

private enum AgentIntegrationSection: String, CaseIterable {
    case mcp, cli, skills

    var title: String {
        switch self {
        case .mcp: L("MCP 客户端")
        case .cli: L("命令行工具")
        case .skills: "Skills"
        }
    }
}

struct McpClientPresentation {
    let visible: [McpClient]
    let collapsed: [McpClient]
    let isSearching: Bool

    init(clients: [McpClient], query: String, uncertain: Set<String>) {
        let words = query.split(whereSeparator: \.isWhitespace)
        isSearching = !words.isEmpty
        let matching = clients.filter { client in
            let name = "\(client.name) \(client.id)"
            return words.allSatisfy {
                name.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
        }
        func rank(_ client: McpClient) -> Int {
            if uncertain.contains(client.id) { return 0 }
            switch client.state {
            case .needsRebind: return 0
            case .configured: return 1
            case .detectedNotConfigured: return 2
            case .notDetected: return 3
            }
        }
        let ordered = matching.sorted { lhs, rhs in
            let (left, right) = (rank(lhs), rank(rhs))
            if left != right { return left < right }
            let names = lhs.name.localizedStandardCompare(rhs.name)
            return names == .orderedSame ? lhs.id < rhs.id : names == .orderedAscending
        }

        if isSearching {
            visible = ordered
            collapsed = []
        } else {
            visible = ordered.filter { rank($0) < 3 }
            collapsed = ordered.filter { rank($0) == 3 }
        }
    }
}

/// Settings → Agent 集成: MCP clients, the CLI on `PATH`, and Agent Skills.
///
/// One page, three sections, three independent states. The page never hides a
/// section because another one failed: each says its own availability, because
/// "this daemon lacks `cli.path`" and "this token is not admin" and "nothing is
/// installed" all look identical if a section just renders empty.
///
/// Nothing here writes a config file, a shell profile or a Skill. Every mutation
/// goes through the daemon; this view only names the target and confirms.
struct AgentIntegrationSettingsView: View {
    let workspace: Workspace
    @Environment(\.settingsLocation) private var location
    @State private var section: AgentIntegrationSection = .mcp
    @State private var clientQuery = ""
    @State private var showUndetected = false
    @State private var confirm: IntegrationConfirmation?
    @State private var copied: String?
    @State private var copiedCommand: String?
    @State private var includeReport = false
    @State private var promptNotice: String?
    @State private var forget: (row: GuidedSetup.Report, instance: UUID)?

    private var store: AgentIntegrationStore { workspace.integrations }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(AgentIntegrationSection.allCases, id: \.self) { item in
                    Button(item.title) { section = item }
                        .tint(section == item ? .accentColor : nil)
                        .accessibilityAddTraits(section == item ? .isSelected : [])
                        .accessibilityIdentifier("integration-jump-\(item.rawValue)")
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Form {
                if let notice = store.confirmationNotice {
                    Section {
                        Label(notice, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("integration-invalidated-notice")
                    }
                }
                if section != .cli && store.supportsGuided { guidedSection }
                switch section {
                case .mcp:
                    mcpSection
                    Section { McpToolGroupsHelp() }
                case .cli:
                    cliSection
                case .skills:
                    skillsSection
                }
            }
            .formStyle(.grouped)
            .id(section)
        }
        .padding(4)
        .onChange(of: location, initial: true) { _, request in
            if let request, let target = AgentIntegrationSection(rawValue: request.target.rawValue) {
                section = target
            }
        }
        .task(id: store.instanceToken) {
            // A new daemon instance re-reads its own real state; a confirmation
            // from the previous instance is dismissed, never auto-resubmitted.
            if confirm != nil { confirm = nil }
            await store.refreshAll()
        }
        .onChange(of: store.instanceToken) { _, _ in
            // UI layer guard: close the old dialog immediately. Model layer
            // `IntegrationConfirmation.run` independently rejects the old plan.
            confirm = nil
            forget = nil
            includeReport = false
            promptNotice = nil
        }
        .onChange(of: section) { _, _ in promptNotice = nil }
        .onChange(of: includeReport) { _, _ in promptNotice = nil }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
            presenting: confirm) { item in
            Button(item.confirmTitle, role: item.isDestructive ? .destructive : nil) {
                confirm = nil
                Task { await item.run(store) }
            }
            .accessibilityIdentifier("integration-confirm")
            Button(L("取消"), role: .cancel) { confirm = nil }
                .accessibilityIdentifier("integration-cancel")
        } message: { item in
            Text(item.message)
        }
    }

    private var guidedSection: some View {
        Section {
            Text(L("把提示词粘贴给本机 Agent，无需在下方列表中选择客户端。"))
                .font(.callout).foregroundStyle(.secondary)
            if let setup = store.guided {
                HStack {
                    Button(section == .mcp ? L("复制 MCP 提示词") : L("复制 Skill 提示词")) {
                        copyPrompt(setup.prompts, section == .mcp ? setup.prompts.mcp : setup.prompts.skill)
                    }
                    .accessibilityIdentifier("guided-copy")
                    Button(L("复制 MCP + Skill 提示词")) {
                        copyPrompt(setup.prompts, setup.prompts.both)
                    }
                    .accessibilityIdentifier("guided-copy-both")
                }
                Toggle(L("请 Agent 在本机回报接入结果"), isOn: $includeReport)
                    .accessibilityIdentifier("guided-report-opt-in")
                if let notice = promptNotice { Text(notice).font(.caption) }
                if let error = setup.reportError {
                    Text(error).foregroundStyle(.orange)
                } else if !setup.reports.isEmpty {
                    Text(L("以下为 Agent 自报结果，未经本应用核验。")).font(.caption)
                    ForEach(setup.reports, id: \.receipt) { row in
                        HStack {
                            Text(row.summary).textSelection(.enabled)
                            Spacer()
                            Button(L("忘记记录")) { forget = (row, store.instanceToken) }
                        }
                    }
                } else {
                    Text(L("暂无回报。Agent 完成后可刷新查看。")).font(.caption)
                }
            }
            if let error = store.guidedError { Text(error).foregroundStyle(.orange) }
        } header: {
            HStack {
                Text(L("让 Agent 自行接入"))
                Spacer()
                Button(L("刷新回报")) {
                    promptNotice = nil
                    Task { await store.refreshGuided() }
                }
                .accessibilityIdentifier("guided-refresh")
            }
        }
        .disabled(store.guidedBusy)
        .confirmationDialog(L("忘记这条自报记录？"), isPresented: Binding(
            get: { forget != nil }, set: { if !$0 { forget = nil } }),
            presenting: forget) { plan in
            Button(L("忘记记录"), role: .destructive) {
                Task { await store.forgetReport(plan.row, instance: plan.instance) }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { plan in
            Text(plan.row.summary + "\n" + L("只删除本机记录，保留客户端配置和已安装的 Skill。"))
        }
    }

    private func copyPrompt(_ prompts: GuidedSetup.Prompts, _ text: String) {
        NSPasteboard.general.clearContents()
        let value = prompts.compose(text, withReport: includeReport)
        promptNotice = NSPasteboard.general.setString(value, forType: .string)
            ? L("已复制提示词，请粘贴给本机 Agent。") : L("复制提示词失败")
    }

    // MARK: - MCP

    private var mcpSection: some View {
        let clients = McpClientPresentation(
            clients: store.mcpClients, query: clientQuery, uncertain: Set(store.mcpUncertain.keys))
        return Section {
            availabilityLine(store.mcpAvailability, "mcp")
            if let error = store.mcpError {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("mcp-error")
            }
            if !store.mcpClients.isEmpty {
                TextField(L("搜索 MCP 客户端"), text: $clientQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("mcp-search")
            }
            if store.mcpLoading && store.mcpClients.isEmpty {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("正在读取客户端…")) }
            }
            ForEach(clients.visible) { client in
                mcpRow(client)
            }
            if !clients.collapsed.isEmpty {
                DisclosureGroup(isExpanded: $showUndetected) {
                    ForEach(clients.collapsed) { client in
                        mcpRow(client)
                    }
                } label: {
                    Text(L("未检测到安装（\(clients.collapsed.count)）"))
                }
                .accessibilityIdentifier("mcp-undetected")
            }
            if clients.isSearching, !store.mcpClients.isEmpty, clients.visible.isEmpty {
                Text(L("没有匹配的 MCP 客户端"))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("mcp-search-empty")
            }
            if store.mcpClients.isEmpty, store.mcpAvailability.isReady, !store.mcpLoading {
                Text(L("daemon 没有返回任何客户端。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                Text(L("MCP 客户端"))
                Spacer()
                Button(L("刷新")) { Task { await store.refreshMcp() } }
                    .font(.caption)
                    .disabled(store.mcpLoading)
                    .accessibilityIdentifier("mcp-refresh")
            }
        } footer: {
            Text(L("把 agent2ssh 注册为这些客户端的 MCP 服务。配置由 daemon 写入客户端自己的配置文件，本应用不直接编辑任何文件，也不会显示绑定密钥。重新绑定会替换旧的绑定，需要该客户端重新加载配置。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func mcpRow(_ client: McpClient) -> some View {
        let busy = store.mcpBusy == client.id
        let uncertain = store.mcpUncertain[client.id]
        let needsAttention = client.state.isTrouble || uncertain != nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: needsAttention ? "exclamationmark.triangle.fill"
                      : (client.configured ? "checkmark.circle.fill" : "circle.dashed"))
                    .foregroundStyle(needsAttention ? .orange
                                     : (client.configured ? .green : .secondary))
                    .font(.caption)
                Text(client.name).font(.callout.weight(.medium))
                Text(client.state.title)
                    .font(.caption2)
                    .foregroundStyle(needsAttention ? .orange : .secondary)
                    .accessibilityIdentifier("mcp-state-\(client.id)")
                if client.configured && !client.detected {
                    Text(L("未检测到安装")).font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                if busy {
                    ProgressView().controlSize(.mini)
                    Text(store.mcpBusyAction == .rebind ? L("重绑中…") : L("写入中…"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let uncertain {
                Text(uncertain).font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier("mcp-uncertain-\(client.id)")
            }
            HStack(spacing: 8) {
                if client.configured {
                    Button(L("重新绑定…")) {
                        confirm = .mcp(.rebind, client, store: store)
                    }
                    .disabled(busy || store.mcpBusy != nil)
                    .accessibilityIdentifier("mcp-rebind-\(client.id)")
                    Button(L("更新配置")) {
                        Task { await store.performMcp(.configure, on: client) }
                    }
                    .disabled(busy || store.mcpBusy != nil)
                    .accessibilityIdentifier("mcp-update-\(client.id)")
                    Button(L("卸载…"), role: .destructive) {
                        confirm = .mcp(.uninstall, client, store: store)
                    }
                    .disabled(busy || store.mcpBusy != nil)
                    .accessibilityIdentifier("mcp-uninstall-\(client.id)")
                } else if client.canConfigure {
                    Button(L("配置 MCP")) {
                        confirm = .mcp(.configure, client, store: store)
                    }
                    .disabled(store.mcpBusy != nil)
                    .accessibilityIdentifier("mcp-configure-\(client.id)")
                }
                Button {
                    copy(client)
                } label: {
                    Label(L("复制命令"), systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("mcp-copy-\(client.id)")
                .help(L("复制一条可直接运行的注册命令（使用本应用包内的 agent2ssh，无需先加入 PATH，不含任何密钥）"))
                Spacer(minLength: 0)
            }
            .font(.caption)
            mcpDetails(client)
            if copied == client.id, let command = copiedCommand {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("已复制注册命令（使用本应用包内的 agent2ssh，无需先加入 PATH）。它不含绑定密钥，运行时由 daemon 完成绑定。"))
                    Text(command)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("mcp-copied-command-\(client.id)")
                }
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("mcp-copied-\(client.id)")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mcp-row-\(client.id)")
    }

    private func mcpDetails(_ client: McpClient) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent(L("配置")) {
                    Text(client.configPath)
                        .font(.caption2.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("mcp-config-path-\(client.id)")
                }
                if let backup = client.backupPath {
                    LabeledContent(L("备份")) {
                        Text(backup).font(.caption2.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("mcp-backup-\(client.id)")
                    }
                    Text(L("手动恢复时，请先保留当前配置，再用备份替换配置文件并重新加载客户端。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(L("没有备份（配置在首次写入前不存在）。"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("mcp-no-backup-\(client.id)")
                }
            }
            .padding(.vertical, 4)
        } label: {
            Text(L("配置路径与备份")).font(.caption)
        }
        .accessibilityIdentifier("mcp-details-\(client.id)")
    }

    /// Copy a registration command. Deliberately **not** a copy of the config file:
    /// that file can carry the binding token, and a clipboard is not a safe place
    /// for it.
    private func copy(_ client: McpClient) {
        let command = AgentIntegrationClipboard.copyRegistration(
            clientId: client.id, cliPath: cliExecutablePath, to: .general)
        copied = client.id
        copiedCommand = command
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.5))
            if copied == client.id {
                copied = nil
                copiedCommand = nil
            }
        }
    }

    /// The bundled CLI path. It is quoted before being placed in the copied
    /// command, so an installation path containing spaces still executes.
    private var cliExecutablePath: String {
        if let settings = try? DaemonSettings() { return settings.cli.path }
        if let override = ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_CLI"],
           !override.isEmpty {
            return URL(fileURLWithPath: override).standardizedFileURL.path
        }
        return Bundle.main.bundleURL.appending(path: "Contents/Helpers/agent2ssh").path
    }

    // MARK: - CLI PATH

    private var cliSection: some View {
        Section {
            availabilityLine(store.cliAvailability, "cli")
            if let state = store.cliPath {
                HStack(spacing: 6) {
                    Image(systemName: state.installed ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(state.installed ? .green : .secondary).font(.caption)
                    Text(state.installed ? L("已加入 PATH") : L("未加入 PATH"))
                        .accessibilityIdentifier("cli-path-state")
                    if store.cliBusy { ProgressView().controlSize(.mini) }
                    Spacer(minLength: 4)
                }
                LabeledContent(L("目录")) {
                    Text(state.pathEntry).font(.caption2.monospaced())
                        .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        .accessibilityIdentifier("cli-path-entry")
                }
                LabeledContent(L("shell 配置")) {
                    Text(state.shellConfigPath).font(.caption2.monospaced())
                        .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        .accessibilityIdentifier("cli-shell-config")
                }
                if let backup = state.backupPath {
                    LabeledContent(L("备份")) {
                        Text(backup).font(.caption2.monospaced()).textSelection(.enabled)
                            .lineLimit(2).truncationMode(.middle)
                    }
                }
                if state.needsRestart {
                    Label(L("配置文件已更新。已经打开的终端不会自动获得新的 PATH，请重新打开终端。"),
                          systemImage: "terminal")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("cli-needs-restart")
                }
                if store.cliUncertain {
                    Label(L("上一次操作结果未确认，请刷新核对。没有自动重发。"),
                          systemImage: "questionmark.diamond")
                        .font(.caption).foregroundStyle(.orange)
                        .accessibilityIdentifier("cli-uncertain")
                }
                HStack(spacing: 8) {
                    if state.installed {
                        Button(L("从 PATH 移除…"), role: .destructive) {
                            confirm = .cliRemove(store.cliPath, store: store)
                        }
                        .disabled(store.cliBusy)
                        .accessibilityIdentifier("cli-remove")
                    } else {
                        Button(L("安装到 PATH…")) {
                            confirm = .cliInstall(store.cliPath, store: store)
                        }
                        .disabled(store.cliBusy)
                        .accessibilityIdentifier("cli-install")
                    }
                    Button(L("刷新")) { Task { await store.refreshCliPath() } }
                        .disabled(store.cliLoading)
                        .accessibilityIdentifier("cli-refresh")
                    Spacer(minLength: 0)
                }
                .font(.caption)
            }
            if let error = store.cliError {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("cli-error")
            }
        } header: {
            Text(L("命令行工具"))
        } footer: {
            Text(L("把一个目录加入 shell 的 PATH，让 `agent2ssh` 可以在终端里直接运行。写入由 daemon 完成，并会先备份原配置。移除可能恢复整个原始文件，从而覆盖之后对同一文件的手工修改。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Skills

    private var skillsSection: some View {
        Section {
            availabilityLine(store.skillsAvailability, "skills")
            if store.skillsLoading && store.skills.isEmpty {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("正在读取…")) }
            }
            ForEach(store.skills) { harness in
                skillRow(harness)
            }
            if store.skills.isEmpty, store.skillsAvailability.isReady, !store.skillsLoading {
                Text(L("daemon 没有返回任何 Skill 目标。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error = store.skillsError {
                Text(error).font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("skills-error")
            }
        } header: {
            HStack {
                Text("Skills")
                Spacer()
                Button(L("刷新")) { Task { await store.refreshSkills() } }
                    .font(.caption)
                    .disabled(store.skillsLoading)
                    .accessibilityIdentifier("skills-refresh")
            }
        } footer: {
            Text(L("把 Agent2SSH 的内置 Skill 安装到各 Agent 的 Skill 目录。文件集合与版本由 daemon 内置，本应用不会自行复制另一份内容。卸载只移除属于该 Skill 的文件。"))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func skillRow(_ harness: SkillHarness) -> some View {
        let busy = store.skillsBusy == harness.harnessId
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: harness.state == .updatable ? "arrow.down.circle.fill"
                      : (harness.installedVersion != nil ? "checkmark.circle.fill" : "circle.dashed"))
                    .foregroundStyle(harness.state == .updatable ? .orange
                                     : (harness.installedVersion != nil ? .green : .secondary))
                    .font(.caption)
                Text(harness.name).font(.callout.weight(.medium))
                Text(harness.state.title).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("skill-state-\(harness.harnessId)")
                Spacer(minLength: 4)
                if busy {
                    ProgressView().controlSize(.mini)
                    Text(store.skillsBusyAction == .install ? L("安装中…") : L("移除中…"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Text(L("内置版本 \(harness.bundledVersion)"))
                if let installed = harness.installedVersion {
                    Text(L("已安装 \(installed)"))
                }
            }
            .font(.caption2).foregroundStyle(.secondary)
            // `install_path` is a real answer or nothing: the daemon may not report
            // one for a harness it has not installed, and inventing a path would be
            // worse than saying so.
            if let path = harness.installPath {
                LabeledContent(L("安装目录")) {
                    Text(path).font(.caption2.monospaced()).textSelection(.enabled)
                        .lineLimit(2).truncationMode(.middle)
                        .accessibilityIdentifier("skill-path-\(harness.harnessId)")
                }
            } else {
                Text(L("daemon 未提供安装目录（尚未安装）。"))
                    .font(.caption2).foregroundStyle(.tertiary)
                    .accessibilityIdentifier("skill-no-path-\(harness.harnessId)")
            }
            if let uncertain = store.skillsUncertain[harness.harnessId] {
                Text(uncertain).font(.caption2).foregroundStyle(.orange)
                    .accessibilityIdentifier("skill-uncertain-\(harness.harnessId)")
            }
            HStack(spacing: 8) {
                if !harness.detected {
                    Text(L("未检测到该 Agent，无法安装。"))
                        .font(.caption2).foregroundStyle(.secondary)
                } else if harness.installedVersion == nil {
                    Button(L("安装…")) { confirm = .skill(.install, harness, store: store) }
                        .disabled(busy || store.skillsBusy != nil)
                        .accessibilityIdentifier("skill-install-\(harness.harnessId)")
                } else {
                    Button(harness.updatable ? L("更新到 \(harness.bundledVersion)…") : L("重新安装…")) {
                        confirm = .skill(.install, harness, store: store)
                    }
                    .disabled(busy || store.skillsBusy != nil)
                    .accessibilityIdentifier("skill-update-\(harness.harnessId)")
                    Button(L("卸载…"), role: .destructive) {
                        confirm = .skill(.uninstall, harness, store: store)
                    }
                    .disabled(busy || store.skillsBusy != nil)
                    .accessibilityIdentifier("skill-uninstall-\(harness.harnessId)")
                }
                Spacer(minLength: 0)
            }
            .font(.caption)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Shared

    @ViewBuilder private func availabilityLine(_ availability: IntegrationAvailability,
                                               _ id: String) -> some View {
        if let message = availability.message {
            Label(message, systemImage: availability == .unsupported
                  ? "questionmark.circle" : "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("integration-availability-\(id)")
        }
    }
}

/// One pending integration mutation, with the exact target named before anything
/// is written.
///
/// A confirmation is a **frozen plan**: it carries the daemon instance revision,
/// store generation, target snapshot and paths visible when it was raised. `run`
/// re-verifies all of them against the live store (and the daemon's current
/// state) before sending anything; switching instances can never redirect an old
/// plan to the new one.
struct IntegrationConfirmation: Identifiable {
    typealias Outcome = IntegrationOutcome

    enum Kind { case mcp(AgentIntegrationStore.McpAction, McpClient)
                case cliInstall(CliPathState?)
                case cliRemove(CliPathState?)
                case skill(AgentIntegrationStore.SkillAction, SkillHarness) }
    let id: UUID
    let kind: Kind
    let binding: AgentIntegrationStore.PlanBinding

    private init(kind: Kind, binding: AgentIntegrationStore.PlanBinding) {
        self.id = UUID()
        self.kind = kind
        self.binding = binding
    }

    @MainActor
    static func mcp(_ action: AgentIntegrationStore.McpAction, _ client: McpClient,
                    store: AgentIntegrationStore) -> Self {
        .init(kind: .mcp(action, client), binding: store.captureBindingForConfirmation())
    }
    @MainActor
    static func skill(_ action: AgentIntegrationStore.SkillAction, _ harness: SkillHarness,
                      store: AgentIntegrationStore) -> Self {
        .init(kind: .skill(action, harness), binding: store.captureBindingForConfirmation())
    }
    @MainActor
    static func cliInstall(_ state: CliPathState?, store: AgentIntegrationStore) -> Self {
        .init(kind: .cliInstall(state), binding: store.captureBindingForConfirmation())
    }
    @MainActor
    static func cliRemove(_ state: CliPathState?, store: AgentIntegrationStore) -> Self {
        .init(kind: .cliRemove(state), binding: store.captureBindingForConfirmation())
    }

    // An unbound confirmation has no instance identity to verify. It is kept only
    // for source compatibility with older callers and always refuses to write.
    @available(*, deprecated, message: "Use mcp(_:_:store:) so the confirmation is bound to a daemon instance")
    static func mcp(_ action: AgentIntegrationStore.McpAction, _ client: McpClient) -> Self {
        .init(kind: .mcp(action, client), binding: .unbound)
    }
    @available(*, deprecated, message: "Use skill(_:_:store:) so the confirmation is bound to a daemon instance")
    static func skill(_ action: AgentIntegrationStore.SkillAction, _ harness: SkillHarness) -> Self {
        .init(kind: .skill(action, harness), binding: .unbound)
    }
    @available(*, deprecated, message: "Use cliInstall(_:store:) so the confirmation is bound to a daemon instance")
    static func cliInstall(_ state: CliPathState?) -> Self {
        .init(kind: .cliInstall(state), binding: .unbound)
    }
    @available(*, deprecated, message: "Use cliRemove(_:store:) so the confirmation is bound to a daemon instance")
    static func cliRemove(_ state: CliPathState?) -> Self {
        .init(kind: .cliRemove(state), binding: .unbound)
    }

    var isDestructive: Bool {
        switch kind {
        case .mcp(.uninstall, _), .cliRemove, .skill(.uninstall, _): true
        default: false
        }
    }

    var title: String {
        switch kind {
        case .mcp(.configure, let client): L("配置 MCP：\(client.name)？")
        case .mcp(.rebind, let client): L("重新绑定：\(client.name)？")
        case .mcp(.uninstall, let client): L("卸载集成：\(client.name)？")
        case .cliInstall: L("把 agent2ssh 加入 PATH？")
        case .cliRemove: L("从 PATH 移除 agent2ssh？")
        case .skill(.install, let harness):
            harness.installedVersion == nil ? L("安装 Skill：\(harness.name)？")
                                            : L("更新 Skill：\(harness.name)？")
        case .skill(.uninstall, let harness): L("卸载 Skill：\(harness.name)？")
        }
    }

    var confirmTitle: String {
        switch kind {
        case .mcp(.configure, _): L("写入配置")
        case .mcp(.rebind, _): L("重新绑定")
        case .mcp(.uninstall, _): L("卸载集成")
        case .cliInstall: L("安装到 PATH")
        case .cliRemove: L("从 PATH 移除")
        case .skill(.install, _): L("安装")
        case .skill(.uninstall, _): L("卸载")
        }
    }

    var message: String {
        switch kind {
        case .mcp(let action, let client):
            var lines = [L("客户端：\(client.name)"), L("配置文件：\(client.configPath)")]
            if let backup = client.backupPath { lines.append(L("备份：\(backup)")) } else {
                lines.append(L("备份：无（配置在首次写入前不存在）"))
            }
            switch action {
            case .configure:
                lines.append("")
                lines.append(L("会在这个文件里写入 agent2ssh 的 MCP 服务条目，其他服务条目与已有内容保留。重复配置在健康状态下不会改变文件内容。"))
            case .rebind:
                lines.append("")
                lines.append(L("会替换现有的绑定：旧的绑定立即失效，该客户端需要用新配置重新加载。不会自动重启客户端。"))
            case .uninstall:
                lines.append("")
                lines.append(L("会移除 agent2ssh 的条目。如果 daemon 保留了备份，会恢复备份文件——这可能覆盖此后对该文件的其他修改。"))
            }
            lines.append("")
            lines.append(L("写入由 daemon 完成，本应用不直接编辑该文件，也不会显示绑定密钥。"))
            return lines.joined(separator: "\n")
        case .cliInstall(let path):
            return [L("目录：\(path?.pathEntry ?? L("由 daemon 决定"))"),
                    L("shell 配置：\(path?.shellConfigPath ?? L("由 daemon 决定"))"),
                    "",
                    L("daemon 会先备份原配置，再加入一行 PATH 设置。已经打开的终端不会立即生效，需要重新打开终端。")].joined(separator: "\n")
        case .cliRemove(let path):
            return [L("shell 配置：\(path?.shellConfigPath ?? L("由 daemon 决定"))"),
                    L("备份：\(path?.backupPath ?? L("无"))"),
                    "",
                    L("移除可能恢复整个原始备份文件，从而覆盖此后对该文件的任何手工修改。这一步不可撤销。")].joined(separator: "\n")
        case .skill(let action, let harness):
            var lines = [L("Agent：\(harness.name)"),
                         L("内置版本：\(harness.bundledVersion)")]
            if let installed = harness.installedVersion { lines.append(L("当前版本：\(installed)")) }
            if let path = harness.installPath { lines.append(L("安装目录：\(path)")) }
            else { lines.append(L("安装目录：由 daemon 决定（尚未安装，未提供路径）")) }
            lines.append("")
            lines.append(action == .install
                         ? L("会写入 daemon 内置的完整 Skill 文件集合。同版本重复安装不会改变内容。")
                         : L("只会移除属于该 Skill 的文件，目录中的其他文件保留。"))
            return lines.joined(separator: "\n")
        }
    }

    @MainActor @discardableResult
    func run(_ store: AgentIntegrationStore) async -> Outcome {
        await store.execute(self)
    }
}
