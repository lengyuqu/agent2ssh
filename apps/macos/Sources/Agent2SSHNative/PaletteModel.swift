import AppKit
import Foundation

enum PaletteGroup: String, CaseIterable, Identifiable, Comparable, Sendable {
    case pages, hosts, terminal, approvals, tools, settings, snippets, mcp, other

    var id: String { rawValue }
    var title: String {
        switch self {
        case .pages: L("页面")
        case .hosts: L("主机")
        case .terminal: L("终端标签与窗格")
        case .approvals: L("待审批")
        case .tools: L("工具与窗口")
        case .settings: L("设置")
        case .snippets: L("命令片段")
        case .mcp: L("MCP 工具")
        case .other: L("布局与操作")
        }
    }
    private var rank: Int {
        switch self {
        case .pages: 0
        case .hosts: 1
        case .terminal: 2
        case .approvals: 3
        case .tools: 4
        case .settings: 5
        case .snippets: 6
        case .mcp: 7
        case .other: 8
        }
    }
    static func < (lhs: PaletteGroup, rhs: PaletteGroup) -> Bool { lhs.rank < rhs.rank }
}

enum PaletteDestination: Equatable {
    case module(NavigationModule)
    case remote(RemotePaletteRequest)
    case page(ConsolePage)
    case activity(TunnelSection)
    case settings(SettingsSection)
    case webDavSync(WebDavPaletteRequest)
    case approvalReview(ApprovalReviewTab)
    case remoteServices
    case remoteVersionCheck(alias: String?)
    case monitor(ServiceMonitorSection)
    case hostConnect(String)
    case hostLocate(String)
    case hostContext(host: String, tab: HostContextTab)
    case selectSession(UUID)
    case approval(String)
    case approvalQueue
    case riskCheck(command: String?, host: String?)
    case fileProperties(host: String?, path: String?)
    case snippetRun(Snippet)
    case openExecution(host: String?)
    case openPlaybooks
    case openTopology
    case newHost
    case importConfig
    case newTunnel(host: String?)
    case independentFiles
    case openFiles
    case binaryFile(BinaryFileEntry, host: String?, path: String? = nil)
    case filePermissions(host: String?, path: String?)
    case orderedSFTPBatch(host: String?, checksumPath: String? = nil)
    case executionForm(ExecutionMode, host: String?)
    case jobs(SharedJobsSection, taskID: String? = nil)
    case session(SessionNavigation)
    case openBroadcast
    case insertSnippet(Snippet)
    case searchHosts
    case toggleSidebar
    case toggleApprovals
    case layoutPalette
    case layoutMode(LayoutMode)
    case newTab
    case localEnvironment(LocalTerminalChoice)
    case refreshLocalEnvironments(LocalTerminalMenuScope)
    case split(TerminalSplitDirection)
    case refresh
}

enum PaletteAvailability: Equatable {
    case enabled
    case disabled(String)

    var isEnabled: Bool { self == .enabled }
    var reason: String? {
        if case .disabled(let reason) = self { return reason }
        return nil
    }
}

/// A service-level action, independent of the selected SSH host.
struct WebDavPaletteRequest: Equatable, Sendable {
    static let remoteNotification = Notification.Name("Agent2SSH.webDavPalette")
    private let workspaceID: ObjectIdentifier
    private let instance: UUID
    private let revision: UUID?
    private let service: String?
    private let storeEpoch: UUID
    private let target: DesktopWebDavTarget?
    private let usesDataset: Bool
    private let datasetTarget: WebDavDatasetTarget?

    @MainActor
    init(_ workspace: Workspace) {
        workspaceID = ObjectIdentifier(workspace)
        instance = workspace.instanceToken
        revision = workspace.hostRevision
        service = workspace.remoteServiceName
        storeEpoch = workspace.webdav.epoch
        target = workspace.webdav.config.map(DesktopWebDavTarget.init)
        usesDataset = workspace.webdav.dataset.supported
        datasetTarget = workspace.webdav.dataset.config?.expectedTarget
    }

    @MainActor
    private func matchesService(_ workspace: Workspace) -> Bool {
        workspaceID == ObjectIdentifier(workspace) && instance == workspace.instanceToken
            && revision == workspace.hostRevision && service == workspace.remoteServiceName
            && storeEpoch == workspace.webdav.epoch && workspace.isPresentedService
    }

    @MainActor
    func availability(in workspace: Workspace) -> PaletteAvailability {
        guard matchesService(workspace), usesDataset == workspace.webdav.dataset.supported,
              usesDataset ? datasetTarget == workspace.webdav.dataset.config?.expectedTarget
                  : target == workspace.webdav.config.map(DesktopWebDavTarget.init) else {
            return .disabled(L("导航来源已变化，请重新选择。"))
        }
        guard workspace.available, revision != nil else {
            return .disabled(service == nil ? L("本地 daemon 离线或尚未就绪") : L("当前远程服务离线或尚未就绪。"))
        }
        if service != nil {
            guard workspace.remoteServiceSettingsAvailable else {
                return .disabled(workspace.remoteManagementUnavailableMessage)
            }
            guard workspace.remoteServiceSettingsTrusted else {
                return .disabled(L("此设置需要 HTTPS 或回环连接。"))
            }
            guard RemoteManagementDestination.settings(.webdav).isAvailable(in: workspace) else {
                return .disabled(L("当前服务不提供此模块"))
            }
        }
        guard workspace.configSync.pendingConfirmation == nil else {
            return .disabled(L("请先完成当前配置确认。"))
        }
        let store = workspace.webdav
        if usesDataset { return .enabled }
        if service != nil, store.config == nil, store.canConfirmRemoteTarget,
           !store.formDirty, !store.loading, store.busy == nil, store.pendingConfirmation == nil {
            return .enabled
        }
        if let reason = store.pushUnavailableReason { return .disabled(reason) }
        return .enabled
    }

    @MainActor
    func prepare(in workspace: Workspace) -> Bool {
        guard service == nil, availability(in: workspace).isEnabled else { return false }
        if usesDataset { workspace.webdav.dataset.requestPalettePreview() }
        else if !workspace.webdav.beginPush() { return false }
        workspace.settingsSection = .configSync
        return true
    }

    @MainActor
    func prepareRegistered(in workspace: Workspace, openSettings: @MainActor () -> Bool) async -> Bool {
        guard service != nil, availability(in: workspace).isEnabled else { return false }
        let store = workspace.webdav
        if usesDataset {
            guard openSettings() else { return false }
            store.dataset.requestPalettePreview()
            return true
        }
        await store.loadConfig(force: true)
        guard !Task.isCancelled, matchesService(workspace), store.loadError == nil,
              let current = store.config.map(DesktopWebDavTarget.init), target == nil || target == current
        else { return false }
        let refreshed = Self(workspace)
        guard refreshed.availability(in: workspace).isEnabled, openSettings() else { return false }
        return store.beginPush(registeredShortcut: refreshed)
    }

    @MainActor
    func canConfirmRegistered(in workspace: Workspace) -> Bool {
        service != nil && revision != nil && target != nil && matchesService(workspace)
            && target == workspace.webdav.config.map(DesktopWebDavTarget.init)
            && RemoteManagementDestination.settings(.webdav).isAvailable(in: workspace)
            && workspace.configSync.pendingConfirmation == nil
    }
}

struct PaletteCommand: Identifiable, Equatable {
    let id: String
    let group: PaletteGroup
    let title: String
    let detail: String
    let shortcut: String?
    let systemImage: String
    let keywords: [String]
    let availability: PaletteAvailability
    let destination: PaletteDestination

    var isEnabled: Bool { availability.isEnabled }
}

/// Pure filtering and keyboard state for the command palette, kept out of the
/// view so IME guards, selection stability and MCP lookup are testable.
enum PaletteSearch {
    static func mcpQuery(_ raw: String, directory: Bool) -> String? {
        if isMCPQuery(raw) { return raw }
        return directory ? ">" + raw : nil
    }

    static func isMCPQuery(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
    }

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func mcpTerm(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(">") else { return "" }
        return trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func haystack(_ command: PaletteCommand) -> String {
        ([command.title, command.detail, command.group.title, command.shortcut ?? ""] + command.keywords)
            .joined(separator: " ")
            .lowercased()
    }

    /// Keep the same group order as the rendered list, including for an empty
    /// query. Rank title matches within each group so arrow keys follow rows.
    static func filter(_ commands: [PaletteCommand], query: String) -> [PaletteCommand] {
        let tokens = normalized(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            let groups = Dictionary(grouping: commands, by: \.group)
            return PaletteGroup.allCases.flatMap { groups[$0] ?? [] }
        }
        var scored: [(Int, Int, PaletteCommand)] = []
        for (index, command) in commands.enumerated() {
            let text = haystack(command)
            guard tokens.allSatisfy({ text.contains($0) }) else { continue }
            let title = command.title.lowercased()
            let score: Int
            if title.hasPrefix(tokens[0]) { score = 0 }
            else if title.contains(tokens[0]) { score = 1 }
            else { score = 2 }
            scored.append((score, index, command))
        }
        return scored.sorted { left, right in
            if left.2.group != right.2.group { return left.2.group < right.2.group }
            if left.0 != right.0 { return left.0 < right.0 }
            return left.1 < right.1
        }.map(\.2)
    }

    static func mcpResults(_ entries: [McpPaletteEntry], query: String) -> [McpPaletteEntry] {
        let term = mcpTerm(query)
        guard !term.isEmpty else { return entries }
        let tokens = term.split(whereSeparator: \.isWhitespace).map(String.init)
        return entries.filter { entry in
            let text = ([entry.tool, entry.title, entry.summary, entry.note] + entry.keywords)
                .joined(separator: " ").lowercased()
            return tokens.allSatisfy { text.contains($0) }
        }
    }
}

enum PaletteKey: Equatable, Sendable {
    case up, down, returnKey, escape
}

enum PaletteKeyDecision: Equatable, Sendable {
    case handledByIME
    case move(Int)
    case execute
    case clearQuery
    case close
    case passThrough
    case suppressRepeat
}

enum PaletteEventRouter {
    /// Modified arrows belong to text editing (e.g. Shift-Up and Option-Down).
    /// The numeric-pad flag on the keypad Enter isn't an editing modifier.
    static func paletteKey(forKeyCode code: UInt16, modifiers: NSEvent.ModifierFlags = []) -> PaletteKey? {
        guard modifiers.intersection(NativeKeyboardInput.editingModifiers).isEmpty else { return nil }
        return switch code {
        case 126: .up
        case 125: .down
        case 36, 76: .returnKey
        case 53: .escape
        default: nil
        }
    }
}

enum PaletteKeyPolicy {
    /// IME composition wins first: Enter and arrows during marked text never
    /// reach the list or the terminal. Escape clears the query before closing
    /// the panel, so layered dismissal is predictable.
    static func decide(_ key: PaletteKey, isComposing: Bool, query: String,
                       hasSelection: Bool, resultCount: Int, isRepeat: Bool = false) -> PaletteKeyDecision {
        if isComposing { return .handledByIME }
        // A held key can produce another keyDown immediately after the IME
        // commits or after the first Escape clears the query.
        if isRepeat, key == .returnKey || key == .escape { return .suppressRepeat }
        switch key {
        case .up: return resultCount > 0 ? .move(-1) : .passThrough
        case .down: return resultCount > 0 ? .move(1) : .passThrough
        case .returnKey: return hasSelection ? .execute : .passThrough
        case .escape: return query.isEmpty ? .close : .clearQuery
        }
    }
}

/// Selection state keyed by command id, never by row index. A refresh that
/// removes the selected object clears the selection instead of silently
/// pointing at whatever slid into that row.
struct PaletteState: Equatable {
    var query = "" {
        didSet {
            if query != oldValue {
                selection = nil
                suggestFirst = true
            }
        }
    }
    private var selection: PaletteCommand?
    private var suggestFirst = true
    var selectedID: String? { selection?.id }
    private(set) var openedRevision: UUID?

    init(query: String = "", openedRevision: UUID? = nil) {
        self.query = query
        self.openedRevision = openedRevision
    }

    mutating func syncRevision(_ revision: UUID?) {
        guard openedRevision != revision else { return }
        openedRevision = revision
        selection = nil
        suggestFirst = false
    }

    /// Only opening the palette or editing the query selects a default row.
    /// A background refresh must never substitute a different action. Comparing
    /// the full row also catches a changed destination behind the same id.
    @discardableResult
    mutating func refresh(results: [PaletteCommand]) -> Bool {
        let previous = selection
        if suggestFirst {
            selection = results.first(where: \.isEnabled) ?? results.first
            suggestFirst = false
        } else if let selection, !results.contains(selection) {
            self.selection = nil
        }
        return previous != selection
    }

    mutating func move(_ delta: Int, results: [PaletteCommand]) {
        suggestFirst = false
        guard !results.isEmpty else { selection = nil; return }
        if let selection, let index = results.firstIndex(of: selection) {
            self.selection = results[(index + delta % results.count + results.count) % results.count]
        } else {
            selection = delta >= 0 ? results.first : results.last
        }
    }

    func selected(in results: [PaletteCommand]) -> PaletteCommand? {
        guard let selection, results.contains(selection) else { return nil }
        return selection
    }
}

/// One MCP tool and the native entry it maps to, if any. A tool without a
/// native surface stays listed with an explicit explanation; the palette never
/// invokes a tool or pretends a missing UI exists.
struct McpPaletteEntry: Identifiable, Equatable, Sendable {
    let tool: String
    let title: String
    let summary: String
    let destination: McpPaletteDestination?
    let note: String
    let keywords: [String]
    let condition: McpPaletteCondition

    var id: String { tool }
}

enum McpPaletteDestination: Equatable, Sendable {
    case page(ConsolePage)
    case activity(TunnelSection)
    case settings(SettingsSection)
    case approvalReview(ApprovalReviewTab)
    case remoteServices
    case remoteVersionCheck
    case monitor(ServiceMonitorSection)
    case topology
    case openExecution
    case executionForm(ExecutionMode)
    case openPlaybooks
    case newHost
    case newTunnel
    case openFiles
    case binaryFile(BinaryFileEntry)
    case orderedSFTPBatch
    case fileOperations
    case fileProperties
    case riskCheck
    case retainedHost
    case hostContext(HostContextTab)
    case removeHost
    case approvalRequest
    case snippetRun
    case openTunnels
    case jobs(SharedJobsSection)
    case session(SessionNavigation)
    case settingsSnippets
    case settingsDiagnostics
    case settingsConfigSync
    case settingsSecurity
    case settingsTerminalRules
    case settingsConnection
    case settingsNotifications
    case importConfig
    case overview
}

/// Prerequisite for an MCP palette entry. Evaluated against the current
/// workspace so a missing host, terminal pane or daemon capability is reported
/// as a disabled reason instead of navigating to an empty or misleading page.
enum McpPaletteCondition: Equatable, Sendable {
    case enabled
    case disabled(LocalizedStringValue)
    case daemonCapability(String)
    case hostCount(Int)
    case activeTerminal
    case binaryFiles
    case remoteFileOperations
    case orderedSFTP
    case fileProperties
    case hostManagement
    case hostContext(HostContextTab)
    case localService
    case all([McpPaletteCondition])

    @MainActor
    func availability(in workspace: Workspace?) -> PaletteAvailability {
        guard let workspace else { return .enabled }
        switch self {
        case .enabled:
            return .enabled
        case .disabled(let reason):
            return .disabled(L(reason))
        case .daemonCapability(let capability):
            guard workspace.available else { return .disabled(L("本地 daemon 离线或尚未就绪")) }
            return workspace.supportsShared(capability)
                ? .enabled : .disabled(L("当前 daemon 不支持 \(capability) 能力"))
        case .hostCount(let count):
            return workspace.hosts.count >= count
                ? .enabled : .disabled(L("需要至少 \(count) 台已配置主机"))
        case .activeTerminal:
            guard workspace.available else { return .disabled(L("本地 daemon 离线或尚未就绪")) }
            if IndependentFileAPI.listingAvailable(workspace), !workspace.hosts.isEmpty { return .enabled }
            guard workspace.supportsTerminalFiles else {
                return .disabled(L("需要已连接的终端窗格才能浏览远端文件"))
            }
            return workspace.terminal?.canUseFiles == true
                ? .enabled : .disabled(L("需要已连接的终端窗格"))
        case .binaryFiles:
            guard workspace.canUseIndependentFileTools else {
                return .disabled(L("请在当前远程服务的终端文件面板操作。"))
            }
            guard workspace.available else { return .disabled(L("本地 daemon 离线或尚未就绪")) }
            return Self.all([.hostCount(1), .daemonCapability("sftp.content"),
                             .daemonCapability("sftp.content.bound_route")]).availability(in: workspace)
        case .orderedSFTP:
            guard workspace.canUseIndependentFileTools else {
                return .disabled(L("请在当前远程服务的终端文件面板操作。"))
            }
            return Self.all([.daemonCapability("sftp.batch.bound_route"), .hostCount(1)]).availability(in: workspace)
        case .remoteFileOperations:
            if Self.orderedSFTP.availability(in: workspace).isEnabled { return .enabled }
            if workspace.supportsShared("sftp.terminal.advanced") {
                return Self.activeTerminal.availability(in: workspace)
            }
            return Self.all([.daemonCapability("sftp.batch"), .activeTerminal]).availability(in: workspace)
        case .fileProperties:
            if workspace.remoteServiceName != nil {
                return Self.all([.daemonCapability("sftp.terminal.advanced"), .activeTerminal]).availability(in: workspace)
            }
            return Self.all([.daemonCapability("sftp.metadata"), .hostCount(1)]).availability(in: workspace)
        case .hostManagement:
            return workspace.canWriteHosts ? Self.hostCount(1).availability(in: workspace)
                : .disabled(L("当前 daemon 不支持写入主机"))
        case .hostContext(let tab):
            guard workspace.hostContextScope?.supports(tab) == true else {
                return .disabled(L("当前服务不支持连接档案或共享记忆。"))
            }
            return Self.hostCount(1).availability(in: workspace)
        case .localService:
            return workspace.available ? .enabled : .disabled(L("本地 daemon 离线或尚未就绪"))
        case .all(let conditions):
            for condition in conditions {
                let result = condition.availability(in: workspace)
                if !result.isEnabled { return result }
            }
            return .enabled
        }
    }
}

enum McpPaletteDirectory {
    fileprivate static let navigationNote = L("选择后仅打开对应原生界面，不会调用 MCP 工具或自动执行。")

    private static func host(_ tool: String, _ title: String, _ summary: String,
                             _ destination: McpPaletteDestination?,
                             _ note: String = L("仅跳转到对应界面，不会自动调用该工具。"),
                             _ keywords: [String] = [],
                             _ condition: McpPaletteCondition = .enabled) -> McpPaletteEntry {
        McpPaletteEntry(tool: tool, title: title, summary: summary, destination: destination,
                        note: destination == nil || !note.isEmpty ? note : navigationNote,
                        keywords: keywords,
                        condition: destination == nil ? .disabled(LocalizedStringValue(note)) : condition)
    }

    /// Mirrors the full `CATALOG` in `src-tauri/src/bin/agent2ssh_mcp/catalog.rs`
    /// (104 tools), not the 36-tool default `core` profile. The consistency test
    /// reads that Rust table and compares both directions with these entries.
    // These strings are resolved at runtime. Do not freeze the first locale.
    static var entries: [McpPaletteEntry] {
        [
            // Core
            host("ssh_list_hosts", L("查看主机列表"), L("列出已配置的 SSH 主机"), .overview, "", ["hosts"]),
            host("ssh_host_info", HostContextTab.profile.title, L("查看连接档案和绑定状态"), .hostContext(.profile), "", ["profile", "sudo", "su"], .hostContext(.profile)),
            host("ssh_host_update", L("更正连接档案"), L("更新已记录的 sudo 和 su 状态"), .hostContext(.profile), "", ["profile", "sudo", "su"], .hostContext(.profile)),
            host("ssh_memory_search", L("搜索共享记忆"), L("在当前连接内检索记忆摘要"), .hostContext(.memory), "", ["memory", "search"], .hostContext(.memory)),
            host("ssh_memory_read", L("读取共享记忆"), L("查看共享记忆的 Markdown 正文"), .hostContext(.memory), "", ["memory", "read"], .hostContext(.memory)),
            host("ssh_memory_write", L("更新共享记忆"), L("新增、替换、归档或恢复记忆"), .hostContext(.memory), "", ["memory", "write"], .hostContext(.memory)),
            host("ssh_memory_history", L("共享记忆历史"), L("查看记忆条目的历史版本"), .hostContext(.memory), "", ["memory", "history"], .hostContext(.memory)),
            host("ssh_add_host", L("新增主机"), L("添加一条 SSH 主机配置"), .newHost, "", ["host"]),
            host("ssh_exec", L("执行命令"), L("在单个主机上非交互执行命令"), .openExecution, "", ["exec", "command"]),
            host("ssh_exec_multi", L("批量执行命令"), L("在多个主机上并发执行同一命令"), .executionForm(.batch), "", ["batch", "multi"], .hostCount(2)),
            host("ssh_ping", L("主机连通性检查"), L("检查主机 SSH 连通性"), .executionForm(.ping), "", ["ping"], .hostCount(1)),
            host("ssh_risk_check", L("命令风险检查"), L("检查命令的风险等级"), .riskCheck, "", ["risk"], .localService),
            host("ssh_audit", L("审计记录"), L("查询执行与审批审计"), .page(.audit), "", ["audit"]),
            host("ssh_sftp_ls", L("列出远端目录"), L("通过 SFTP 列出远端目录内容"), .openFiles, "", ["sftp", "files"], .activeTerminal),
            host("ssh_sftp_stat", L("查看远端文件信息"), L("查询远端文件状态"), .fileProperties, "", ["sftp", "stat"], .fileProperties),
            host("ssh_sftp_mkdir", L("新建远端目录"), L("在远端创建目录"), .openFiles, "", ["sftp"], .activeTerminal),
            host("ssh_sftp_rename", L("重命名远端文件"), L("重命名远端文件或目录"), .openFiles, "", ["sftp"], .activeTerminal),
            host("ssh_sftp_rm", L("删除远端文件"), L("删除远端文件"), .openFiles, "", ["sftp"], .activeTerminal),
            host("ssh_sftp_upload", L("上传文件"), L("上传本地文件到远端"), .openFiles, "", ["sftp", "upload"], .activeTerminal),
            host("ssh_sftp_download", L("下载文件"), L("从远端下载文件到本机"), .openFiles, "", ["sftp", "download"], .activeTerminal),
            host("ssh_session_open", L("打开持久终端会话"), L("打开 daemon 持久 PTY 会话"), .session(.createPersistent(host: nil)), "", ["session", "pty"], .all([.localService, .hostCount(1)])),
            host("ssh_session_write", L("写入持久会话"), L("向持久会话写入输入"), .session(.persistent(id: nil)), "", ["session"], .localService),
            host("ssh_session_read", L("读取持久会话"), L("读取持久会话输出"), .session(.persistent(id: nil)), "", ["session"], .localService),
            host("ssh_session_close", L("关闭持久会话"), L("关闭持久 PTY 会话"), .session(.persistent(id: nil)), "", ["session"], .localService),
            host("ssh_session_list", L("持久会话列表"), L("列出 daemon 持久会话"), .session(.persistent(id: nil)), "", ["session"], .localService),
            host("ssh_connect", L("保持 SSH 连接"), L("建立并保持一条 SSH 连接"), .retainedHost, L("定位主机栏的保持连接操作。"), ["connection"], .all([.localService, .hostCount(1)])),
            host("ssh_disconnect", L("断开保持连接"), L("断开已保持的 SSH 连接"), .retainedHost, L("定位主机栏的断开保持连接操作。"), ["connection"], .all([.localService, .hostCount(1)])),
            host("ssh_connection_status", L("连接状态"), L("查看主机的实际连接状态"), .topology, "", ["connections", "status"]),
            host("local_environment_inspect", L("查看本机执行环境"), L("在执行表单核对本机 Shell 环境"), .executionForm(.single), L("选择后仅打开环境选择表单。通过 MCP 或 CLI 查询程序版本。"), ["local", "shell", "environment"], .localService),
            host("local_task", L("本机后台任务"), L("通过 MCP 或 CLI 管理独立的本机任务"), .settings(.integrations), L("使用 agent2ssh local task 或 MCP local_task 启动和查询任务。"), ["local", "task", "后台"], .enabled),
            host("local_exec", L("本机执行命令"), L("在本机或本机环境中执行命令"), .executionForm(.single), "", ["local"], .localService),
            host("resident_session_open", L("打开常驻会话"), L("打开常驻 Shell 会话"), .session(.createResident(environment: nil)), "", ["resident"], .localService),
            host("resident_session_exec", L("常驻会话执行"), L("在常驻会话中执行命令"), .session(.resident(id: nil)), "", ["resident"], .localService),
            host("resident_session_close", L("关闭常驻会话"), L("关闭常驻 Shell 会话"), .session(.resident(id: nil)), "", ["resident"], .localService),
            // Ops
            host("ssh_exec_compare", L("执行结果对比"), L("对比多台主机的执行结果"), .executionForm(.batch), "", ["compare"], .hostCount(2)),
            host("ssh_preview_exec", L("执行预演"), L("预览执行风险与审批需求"), .openExecution, "", ["preview"]),
            host("ssh_sftp_rmdir", L("删除远端目录"), L("删除远端空目录"), .openFiles, "", ["sftp"], .activeTerminal),
            host("ssh_sftp_rm_rf", L("递归删除远端目录"), L("递归删除远端目录"), .openFiles, "", ["sftp"], .activeTerminal),
            host("ssh_forward_add", L("新建隧道"), L("添加端口转发规则"), .newTunnel, "", ["forward", "tunnel"]),
            host("ssh_forward_list", L("隧道列表"), L("列出端口转发规则与统计"), .openTunnels, "", ["forward", "tunnel"]),
            host("ssh_forward_remove", L("删除隧道"), L("删除端口转发规则"), .openTunnels, "", ["forward", "tunnel"]),
            host("ssh_playbook_list", L("剧本列表"), L("列出剧本"), .openPlaybooks, "", ["playbook"]),
            host("ssh_playbook_run", L("运行剧本"), L("运行已确认的剧本"), .openPlaybooks, "", ["playbook"]),
            host("ssh_playbook_dry_run", L("预演剧本"), L("预演剧本而不执行"), .openPlaybooks, "", ["playbook"]),
            host("ssh_snippet_list", L("命令片段列表"), L("列出已保存的命令片段"), .settingsSnippets, "", ["snippet"]),
            host("ssh_snippet_save", L("保存命令片段"), L("新建或替换命令片段"), .settingsSnippets, "", ["snippet"]),
            host("ssh_snippet_delete", L("删除命令片段"), L("删除命令片段"), .settingsSnippets, "", ["snippet"]),
            host("containers_start_service", L("启动容器服务"), L("在活动 → 容器查看运行时及启动选项"),
                 .activity(.containers), L("在支持启动且已停止的运行时旁手动发起并确认。"),
                 ["container", "docker", "apple"], .daemonCapability("containers.discover")),
            // Admin
            host("ssh_list_daemons", L("本地与远程服务"), L("列出本地及已配置的远程服务"), .remoteServices, "", ["daemon", "remote"]),
            host("ssh_import_config", L("导入 SSH 配置"), L("从 OpenSSH 配置导入主机"), .importConfig, "", ["import"]),
            host("ssh_remove_host", L("删除主机"), L("删除一条 SSH 主机"), .removeHost, L("定位主机。请在主机栏核对主机后确认删除。"), ["host", "remove"], .hostManagement),
            host("ssh_gate_status", L("执行开关状态"), L("查看执行是否暂停"), .overview, "", ["gate"]),
            host("ssh_approval_list", L("待审批列表"), L("列出待处理审批"), .overview, "", ["approval"]),
            host("ssh_approval_respond", L("审批处理"), L("批准或拒绝审批请求"), .approvalRequest, L("定位审批侧栏，可输入完整请求 ID，审批决定由人工提交。"), ["approval"], .localService),
            host("ssh_approval_policies_list", L("审批策略"), L("查看审批策略"), .approvalReview(.policies), "", ["approval", "policy"]),
            host("ssh_approval_check", L("审批检查"), L("检查命令是否需要审批"), .approvalReview(.preview), "", ["approval"],
                 .daemonCapability("approval.policy_editor")),
            host("ssh_webhook_config", L("通知 Webhook 配置"), L("查看或修改通知 Webhook"), .settingsNotifications, "", ["webhook", "notification"]),
            host("ssh_config_export", L("导出团队配置"), L("导出配置包"), .settingsConfigSync, "", ["config", "export"]),
            host("ssh_config_import", L("导入团队配置"), L("导入配置包"), .settingsConfigSync, "", ["config", "import"]),
            host("ssh_config_import_preview", L("预览团队配置导入"), L("预览配置包内容"), .settingsConfigSync, "", ["config"]),
            host("ssh_sync_diff", L("SSH 配置差异"), L("比较应用配置与 SSH 配置"), .settingsConfigSync, "", ["ssh", "diff"]),
            host("ssh_sync_export", L("导出 SSH 配置"), L("导出 SSH 配置片段"), .settingsConfigSync, "", ["ssh"]),
            // Rules
            host("ssh_redact_rule_list", L("脱敏规则列表"), L("列出审计与日志脱敏规则"), .settingsSecurity, "", ["redact"]),
            host("ssh_redact_rule_add", L("新增脱敏规则"), L("添加脱敏规则"), .settingsSecurity, "", ["redact"]),
            host("ssh_redact_rule_update", L("修改脱敏规则"), L("更新脱敏规则"), .settingsSecurity, "", ["redact"]),
            host("ssh_redact_rule_remove", L("删除脱敏规则"), L("删除脱敏规则"), .settingsSecurity, "", ["redact"]),
            host("ssh_redact_rule_reset", L("恢复默认脱敏规则"), L("重置内置脱敏规则"), .settingsSecurity, "", ["redact"]),
            host("ssh_highlight_rule_list", L("终端高亮规则"), L("列出终端高亮规则"), .settingsTerminalRules, "", ["highlight"]),
            host("ssh_highlight_rule_add", L("新增高亮规则"), L("添加终端高亮规则"), .settingsTerminalRules, "", ["highlight"]),
            host("ssh_highlight_rule_update", L("修改高亮规则"), L("更新终端高亮规则"), .settingsTerminalRules, "", ["highlight"]),
            host("ssh_highlight_rule_remove", L("删除高亮规则"), L("删除终端高亮规则"), .settingsTerminalRules, "", ["highlight"]),
            host("ssh_highlight_rule_reset", L("恢复默认高亮规则"), L("重置内置高亮规则"), .settingsTerminalRules, "", ["highlight"]),
            host("ssh_algo_prefs_get", L("SSH 算法偏好"), L("查看 SSH 算法偏好"), .settingsConnection, "", ["algorithm"]),
            host("ssh_algo_prefs_set", L("修改 SSH 算法偏好"), L("设置 SSH 算法偏好"), .settingsConnection, "", ["algorithm"]),
            host("ssh_algo_prefs_clear", L("重置 SSH 算法偏好"), L("清除 SSH 算法偏好"), .settingsConnection, "", ["algorithm"]),
            // Diagnostics
            host("ssh_audit_export", L("导出审计记录"), L("导出审计日志"), .page(.audit), "", ["audit", "export"]),
            host("ssh_doctor", L("本机服务诊断"), L("运行本地服务诊断"), .monitor(.diagnostics), "", ["doctor", "diagnostics"]),
            host("ssh_metrics", L("运行指标"), L("查看 daemon 指标"), .monitor(.current), "", ["metrics"]),
            host("ssh_metrics_trend", L("指标趋势"), L("查看指标趋势"), .monitor(.trend), "", ["metrics"]),
            host("ssh_health_snapshot", L("健康快照"), L("查看已保存的主机健康快照"), .monitor(.snapshot), "", ["health"]),
            host("ssh_daemon_diagnose", L("daemon 诊断"), L("诊断指定的远程 daemon"), .remoteServices, "", ["daemon", "remote"]),
            host("ssh_daemon_version_check", L("daemon 版本检查"), L("检查 CLI 与远程服务的版本兼容性"), .remoteVersionCheck, "", ["version", "remote"]),
            host("ssh_daemons_view", L("远程服务"), L("查看本地与远程服务的健康摘要"),
                 .remoteServices, L("打开远程服务面板，随后可手动刷新。"), ["daemon", "remote"]),
            host("ssh_events_subscribe", L("活动事件流"), L("查看实时活动事件"), .activity(.events), L("原生界面自动订阅事件流，无需手动调用。"), ["events"]),
            // M03 · remaining 19 catalog tools (full 104, not the 36-tool core default)
            host("ssh_task_start", L("启动后台 SSH 任务"),
                 L("在 daemon 中启动可轮询的 SSH 任务并立即返回 task_id；需至少一台已配置主机"),
                 .executionForm(.single),
                 L("在单机执行中确认主机与命令，再选择后台执行。"),
                 ["task", "后台", "任务", "daemon", "start"],
                 .all([.daemonCapability("exec.tasks"), .hostCount(1)])),
            host("ssh_task_start_multi", L("批量启动后台 SSH 任务"),
                 L("预检多台主机并启动各自独立的后台任务；需至少两台已配置主机"),
                 .executionForm(.batch),
                 L("在批量执行中选择主机与命令，再选择后台执行。"),
                 ["task", "multi", "批量", "后台", "任务"],
                 .all([.daemonCapability("exec.multi_tasks"), .hostCount(2)])),
            host("ssh_task_poll", L("读取任务增量输出"),
                 L("按字节偏移分页读取后台任务的 stdout/stderr"),
                 .jobs(.exec),
                 L("打开活动 → 任务 → 后台执行，可在工具名后输入完整任务 ID。"),
                 ["task", "poll", "stdout", "stderr", "输出", "任务"],
                 .daemonCapability("exec.tasks")),
            host("ssh_task_status", L("查看后台任务状态"),
                 L("读取后台任务状态而不消费输出"),
                 .jobs(.exec),
                 L("打开活动 → 任务 → 后台执行，可在工具名后输入完整任务 ID。"),
                 ["task", "status", "状态", "任务"],
                 .daemonCapability("exec.tasks")),
            host("ssh_task_stop", L("停止后台任务"),
                 L("请求按通道终止后台任务（仅定位任务视图，不执行停止）"),
                 .jobs(.exec),
                 L("打开活动 → 任务 → 后台执行，可在工具名后输入完整任务 ID。"),
                 ["task", "stop", "停止", "取消", "任务"],
                 .daemonCapability("exec.tasks")),
            host("ssh_task_list", L("后台任务列表"),
                 L("列出当前令牌可见的 daemon 后台任务"),
                 .jobs(.exec),
                 L("打开活动 → 任务 → 后台执行，可在工具名后输入完整任务 ID。"),
                 ["task", "list", "列表", "任务"],
                 .daemonCapability("exec.tasks")),
            host("ssh_task_result", L("读取任务最终结果"),
                 L("读取已结束任务的受限最终结果或错误"),
                 .jobs(.exec),
                 L("打开活动 → 任务 → 后台执行，可在工具名后输入完整任务 ID。"),
                 ["task", "result", "结果", "任务"],
                 .daemonCapability("exec.tasks")),
            host("ssh_sftp_read", L("读取远端文件内容"),
                 L("按字节、行或尾部读取，也可完整读取并复制 Base64"),
                 .binaryFile(.read), "",
                 ["base64", "sftp", "file", "read", "文件", "读取", "预览"],
                 .binaryFiles),
            host("ssh_sftp_write", L("写入远端文件"),
                 L("用 Base64 新建、替换或追加远端文件"),
                 .binaryFile(.write), "",
                 ["base64", "sftp", "file", "write", "写入", "文件", "编辑", "上传"],
                 .binaryFiles),
            host("ssh_sftp_chmod", L("修改权限"),
                 L("修改远端文件或目录的权限"),
                 .fileOperations,
                 L("在文件面板或有序批次中查看路径和权限、按通配符搜索或校验 SHA-256。"),
                 ["sftp", "file", "chmod", "permissions", "权限"], .remoteFileOperations),
            host("ssh_sftp_file", L("远端文件附加操作"),
                 L("主目录、路径解析、chmod、软链读取、校验和或 glob 搜索"),
                 .fileOperations,
                 L("在文件面板或有序批次中查看路径和权限、按通配符搜索或校验 SHA-256。"),
                 ["sftp", "file", "chmod", "checksum", "glob", "文件", "权限", "通配符"], .remoteFileOperations),
            host("ssh_sftp_batch", L("远程文件批处理"),
                 L("按顺序预览、执行和查询最多 32 项 SFTP 操作"),
                 .orderedSFTPBatch, "",
                 ["sftp", "batch", "批处理", "文件"],
                 .orderedSFTP),
            host("ssh_transfer", L("托管文件传输"),
                 L("启动、查询、暂停或继续可校验可续传的 SFTP 传输"),
                 .jobs(.transfer),
                 L("仅打开活动 → 任务 → 文件传输，不会发起或取消传输。"),
                 ["sftp", "transfer", "传输", "续传"],
                 .all([.daemonCapability("sftp.managed_transfers"), .hostCount(1)])),
            host("ssh_forward_control", L("转发规则控制"),
                 L("查看转发状态与健康状况，启停、重启或探测转发规则；需至少一台已配置主机"),
                 .activity(.tunnels),
                 L("仅打开活动 → 隧道，不会启停或删除转发规则。"),
                 ["forward", "tunnel", "转发", "隧道", "control"],
                 .all([.daemonCapability("forwards.control"), .hostCount(1)])),
            host("ssh_session_usage", L("会话占用情况"),
                 L("查看 daemon 会话限额及按来源、主机、标签的实时占用"),
                 .session(.occupancy),
                 L("仅打开活动 → 会话 → 占用，不会关闭或写入会话。"),
                 ["session", "usage", "occupancy", "占用", "会话"],
                 .daemonCapability("sessions.usage")),
            host("ssh_snippet_run", L("执行参数化片段"),
                 L("预览参数化片段并选择执行主机"),
                 .snippetRun,
                 L("可输入完整片段名称打开预览表单。"),
                 ["snippet", "run", "参数", "片段", "执行"],
                 .all([.daemonCapability("snippets.params"), .hostCount(1)])),
            host("ssh_playbook_save", L("保存剧本"),
                 L("新建或更新剧本定义（仅打开剧本窗口，不保存）"),
                 .openPlaybooks,
                 L("仅打开剧本窗口，不会保存、覆盖或删除剧本。"),
                 ["playbook", "save", "保存", "剧本"],
                 .daemonCapability("playbooks.write")),
            host("ssh_playbook_delete", L("删除剧本"),
                 L("删除指定名称的剧本（仅打开剧本窗口，须人工确认）"),
                 .openPlaybooks,
                 L("仅打开剧本窗口，不会保存、覆盖或删除剧本。"),
                 ["playbook", "delete", "删除", "剧本"],
                 .daemonCapability("playbooks.write")),
            host("ssh_playbook_status", L("剧本运行状态"),
                 L("读取剧本运行的增量审计与结果，或列出最近运行"),
                 .jobs(.playbook),
                 L("仅打开活动 → 任务 → 剧本运行，不触发运行。"),
                 ["playbook", "status", "run", "状态", "剧本"],
                 .daemonCapability("playbooks.runs")),
            host("ssh_load_tools", L("加载 MCP 工具组"),
                 L("列出并在当前 MCP 会话中动态加载可选工具组"),
                 .settings(.integrations),
                 L("仅作用于当前 MCP 会话：默认列出 core 组 36 项，调用该工具或设置 AGENT2SSH_MCP_TOOLS=all 后可列出其余 68 项；不改变权限，也不改变面板的 104 项目录。"),
                 ["load_tools", "mcp", "tools", "groups", "工具组", "动态加载"],
                 .enabled),
        ].sorted { $0.tool < $1.tool }
    }

    static func entry(named tool: String) -> McpPaletteEntry? {
        entries.first { $0.tool == tool.lowercased() }
    }
}

enum PaletteModel {
    @MainActor
    private static func webDavSyncCommand(in workspace: Workspace) -> PaletteCommand {
        let request = WebDavPaletteRequest(workspace)
        return PaletteCommand(
            id: "tool:webdav-sync", group: .tools, title: L("WebDAV 立即同步…"),
            detail: workspace.webdav.dataset.supported
                ? L("在 WebDAV 设置中核对目标并预览同步") : L("在 WebDAV 设置中核对目标并确认上传"), shortcut: nil, systemImage: "arrow.triangle.2.circlepath",
            keywords: ["WebDAV", "Sync now", "upload", "backup", "立即同步", "上传", "备份"],
            availability: request.availability(in: workspace), destination: .webDavSync(request))
    }

    /// All native palette actions for the current workspace snapshot. Pure
    /// navigation/prefill: there is intentionally no approve, reject, delete,
    /// reset-config or execute-item destination in this enum.
    @MainActor
    static func commands(for workspace: Workspace, query: String = "") -> [PaletteCommand] {
        if workspace.remoteServiceName != nil {
            return RemotePaletteModel.commands(for: workspace, query: query) + [webDavSyncCommand(in: workspace)]
        }
        let navigation = NavigationModule.shortcuts.map { module in
            PaletteCommand(id: "module:\(module.id)", group: .pages, title: module.title,
                           detail: L("打开当前服务中的模块"), shortcut: module.shortcutHint,
                           systemImage: module.icon, keywords: [module.id, "navigate", L("导航")],
                           availability: module.isAvailable(in: workspace)
                               ? .enabled : .disabled(L("当前服务不提供此模块")),
                           destination: .module(module))
        }
        var items = navigation
        let online = workspace.available
        let offlineReason = L("本地 daemon 离线或尚未就绪")
        let selectedHost = workspace.selected ?? workspace.terminal?.sshHost

        // Pages
        items.append(PaletteCommand(id: "page:terminal", group: .pages, title: L("终端"),
                                    detail: L("返回终端页面"), shortcut: nil, systemImage: "terminal",
                                    keywords: ["terminal", L("终端页")], availability: .enabled,
                                    destination: .page(.terminal)))
        items.append(PaletteCommand(id: "page:activity", group: .pages, title: L("活动"),
                                    detail: L("活动页 · 事件"), shortcut: nil, systemImage: "list.bullet",
                                    keywords: ["activity", L("活动页"), L("事件")], availability: .enabled,
                                    destination: .page(.activity)))
        items.append(PaletteCommand(id: "page:audit", group: .pages, title: L("审计"),
                                    detail: L("查看执行与审批审计记录（最多 50 条）"), shortcut: nil,
                                    systemImage: "doc.text.magnifyingglass",
                                    keywords: ["audit", L("审计页"), L("日志")], availability: .enabled,
                                    destination: .page(.audit)))
        items.append(PaletteCommand(id: "page:credentials", group: .pages, title: L("凭据"),
                                    detail: L("凭据库状态与解锁管理"), shortcut: nil, systemImage: "lock",
                                    keywords: ["credentials", L("凭据页"), L("密钥")], availability: .enabled,
                                    destination: .page(.credentials)))

        // Activity segments
        items.append(PaletteCommand(id: "activity:overview", group: .tools, title: L("概览"),
                                    detail: L("活动 → 概览：主机、审批、异常、凭据与 daemon 摘要"),
                                    shortcut: nil, systemImage: "square.grid.2x2",
                                    keywords: ["overview", L("概览"), L("摘要"), "f01"], availability: .enabled,
                                    destination: .activity(.overview)))
        items.append(PaletteCommand(id: "activity:events", group: .tools, title: L("活动事件流"),
                                    detail: L("活动 → 事件：实时 SSE 事件"), shortcut: nil,
                                    systemImage: "waveform.path.ecg",
                                    keywords: ["events", L("事件"), L("活动")], availability: .enabled,
                                    destination: .activity(.events)))
        items.append(PaletteCommand(id: "activity:tunnels", group: .tools, title: L("隧道管理"),
                                    detail: L("活动 → 隧道：端口转发规则与统计"), shortcut: nil,
                                    systemImage: "arrow.left.arrow.right",
                                    keywords: ["tunnels", "forwards", L("隧道"), L("转发")], availability: .enabled,
                                    destination: .activity(.tunnels)))
        items.append(PaletteCommand(id: "activity:sessions", group: .tools, title: L("会话"),
                                    detail: L("活动 → 会话：持久 PTY 与常驻会话"), shortcut: nil,
                                    systemImage: "rectangle.stack",
                                    keywords: ["sessions", "resident", L("会话"), L("常驻")], availability: .enabled,
                                    destination: .activity(.sessions)))
        items.append(PaletteCommand(
            id: "activity:containers", group: .tools, title: L("容器"),
            detail: L("活动 → 容器：查看本机容器及运行时"), shortcut: nil, systemImage: "shippingbox",
            keywords: ["containers", "docker", L("容器")],
            availability: workspace.supports(.containersDiscover) ? .enabled : .disabled(L("此 daemon 不提供容器发现能力")),
            destination: .activity(.containers)))

        // Hosts
        for host in workspace.hosts {
            let haystack = [host.name, host.host, host.user ?? "", host.group ?? "", host.env ?? "",
                            host.role ?? "", host.owner ?? ""] + (host.tags ?? [])
            items.append(PaletteCommand(
                id: "host-connect:\(host.name)", group: .hosts,
                title: L("打开主机终端：\(host.name)"),
                detail: L("\(host.address) · 打开终端（用户明确选择后才会连接）"),
                shortcut: nil, systemImage: "terminal",
                keywords: haystack + ["host", "connect", "ssh", L("主机"), L("连接")],
                availability: online ? .enabled : .disabled(offlineReason),
                destination: .hostConnect(host.name)))
            items.append(PaletteCommand(
                id: "host-locate:\(host.name)", group: .hosts,
                title: L("在主机栏定位：\(host.name)"),
                detail: L("\(host.address) · 仅选中并滚动到该主机，不建立连接"),
                shortcut: nil, systemImage: "sidebar.left",
                keywords: haystack + ["host", "locate", L("主机"), L("定位")],
                availability: .enabled,
                destination: .hostLocate(host.name)))
        }

        let picker = LocalTerminalPicker(workspace)
        let scope = LocalTerminalMenuScope(workspace)
        items += localEnvironmentCommands(picker, scope: scope)

        // Existing terminal tabs and panes
        for tab in workspace.tabs.tabs {
            let name = tab.title
            items.append(PaletteCommand(
                id: "tab:\(tab.id.uuidString)", group: .terminal,
                title: L("切换到标签：\(name)"),
                detail: L("\(tab.sessions.count) 个窗格 · 只切换焦点，不新建或重连"),
                shortcut: nil, systemImage: "rectangle.on.rectangle",
                keywords: [name, "tab", L("标签"), L("切换")] + tab.sessions.map(\.host),
                availability: .enabled,
                destination: .selectSession(tab.active.id)))
            if tab.sessions.count > 1 {
                for session in tab.sessions {
                    let paneTitle = session.title
                    items.append(PaletteCommand(
                        id: "pane:\(session.id.uuidString)", group: .terminal,
                        title: L("聚焦窗格：\(paneTitle)"),
                        detail: L("标签「\(name)」· \(session.address) · 不改变其他窗格"),
                        shortcut: "⌥⌘]",
                        systemImage: "rectangle.split.2x1",
                        keywords: [paneTitle, session.address, "pane", L("窗格"), L("分屏")],
                        availability: .enabled,
                        destination: .selectSession(session.id)))
                }
            }
        }

        // Pending approvals: locate only, never decide.
        for approval in workspace.approvals {
            // Show a stable request reference. Truncation would still expose
            // complete short commands and any credentials near the beginning.
            let reference = "#" + String(approval.id.prefix(8))
            items.append(PaletteCommand(
                id: "approval:\(approval.id)", group: .approvals,
                title: L("定位待审批：\(approval.host) · \(reference)"),
                detail: L("风险 \(approval.riskLevel) · 只定位审批卡片，不提交批准或拒绝"),
                shortcut: nil, systemImage: "checkmark.shield",
                keywords: [approval.host, approval.id, approval.riskLevel, "approval", L("审批"), reference],
                availability: workspace.available ? .enabled : .disabled(offlineReason),
                destination: .approval(approval.id)))
        }
        items.append(PaletteCommand(
            id: "approvals:panel", group: .approvals, title: L("打开审批侧栏"),
            detail: L("显示待审批请求与历史（不决定任何请求）"), shortcut: "⌥⌘A",
            systemImage: "checkmark.shield",
            keywords: ["approvals", L("审批"), "review"], availability: .enabled,
            destination: .toggleApprovals))

        // Tools and windows
        items.append(PaletteCommand(
            id: "tool:execution", group: .tools, title: L("执行命令…"),
            detail: L("打开执行工作台（单机 / 批量 / 对比 / Ping），不会自动运行"),
            shortcut: "⌘⇧E", systemImage: "play.rectangle",
            keywords: ["exec", "execution", "run", L("执行"), L("命令")],
            availability: online ? .enabled : .disabled(offlineReason),
            destination: .openExecution(host: selectedHost)))
        items.append(PaletteCommand(
            id: "tool:execution-local", group: .tools, title: L("本机执行命令…"),
            detail: L("打开执行工作台并选择本机目标，不会自动运行"),
            shortcut: nil, systemImage: "desktopcomputer",
            keywords: ["local", "exec", L("本机"), L("执行")],
            availability: online ? .enabled : .disabled(offlineReason),
            destination: .openExecution(host: nil)))
        items.append(PaletteCommand(
            id: "tool:playbooks", group: .tools, title: L("剧本…"),
            detail: L("打开剧本管理窗口（编辑、预演与运行）"), shortcut: "⌘⌥P",
            systemImage: "text.book.closed",
            keywords: ["playbooks", L("剧本"), "playbook"],
            availability: online ? .enabled : .disabled(offlineReason),
            destination: .openPlaybooks))
        items.append(PaletteCommand(
            id: "tool:topology", group: .tools, title: L("连接拓扑…"),
            detail: L("打开只读主机、跳板机、代理与隧道拓扑窗口"), shortcut: nil,
            systemImage: "point.3.connected.trianglepath.dotted",
            keywords: ["topology", L("拓扑"), "f71", "graph"],
            availability: .enabled, destination: .openTopology))
        items.append(PaletteCommand(
            id: "tool:new-tunnel", group: .tools, title: L("新建隧道…"),
            detail: L("打开新建隧道表单（不会自动创建）"), shortcut: "⌘⇧N",
            systemImage: "arrow.left.arrow.right",
            keywords: ["tunnel", "forward", L("隧道"), L("转发")],
            availability: online ? .enabled : .disabled(offlineReason),
            destination: .newTunnel(host: selectedHost)))
        items.append(PaletteCommand(
            id: "tool:independent-files", group: .tools, title: L("文件管理"),
            detail: L("无需终端，独立浏览本机和 SSH 文件"), shortcut: nil,
            systemImage: "folder", keywords: ["files", "SFTP", L("文件管理")],
            availability: .enabled, destination: .independentFiles))
        items.append(PaletteCommand(
            id: "tool:files", group: .tools, title: L("打开文件面板"),
            detail: L("在当前终端窗格打开 SFTP 文件面板"), shortcut: "⌘⇧F",
            systemImage: "folder",
            keywords: ["files", "sftp", L("文件"), "SFTP"],
            availability: workspace.supportsTerminalFiles ? .enabled : .disabled(L("此 daemon 不提供终端文件能力")),
            destination: .openFiles))
        items.append(PaletteCommand(
            id: "tool:recordings", group: .tools, title: L("录制与回放入口"),
            detail: L("打开设置 → 录制（录制开关与录制列表）"), shortcut: nil,
            systemImage: "record.circle",
            keywords: ["recording", "playback", L("录制"), L("回放")],
            availability: online ? .enabled : .disabled(offlineReason),
            destination: .settings(.recordings)))
        items.append(PaletteCommand(
            id: "tool:containers", group: .tools, title: L("容器管理"),
            detail: L("活动 → 容器：查看运行时及启动选项"), shortcut: nil,
            systemImage: "shippingbox",
            keywords: ["containers", L("容器")],
            availability: workspace.supports(.containersDiscover) ? .enabled : .disabled(L("此 daemon 不提供容器发现能力")),
            destination: .activity(.containers)))
        items.append(PaletteCommand(
            id: "tool:remote-services", group: .tools, title: L("远程服务"),
            detail: L("打开设置 → 诊断 → 远程服务"), shortcut: nil,
            systemImage: "server.rack", keywords: ["daemon", "remote", L("远程服务")],
            availability: .enabled, destination: .remoteServices))
        items.append(PaletteCommand(
            id: "tool:remote-version-check", group: .tools, title: L("检查 daemon 版本兼容性"),
            detail: L("定位远程服务的版本诊断"), shortcut: nil,
            systemImage: "checkmark.shield", keywords: ["daemon", "version", "remote", L("版本兼容性")],
            availability: .enabled, destination: .remoteVersionCheck(alias: nil)))
        items.append(PaletteCommand(
            id: "tool:broadcast", group: .tools, title: L("广播到已连接终端…"),
            detail: L("向多个已连接终端广播输入（需确认且经过审批）"), shortcut: nil,
            systemImage: "antenna.radiowaves.left.and.right",
            keywords: ["broadcast", L("广播")],
            availability: workspace.broadcastCandidates().count >= 2 ? .enabled : .disabled(L("需要至少 2 个已连接的终端窗格")),
            destination: .openBroadcast))

        items.append(webDavSyncCommand(in: workspace))

        // Settings pages
        let sections: [(SettingsSection, String, String, [String], Bool)] = [
            (.diagnostics, L("诊断"), L("本地服务、日志与系统报告"), ["diagnostics", L("诊断"), L("日志")], true),
            (.snippets, L("命令片段"), L("管理命令片段"), ["snippets", L("片段")], true),
            (.configSync, L("同步与配置"), L("快照、模板、导入导出、SSH 同步与 WebDAV"), ["sync", "config", L("同步"), L("配置"), "webdav"], online),
            (.recordings, L("录制"), L("录制开关与录制列表"), ["recording", L("录制")], online),
            (.connection, L("连接"), L("SSH 算法与连接设置"), ["connection", L("算法"), L("连接")], online),
            (.security, L("安全"), L("脱敏规则与剪贴板脱敏"), ["security", L("脱敏"), L("安全")], online),
            (.notifications, L("通知"), L("通知 Webhook 设置"), ["notification", "webhook", L("通知")], online),
            (.terminalRules, L("终端"), L("终端高亮规则"), ["terminal", L("高亮"), L("终端")], online),
            (.review, L("审阅"), L("审批模式与策略"), ["review", L("审阅"), L("审批模式")], true),
            (.integrations, L("Agent 集成"), L("MCP 客户端、CLI 与 Agent Skills"), ["agent", "mcp", L("集成")], workspace.supports(.mcp) || workspace.supports(.cliPath) || workspace.supports(.skills)),
            (.keys, L("SSH 密钥"), L("受管 SSH 密钥"), ["keys", L("密钥")], workspace.canManageKeys),
            (.groups, L("主机分组"), L("管理主机分组"), ["groups", L("分组")], workspace.canWriteGroups),
            (.proxies, L("代理"), L("管理 HTTP/SOCKS 代理"), ["proxy", L("代理")], workspace.canWriteProxies),
            (.trust, L("SSH 信任"), L("known_hosts 与系统信任"), ["trust", L("信任"), "known_hosts"], workspace.canImportTrust || workspace.canForgetSystemTrust),
            (.about, L("关于与帮助"), L("版本信息、快捷键与文档"), ["about", "help", L("关于"), L("帮助")], true),
            (.netcatty, L("导入"), L("从 Netcatty 备份导入"), ["netcatty", L("导入")], workspace.canImportNetcatty)
        ]
        for (section, title, detail, keywords, available) in sections {
            items.append(PaletteCommand(
                id: "settings:\(section.rawValue)", group: .settings,
                title: L("设置：\(title)"), detail: detail, shortcut: nil,
                systemImage: "gearshape",
                keywords: keywords + ["settings", L("设置")],
                availability: available ? .enabled : .disabled(online ? L("当前 daemon 不支持该设置页") : offlineReason),
                destination: .settings(section)))
        }

        for (tab, detail, symbol) in [
            (ApprovalReviewTab.policies, L("查看和编辑本地审批策略"), "list.bullet.rectangle"),
            (ApprovalReviewTab.preview, L("检查命令是否需要审批"), "checkmark.shield")
        ] {
            items.append(PaletteCommand(
                id: "settings:approval-\(tab.rawValue)", group: .settings,
                title: tab.title, detail: detail, shortcut: nil, systemImage: symbol,
                keywords: ["approval", "policy", "review", "preview"],
                availability: tab == .policies ? .enabled
                    : McpPaletteCondition.daemonCapability("approval.policy_editor").availability(in: workspace),
                destination: .approvalReview(tab)))
        }

        // Snippets — insertion only through the existing snippet pipeline.
        for snippet in workspace.snippets.snippets {
            items.append(PaletteCommand(
                id: "snippet:\(snippet.name)", group: .snippets,
                title: L("插入片段：\(snippet.name)"),
                detail: L("只插入文本，不附加回车；多行需确认"),
                shortcut: nil, systemImage: "text.append",
                keywords: [snippet.name, "snippet", L("片段"), L("插入")],
                availability: workspace.terminal != nil || !workspace.tabs.live.isEmpty
                    ? .enabled : .disabled(L("当前没有终端窗格；请先打开终端")),
                destination: .insertSnippet(snippet)))
        }

        // Layout & window actions
        items.append(PaletteCommand(
            id: "action:search-hosts", group: .other, title: L("搜索主机"),
            detail: L("聚焦主机栏搜索框"), shortcut: "⌘F", systemImage: "magnifyingglass",
            keywords: ["search", "host", L("搜索"), L("主机")], availability: .enabled,
            destination: .searchHosts))
        items.append(PaletteCommand(
            id: "action:toggle-sidebar", group: .other, title: L("显示或隐藏主机侧栏"),
            detail: L("切换主机侧栏（不改变偏好以外的状态）"), shortcut: "⌥⌘S",
            systemImage: "sidebar.left",
            keywords: ["sidebar", L("侧栏")], availability: .enabled,
            destination: .toggleSidebar))
        items.append(PaletteCommand(
            id: "action:toggle-approvals", group: .other, title: L("显示或隐藏审批"),
            detail: L("切换审批侧栏"), shortcut: "⌥⌘A", systemImage: "checkmark.shield",
            keywords: ["approval", L("审批")], availability: .enabled,
            destination: .toggleApprovals))
        items.append(PaletteCommand(
            id: "action:layout-palette", group: .other, title: L("布局与工具栏…"),
            detail: L("打开布局与工具栏设置"), shortcut: "⌥⌘L", systemImage: "rectangle.3.group",
            keywords: ["layout", L("布局"), L("工具栏")], availability: .enabled,
            destination: .layoutPalette))
        for mode in LayoutMode.allCases {
            items.append(PaletteCommand(
                id: "action:layout-\(mode.rawValue)", group: .other,
                title: L("布局模式：\(mode.title)"),
                detail: mode.hint, shortcut: "⌥⌘\(LayoutMode.allCases.firstIndex(of: mode).map { $0 + 1 } ?? 1)",
                systemImage: mode.icon,
                keywords: ["layout", "mode", L("布局"), L("模式"), mode.rawValue],
                availability: .enabled, destination: .layoutMode(mode)))
        }
        items.append(PaletteCommand(
            id: "action:new-tab", group: .other, title: L("新建终端标签页"),
            detail: L("为当前主机再开一个独立终端"), shortcut: "⌘T", systemImage: "plus.square.on.square",
            keywords: ["tab", "new", L("标签"), L("新建")],
            availability: workspace.terminal != nil || (workspace.localTerminalUnavailable == nil
                && (workspace.localTerminalSelected || workspace.hosts.isEmpty)) ? .enabled : .disabled(L("当前没有活动终端")),
            destination: .newTab))
        items.append(PaletteCommand(
            id: "action:split-right", group: .other, title: L("向右分屏"),
            detail: L("在当前终端向右拆分窗格"), shortcut: "⌘D", systemImage: "rectangle.split.2x1",
            keywords: ["split", "right", L("分屏")], availability: workspace.canSplit(.right) ? .enabled : .disabled(L("当前无法向右分屏")),
            destination: .split(.right)))
        items.append(PaletteCommand(
            id: "action:split-below", group: .other, title: L("向下分屏"),
            detail: L("在当前终端向下拆分窗格"), shortcut: "⌘⇧D", systemImage: "rectangle.split.1x2",
            keywords: ["split", "down", L("分屏")], availability: workspace.canSplit(.below) ? .enabled : .disabled(L("当前无法向下分屏")),
            destination: .split(.below)))
        items.append(PaletteCommand(
            id: "action:new-host", group: .other, title: L("新增主机…"),
            detail: L("打开新增主机表单（不会自动保存）"), shortcut: nil, systemImage: "plus",
            keywords: ["host", "add", L("新增"), L("主机")],
            availability: workspace.canWriteHosts ? .enabled : .disabled(L("当前 daemon 不支持写入主机")),
            destination: .newHost))
        items.append(PaletteCommand(
            id: "action:refresh", group: .other, title: L("刷新状态"),
            detail: L("重新读取主机、连接、审批、隧道与凭据状态"), shortcut: nil,
            systemImage: "arrow.clockwise",
            keywords: ["refresh", L("刷新")], availability: online ? .enabled : .disabled(offlineReason),
            destination: .refresh))
        return items
    }

    @MainActor
    static func localEnvironmentCommands(_ picker: LocalTerminalPicker, scope: LocalTerminalMenuScope) -> [PaletteCommand] {
        var items = picker.rows.map { row in
            PaletteCommand(
                id: "local-environment:\(row.id)", group: .terminal,
                title: row.environment == nil ? row.title : L("打开本机终端") + " · " + row.environmentID,
                detail: row.environment == nil ? (picker.notice ?? L("默认本机（local）")) : row.title,
                shortcut: nil, systemImage: "desktopcomputer",
                keywords: ["local", "shell", "environment", row.environmentID, L("本机终端环境")],
                availability: row.reason.map(PaletteAvailability.disabled) ?? .enabled,
                destination: .localEnvironment(LocalTerminalChoice(scope: scope, row: row)))
        }
        if picker.canRefresh {
            items.append(PaletteCommand(
                id: "refresh-local-environments", group: .terminal, title: L("刷新本机环境"),
                detail: picker.notice ?? L("本机终端环境"), shortcut: nil, systemImage: "arrow.clockwise",
                keywords: ["local", "refresh", "environment"], availability: .enabled,
                destination: .refreshLocalEnvironments(scope)))
        }
        return items
    }

    /// Builds MCP palette commands for `>` mode. Selecting one only opens the
    /// mapped native surface; it never calls the tool. `workspace` supplies
    /// live prerequisites (hosts, terminal pane, daemon capabilities) so a
    /// disabled entry shows why instead of navigating to an empty page.
    @MainActor
    static func mcpCommands(query: String, workspace: Workspace? = nil) -> [PaletteCommand] {
        if let workspace, workspace.remoteServiceName != nil {
            return RemotePaletteModel.mcpCommands(query: query, workspace: workspace)
        }
        let entries = McpPaletteDirectory.entries
        let request = McpDestinationRequest(query: query, entries: entries)
        let matches = request.map { [$0.entry] } ?? PaletteSearch.mcpResults(entries, query: query)
        return matches.map { entry in
            var availability: PaletteAvailability
            let destination: PaletteDestination
            if let target = entry.destination {
                availability = entry.condition.availability(in: workspace)
                destination = map(target, tool: entry.tool, argument: request?.argument, workspace: workspace)
                if workspace != nil, request?.argument != nil, availability.isEnabled {
                    switch (target, destination) {
                    case (.retainedHost, .searchHosts), (.removeHost, .searchHosts), (.hostContext, .searchHosts):
                        availability = .disabled(L("该主机已不在当前主机列表中。"))
                    case (.snippetRun, .settings(.snippets)):
                        availability = .disabled(L("该命令片段已不存在。"))
                    case (.approvalRequest, .approvalQueue):
                        availability = .disabled(L("该待审批事项已不在当前待办中，未定位。"))
                    default: break
                    }
                }
            } else {
                availability = .disabled(entry.note.isEmpty ? L("原生客户端没有对应界面") : entry.note)
                destination = .page(.activity)
            }
            let extra = entry.note.isEmpty || entry.note == McpPaletteDirectory.navigationNote
                ? "" : " · \(entry.note)"
            let detail = "\(entry.title) · \(entry.summary)" + (availability.isEnabled ? extra : "")
            return PaletteCommand(
                id: "mcp:\(entry.tool)", group: .mcp, title: entry.tool,
                detail: detail,
                shortcut: nil, systemImage: "puzzlepiece.extension",
                keywords: entry.keywords + [entry.note],
                availability: availability, destination: destination)
        }
    }

    @MainActor
    private static func map(_ destination: McpPaletteDestination,
                            tool: String, argument: String?,
                            workspace: Workspace?) -> PaletteDestination {
        let userHost = workspace?.selected ?? workspace?.terminal?.sshHost
        let host = userHost.flatMap { name in
            workspace?.hosts.contains(where: { $0.name == name }) == true ? name : nil
        }
        switch destination {
        case .page(let page): return .page(page)
        case .activity(let section): return .activity(section)
        case .settings(let section): return .settings(section)
        case .approvalReview(let tab): return .approvalReview(tab)
        case .remoteServices: return .remoteServices
        case .remoteVersionCheck: return .remoteVersionCheck(alias: argument)
        case .monitor(let section): return .monitor(section)
        case .topology: return .openTopology
        case .openExecution: return .openExecution(host: nil)
        case .executionForm(let mode):
            if tool == "local_exec" || tool == "local_environment_inspect" {
                return .executionForm(mode, host: "local")
            }
            return .executionForm(mode, host: mode == .single ? host : nil)
        case .openPlaybooks: return .openPlaybooks
        case .newHost: return .newHost
        case .newTunnel: return .newTunnel(host: nil)
        case .openFiles: return .openFiles
        case .riskCheck:
            return .riskCheck(command: argument, host: host)
        case .fileProperties:
            return .fileProperties(host: host, path: argument)
        case .hostContext(let tab):
            let target = argument ?? host ?? workspace?.hosts.first?.name
            if let target, workspace?.hosts.contains(where: { $0.name == target }) == true {
                return .hostContext(host: target, tab: tab)
            }
            return .searchHosts
        case .retainedHost, .removeHost:
            let target = argument ?? host
            if let target, workspace?.hosts.contains(where: { $0.name == target }) == true {
                return .hostLocate(target)
            }
            return .searchHosts
        case .approvalRequest:
            if let argument, workspace?.approvals.contains(where: { $0.id == argument }) == true {
                return .approval(argument)
            }
            return .approvalQueue
        case .snippetRun:
            if let argument, let snippet = workspace?.snippets.snippets.first(where: { $0.name == argument }) {
                return .snippetRun(snippet)
            }
            return .settings(.snippets)
        case .orderedSFTPBatch:
            return .orderedSFTPBatch(host: host)
        case .fileOperations:
            if tool == "ssh_sftp_chmod", McpPaletteCondition.orderedSFTP.availability(in: workspace).isEnabled {
                return .filePermissions(host: host, path: argument)
            }
            if McpPaletteCondition.orderedSFTP.availability(in: workspace).isEnabled,
               argument != nil || workspace?.terminal?.canUseFiles != true {
                return .orderedSFTPBatch(host: host, checksumPath: argument)
            }
            return .openFiles
        case .binaryFile(let entry):
            return .binaryFile(entry, host: host, path: argument)
        case .openTunnels: return .activity(.tunnels)
        case .jobs(let section): return .jobs(section, taskID: argument)
        case .session(.persistent): return .session(.persistent(id: argument))
        case .session(.resident): return .session(.resident(id: argument))
        case .session(.createPersistent): return .session(.createPersistent(host: argument ?? host))
        case .session(.createResident): return .session(.createResident(environment: argument))
        case .session(.occupancy): return .session(.occupancy)
        case .settingsSnippets: return .settings(.snippets)
        case .settingsDiagnostics: return .settings(.diagnostics)
        case .settingsConfigSync: return .settings(.configSync)
        case .settingsSecurity: return .settings(.security)
        case .settingsTerminalRules: return .settings(.terminalRules)
        case .settingsConnection: return .settings(.connection)
        case .settingsNotifications: return .settings(.notifications)
        case .importConfig: return .importConfig
        case .overview: return .activity(.overview)
        }
    }
}


// Navigation arguments are prefilled as text and require an action in the destination.
// Only an exact tool name enables the argument syntax, preserving fuzzy search.
private struct McpDestinationRequest {
    let entry: McpPaletteEntry
    let argument: String

    init?(query: String, entries: [McpPaletteEntry]) {
        let raw = query.drop(while: \.isWhitespace)
        guard raw.hasPrefix(">") else { return nil }
        let fields = raw.dropFirst().drop(while: \.isWhitespace)
        guard let separator = fields.firstIndex(where: \.isWhitespace),
              let entry = entries.first(where: { $0.tool == fields[..<separator].lowercased() })
        else { return nil }
        let argument = fields[separator...].drop(while: \.isWhitespace)
        guard !argument.isEmpty else { return nil }
        switch entry.destination {
        case .binaryFile, .fileOperations, .fileProperties, .riskCheck, .retainedHost, .removeHost, .hostContext, .remoteVersionCheck,
             .approvalRequest, .snippetRun, .jobs(.exec), .session(.persistent), .session(.resident),
             .session(.createPersistent), .session(.createResident):
            break
        default: return nil
        }
        self.entry = entry
        self.argument = String(argument)
    }
}
