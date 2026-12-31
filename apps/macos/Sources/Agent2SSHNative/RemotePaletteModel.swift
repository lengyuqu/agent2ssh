import Foundation

struct RemotePaletteScope: Equatable {
    let workspace: ObjectIdentifier
    let instance: UUID
    let revision: UUID?
    let service: String?

    @MainActor
    init(_ workspace: Workspace) {
        self.workspace = ObjectIdentifier(workspace)
        instance = workspace.instanceToken
        revision = workspace.hostRevision
        service = workspace.remoteServiceName
    }

    @MainActor
    func matches(_ workspace: Workspace) -> Bool {
        service != nil && revision != nil && workspace.isPresentedService && self == Self(workspace)
    }
}

struct RemotePaletteHost: Equatable {
    let alias: String
    let route: SharedHostRoute?

    @MainActor
    init(_ alias: String, workspace: Workspace) {
        self.alias = alias
        route = workspace.sharedHostRoute(alias)
    }

    init(alias: String, route: SharedHostRoute?) {
        self.alias = alias
        self.route = route
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.alias == rhs.alias && lhs.route?.profiles == rhs.route?.profiles
            && lhs.route?.proxies == rhs.route?.proxies
    }

    @MainActor
    func matches(_ workspace: Workspace) -> Bool {
        route != nil && workspace.hosts.contains { $0.name == alias } && self == Self(alias, workspace: workspace)
    }
}

struct RemotePaletteRequest: Equatable {
    static let notification = Notification.Name("Agent2SSH.remotePalette")
    enum HostAction: Equatable { case locate, execute, files, ping, backgroundTask, remove }
    enum HostTerminalAction: Equatable { case open, focus(UUID) }

    enum FileAction: Equatable {
        case properties, read, write, advanced, chmod, batch, list, upload, download, mkdir, rename, remove, rmdir, removeTree
    }

    enum PlaybookSection: Hashable { case list, edit, preview, run, delete }

    enum BatchAction: Equatable { case execute, compare, background }
    enum TunnelAction: Equatable { case control, remove }
    enum SnippetAction: Equatable { case save, delete }

    enum Action: Equatable {
        case module(NavigationModule)
        case host(HostAction, RemotePaletteHost)
        case hostTerminal(HostTerminalAction, RemotePaletteHost)
        case terminal(UUID, RemotePaletteHost)
        case approval(Approval, RemotePaletteHost?)
        case tasks(String?)
        case transfers
        case addHost
        case connection(RemoteConnectionAction?, RemotePaletteHost)
        case batch(BatchAction, RemotePaletteHost?)
        case localExecution(SingleTarget)
        case risk(RemotePaletteHost?)
        case addTunnel(RemotePaletteHost?)
        case tunnel(TunnelAction, ForwardRule?)
        case snippetEditor(SnippetAction, Snippet?)
        case management(RemoteManagementDestination)
        case policy(ApprovalReviewTab)
        case auditExport
        case monitor(ServiceMonitorSection)
        case serviceRegistry(RemotePaletteRegistryAction)
        case file(FileAction, RemotePaletteHost, path: String?)
        case playbooks(PlaybookSection, name: String?)
        case playbookRuns(UUID?)
        case session(SessionNavigation, RemotePaletteHost?)
        case containerRuntime
        case snippets
        case snippet(Snippet, RemotePaletteHost?)
        case unavailable
    }

    let scope: RemotePaletteScope
    let action: Action

    @MainActor
    func availability(in workspace: Workspace) -> PaletteAvailability {
        guard scope.matches(workspace) else { return .disabled(L("导航来源已变化，请重新选择。")) }
        return RemotePaletteModel.availability(of: action, in: workspace)
    }
}

@MainActor
enum RemotePaletteModel {
    static func availability(of action: RemotePaletteRequest.Action, in workspace: Workspace) -> PaletteAvailability {
        let unavailable = PaletteAvailability.disabled(L("当前服务不提供此模块"))
        let changed = PaletteAvailability.disabled(L("该主机已删除或连接配置已变化，请重新选择。"))
        let offline = PaletteAvailability.disabled(L("当前远程服务离线或尚未就绪。"))
        switch action {
        case .module(let module):
            return module.isAvailable(in: workspace) ? .enabled : unavailable
        case .host(let action, let host):
            guard host.matches(workspace) else { return changed }
            switch action {
            case .locate: return .enabled
            case .remove:
                guard workspace.remoteManagementSupported, let profile = host.route?.host,
                      workspace.canAddressForRemoval(profile) else { return unavailable }
                return .enabled
            case .execute:
                guard workspace.available else { return offline }
                return executionAvailability(workspace.execution.model, host: host.alias)
            case .files:
                return IndependentFileAPI.listingAvailable(workspace) ? .enabled : unavailable
            case .ping:
                guard workspace.supportsShared("remote.workflow.advanced") else {
                    return capability("remote.workflow.advanced", in: workspace)
                }
                return pingAvailability(workspace.execution.model, host: host.alias)
            case .backgroundTask:
                guard workspace.supportsShared("exec.tasks") else {
                    return capability("exec.tasks", in: workspace)
                }
                return executionAvailability(workspace.execution.model, host: host.alias)
            }
        case .hostTerminal(let operation, let host):
            guard workspace.remoteServiceName != nil else { return unavailable }
            guard workspace.available else { return offline }
            guard host.matches(workspace), let route = host.route else { return changed }
            guard workspace.remoteAllowsTerminal, workspace.hasSharedCapability("terminal.bound_route") else {
                return .disabled(L("当前服务不支持打开已核对路由的 SSH 终端。"))
            }
            switch operation {
            case .open:
                guard workspace.tabs.existing(for: route.host, matching: { $0.matchesBoundRoute(route) }) == nil else {
                    return .disabled(L("该主机已有终端或正在连接，请重新选择。"))
                }
            case .focus(let id):
                guard boundPane(id, route: route, in: workspace) != nil else {
                    return .disabled(L("目标窗格或标签已关闭，未切换焦点。"))
                }
            }
            return .enabled
        case .terminal(let id, let host):
            guard workspace.remoteAllowsTerminal, host.matches(workspace),
                  let session = workspace.tabs.sessions.first(where: { $0.id == id }),
                  !session.isClosed, workspace.tabs.containing(session) != nil,
                  let profile = host.route?.host, session.matches(profile) else {
                return .disabled(L("目标窗格或标签已关闭，未切换焦点。"))
            }
            return .enabled
        case .approval(let approval, let host):
            guard workspace.available, workspace.remoteOperationsSupported else { return unavailable }
            guard workspace.approvals.contains(approval), host?.matches(workspace) != false else {
                return .disabled(L("该待审批事项已不在当前待办中，未定位。"))
            }
            return .enabled
        case .tasks(let id):
            guard workspace.supportsShared("exec.tasks") else { return capability("exec.tasks", in: workspace) }
            guard id.map(McpTaskLocation.accepts) != false else {
                return .disabled(L("请输入完整的后台任务 ID。"))
            }
            return .enabled
        case .transfers:
            return capability("sftp.managed_transfers", in: workspace)
        case .file(let action, let host, let path):
            guard workspace.available else { return offline }
            guard host.matches(workspace) else { return changed }
            switch action {
            case .properties:
                if canInspectProperties(host, in: workspace) { return .enabled }
                guard workspace.supportsShared("sftp.batch.bound_route"),
                      workspace.canUseIndependentFileTools else {
                    return .disabled(L("请选择同一主机的已连接文件窗格，或使用支持绑定主机的文件批处理服务。"))
                }
                return .enabled
            case .read, .write:
                guard path?.utf8.contains(0) != true else {
                    return .disabled(L("远端文件路径无效。"))
                }
                return McpPaletteCondition.binaryFiles.availability(in: workspace)
            case .list:
                guard path == nil || path?.hasPrefix("/") == true else { return .disabled(invalidPath) }
                return IndependentFileAPI.listingAvailable(workspace) ? .enabled : unavailable
            case .upload, .download:
                guard path == nil || path?.hasPrefix("/") == true else { return .disabled(invalidPath) }
                if action == .download, let path, !FilePath.validName(String(path.split(separator: "/", omittingEmptySubsequences: false).last ?? "")) {
                    return .disabled(invalidPath)
                }
                guard IndependentFileAPI.listingAvailable(workspace), workspace.matchesDirectoryQueueProfile,
                      workspace.browserRecoveryScope != nil else { return unavailable }
                return McpPaletteCondition.all([.daemonCapability("sftp.browser.attach"),
                    .daemonCapability("sftp.terminal.client_directory")]).availability(in: workspace)
            case .advanced, .chmod, .batch, .mkdir, .rename, .remove, .rmdir, .removeTree:
                return McpPaletteCondition.orderedSFTP.availability(in: workspace)
            }
        case .playbooks(let section, let name):
            guard workspace.available else { return offline }
            guard workspace.remoteOperationsSupported else {
                return .disabled(workspace.remoteOperationsUnavailableMessage)
            }
            if name?.utf8.contains(0) == true { return .disabled(L("请输入完整的剧本名称。")) }
            if section == .edit || section == .delete {
                guard workspace.canWritePlaybooks else { return capability("playbooks.write", in: workspace) }
            }
            if section == .run {
                for required in ["playbooks.dry_run_expected", "playbooks.run_expected"] {
                    if !workspace.supportsShared(required) { return capability(required, in: workspace) }
                }
            }
            return .enabled
        case .playbookRuns:
            return capability("playbooks.runs", in: workspace)
        case .session(let target, let host):
            guard workspace.available else { return offline }
            guard workspace.remoteOperationsSupported else {
                return .disabled(workspace.remoteOperationsUnavailableMessage)
            }
            guard host?.matches(workspace) != false else { return changed }
            switch target {
            case .createPersistent:
                guard host != nil else { return .disabled(missingHost) }
            case .createResident(let environment):
                if let environment, environment != "local",
                   workspace.localEnvironments.environment(id: environment)?.isSelectable != true {
                    return .disabled(L("请先从当前服务加载并核对常驻环境。"))
                }
            case .persistent, .resident: break
            case .occupancy: return capability("sessions.usage", in: workspace)
            }
            return .enabled
        case .containerRuntime:
            guard workspace.supportsShared("containers.discover") else {
                return capability("containers.discover", in: workspace)
            }
            return workspace.remoteContainerActions ? .enabled
                : .disabled(L("远程容器操作需要新版服务、完整管理权限及 HTTPS 或回环连接。"))
        case .snippets:
            return workspace.available && workspace.remoteOperationsSupported ? .enabled : unavailable
        case .snippet(let snippet, let host):
            guard workspace.supportsShared("snippets.params") else { return unavailable }
            guard workspace.snippets.snippets.contains(snippet) else {
                return .disabled(L("该命令片段已不存在。"))
            }
            guard host?.alias == workspace.selected, host?.matches(workspace) != false else { return changed }
            guard workspace.hosts.contains(where: { workspace.sharedHostRoute($0.name) != nil }) else {
                return .disabled(L("需要至少 \(1) 台已配置主机"))
            }
            return .enabled
        case .addHost:
            return workspace.available && workspace.remoteManagementSupported && workspace.canWriteHosts
                ? .enabled : unavailable
        case .connection(let operation, let host):
            guard workspace.available else { return offline }
            guard host.matches(workspace) else { return changed }
            if let operation {
                if let issue = workspace.remoteConnectionControlIssue { return .disabled(issue) }
                guard let profile = host.route?.host,
                      workspace.remoteConnectionPlan(operation, matching: profile) != nil else {
                    return .disabled(L("当前连接状态不允许此操作。"))
                }
            } else {
                switch workspace.remoteConnectionState {
                case .permissionRequired, .unsupported: return unavailable
                default: break
                }
            }
            return .enabled
        case .batch(let operation, let host):
            guard workspace.available else { return offline }
            guard host?.matches(workspace) != false else { return changed }
            guard workspace.hosts.contains(where: { workspace.sharedHostRoute($0.name) != nil }) else {
                return .disabled(missingHost)
            }
            if operation == .background, !workspace.supportsShared("exec.multi_tasks") {
                return capability("exec.multi_tasks", in: workspace)
            }
            return batchAvailability(workspace.execution.model, host: host?.alias)
        case .localExecution(let target):
            guard workspace.supportsShared("remote.workflow.advanced") else {
                return capability("remote.workflow.advanced", in: workspace)
            }
            if case .namedEnvironment(let id) = target,
               !workspace.localEnvironments.isUsable(id: id) {
                return .disabled(L("请先从当前服务加载并核对常驻环境。"))
            }
            return executionAvailability(workspace.execution.model, target: target)
        case .risk(let host):
            guard workspace.available else { return offline }
            return host?.matches(workspace) == false ? changed : .enabled
        case .addTunnel(let host):
            guard workspace.available, workspace.remoteOperationsSupported,
                  workspace.tunnels.capability != .unsupported else { return unavailable }
            guard host?.matches(workspace) != false else { return changed }
            return workspace.hosts.contains { workspace.sharedHostRoute($0.name) != nil }
                ? .enabled : .disabled(missingHost)
        case .tunnel(let operation, let rule):
            guard workspace.available, workspace.remoteOperationsSupported,
                  workspace.tunnels.capability != .unsupported else { return unavailable }
            if operation == .control, !workspace.supportsShared("forwards.control") {
                return capability("forwards.control", in: workspace)
            }
            if let rule, workspace.tunnels.rules.filter({ $0.id == rule.id }) != [rule] {
                return .disabled(missingTunnel)
            }
            return .enabled
        case .snippetEditor(let operation, let snippet):
            guard workspace.available, workspace.remoteOperationsSupported,
                  workspace.snippets.supported, !workspace.snippets.uncertain,
                  workspace.recoveredSnippet == nil else { return unavailable }
            if let snippet, workspace.snippets.snippets.filter({ $0.name == snippet.name }) != [snippet] {
                return .disabled(L("该命令片段已不存在。"))
            }
            guard operation != .delete || snippet != nil else {
                return .disabled(L("请输入完整的片段名称。"))
            }
            return .enabled
        case .management(let destination):
            return destination.isAvailable(in: workspace) ? .enabled : unavailable
        case .policy(let tab):
            guard RemoteManagementDestination.review.isAvailable(in: workspace) else { return unavailable }
            guard workspace.approvalPolicies.editor == nil,
                  !workspace.approvalPolicies.isDirtyOrWriting else {
                return .disabled(L("请先处理当前审批策略草稿。"))
            }
            return tab == .preview && workspace.approvalPolicyTarget?.editorSupported != true
                ? unavailable : .enabled
        case .auditExport:
            guard workspace.available, workspace.remoteOperationsSupported else { return unavailable }
            return .enabled
        case .monitor:
            return workspace.remoteMetricsSupported ? .enabled : unavailable
        case .serviceRegistry(let action):
            return action.isAvailable(in: workspace) ? .enabled : unavailable
        case .unavailable:
            return unavailable
        }
    }

    static func boundPane(_ id: UUID, route: SharedHostRoute, in workspace: Workspace) -> TerminalSession? {
        workspace.tabs.sessions.first { $0.id == id && $0.isAttached && $0.matchesBoundRoute(route) }
    }

    static func executionAvailability(_ model: ExecutionModel?, host: String) -> PaletteAvailability {
        executionAvailability(model, target: .host(host))
    }

    static func executionAvailability(_ model: ExecutionModel?, target: SingleTarget) -> PaletteAvailability {
        guard let model else { return .enabled }
        if model.mode == .single, model.singleTarget == target, model.pendingPrefill == nil {
            return .enabled
        }
        guard !hasExecutionDraft(model) else {
            return .disabled(L("请先处理当前执行草稿，再从命令面板切换主机。"))
        }
        return .enabled
    }

    static func batchAvailability(_ model: ExecutionModel?, host: String?) -> PaletteAvailability {
        guard let model else { return .enabled }
        if model.mode == .batch, host == nil || model.batchSelection == Set([host].compactMap { $0 }) {
            return .enabled
        }
        return hasExecutionDraft(model)
            ? .disabled(L("请先处理当前执行草稿，再从命令面板切换主机。")) : .enabled
    }

    private static func hasExecutionDraft(_ model: ExecutionModel) -> Bool {
        model.singleWorkSnapshot != nil || !model.singleCommand.isEmpty
            || !model.stdinText.isEmpty || model.stdinFileURL != nil || model.stdinFileLoading
            || !model.reasonText.isEmpty || !model.changeIdText.isEmpty || !model.sideEffectText.isEmpty
            || model.force || model.singleTimeoutText != "60" || model.maxOutputMiBText != "4"
            || model.maxOutputBytesText != nil || model.batchWorkSnapshot != nil || !model.batchSelection.isEmpty
            || model.batchTimeoutText != "60" || !model.pingSelection.isEmpty
            || model.pingTimeoutText != "5" || model.pendingPrefill != nil || model.singleBusy
            || model.batchBusy || model.pingPhase.isActive
    }

    static func pingAvailability(_ model: ExecutionModel?, host: String) -> PaletteAvailability {
        guard let model else { return .enabled }
        if model.mode == .ping, model.pingSelection == [host] { return .enabled }
        return hasExecutionDraft(model)
            ? .disabled(L("请先处理当前执行草稿，再从命令面板切换主机。")) : .enabled
    }

    static func canInspectProperties(_ host: RemotePaletteHost, in workspace: Workspace) -> Bool {
        guard workspace.supportsShared("sftp.terminal.advanced"), let pane = workspace.terminal,
              pane.host == host.alias, let profile = host.route?.host, pane.matches(profile),
              pane.canUseFiles, pane.files.revision == workspace.hostRevision else { return false }
        return true
    }

    private static func capability(_ name: String, in workspace: Workspace) -> PaletteAvailability {
        guard workspace.available else { return .disabled(L("当前远程服务离线或尚未就绪。")) }
        return workspace.supportsShared(name) ? .enabled
            : .disabled(L("当前服务的版本或访问权限未提供 \(name) 能力。"))
    }

    static func commands(for workspace: Workspace, query: String) -> [PaletteCommand] {
        let scope = RemotePaletteScope(workspace)
        let selected = selectedHost(in: workspace)
        var rows = NavigationModule.shortcuts.map { module in
            let action: RemotePaletteRequest.Action
            switch (module, selected) {
            case (.hosts, .some(let host)): action = .host(.locate, host)
            case (.execute, .some(let host)): action = .host(.execute, host)
            case (.files, .some(let host)): action = .host(.files, host)
            case (.execute, .none), (.files, .none): action = .unavailable
            default: action = .module(module)
            }
            return row("module:\(module.id)", .pages, module.title, L("打开当前服务中的模块"),
                       module.icon, [module.id, "navigate", L("导航")], action, scope, workspace,
                       shortcut: module.shortcutHint,
                       refusal: action == .unavailable ? missingHost : nil)
        }
        for host in workspace.hosts {
            let target = RemotePaletteHost(host.name, workspace: workspace)
            let keywords = [host.name, host.host, host.user ?? "", host.group ?? "", host.env ?? "",
                            host.role ?? "", host.owner ?? "", "host", L("主机")] + (host.tags ?? [])
            let pane = target.route.flatMap { route in
                workspace.tabs.existing(for: route.host, matching: { $0.isAttached && $0.matchesBoundRoute(route) })
            }
            let terminalAction = pane.map { RemotePaletteRequest.HostTerminalAction.focus($0.id) } ?? .open
            let terminalTitle = pane == nil ? L("打开主机终端：\(host.name)") : L("聚焦主机终端：\(host.name)")
            rows += [
                row("host-locate:\(host.name)", .hosts, L("在主机栏定位：\(host.name)"),
                    host.address, "sidebar.left", keywords + ["locate", L("定位")],
                    .host(.locate, target), scope, workspace),
                row("host-terminal:\(host.name)", .hosts, terminalTitle,
                    host.address, "terminal", keywords + ["ssh", "terminal", L("终端")],
                    .hostTerminal(terminalAction, target), scope, workspace),
                row("host-execution:\(host.name)", .hosts, L("预填主机执行：\(host.name)"),
                    host.address, "play.rectangle", keywords + ["exec", L("执行")],
                    .host(.execute, target), scope, workspace),
                row("host-files:\(host.name)", .hosts, L("打开主机文件：\(host.name)"),
                    host.address, "folder", keywords + ["files", "sftp", L("文件")],
                    .host(.files, target), scope, workspace),
            ]
        }

        for tab in workspace.tabs.tabs {
            let active = tab.active
            let host = RemotePaletteHost(active.host, workspace: workspace)
            rows.append(row("tab:\(tab.id.uuidString)", .terminal, L("切换到标签：\(tab.title)"),
                            active.address, "rectangle.on.rectangle",
                            ["tab", "terminal", L("终端"), L("标签")] + tab.sessions.map(\.host),
                            .terminal(active.id, host), scope, workspace))
            if tab.sessions.count > 1 {
                for session in tab.sessions {
                    let target = RemotePaletteHost(session.host, workspace: workspace)
                    rows.append(row("pane:\(session.id.uuidString)", .terminal, L("聚焦窗格：\(session.title)"),
                                    session.address, "rectangle.split.2x1", [session.host, "terminal", "pane", L("窗格")],
                                    .terminal(session.id, target), scope, workspace))
                }
            }
        }

        for approval in workspace.approvals {
            let reference = "#" + String(approval.id.prefix(8))
            let host = knownHost(approval.host, in: workspace)
            rows.append(row("approval:\(approval.id)", .approvals, L("定位待审批：\(approval.host) · \(reference)"),
                            L("风险 \(approval.riskLevel) · 只定位审批卡片，不提交批准或拒绝"),
                            "checkmark.shield", [approval.id, approval.host, "approval", L("审批")],
                            .approval(approval, host), scope, workspace))
        }

        let taskID = taskQuery(query)
        rows.append(row("jobs:exec", .tools, taskID == nil ? L("后台执行") : L("定位后台任务：\(taskID ?? "")"),
                        scope.service ?? "", "list.bullet.rectangle",
                        ["task", "tasks", "job", L("任务")], .tasks(taskID), scope, workspace))
        rows.append(row("settings:snippets", .snippets, L("命令片段"), scope.service ?? "", "text.badge.plus",
                        ["snippet", "snippets", L("片段")], .snippets, scope, workspace))
        for snippet in workspace.snippets.snippets {
            rows.append(row("snippet:\(snippet.name)", .snippets, L("打开片段预览：\(snippet.name)"),
                            snippet.description ?? "", "text.badge.plus", ["snippet", L("片段")],
                            .snippet(snippet, selected), scope, workspace))
        }
        return rows
    }

    static func taskQuery(_ query: String) -> String? {
        let terms = query.split(whereSeparator: \.isWhitespace)
        if terms.count == 1, McpTaskLocation.accepts(String(terms[0])) { return String(terms[0]) }
        guard terms.count == 2, ["task", "tasks", "任务"].contains(terms[0].lowercased()) else { return nil }
        return String(terms[1])
    }

    private static func row(_ id: String, _ group: PaletteGroup, _ title: String, _ detail: String,
                            _ image: String, _ keywords: [String], _ action: RemotePaletteRequest.Action,
                            _ scope: RemotePaletteScope, _ workspace: Workspace, shortcut: String? = nil,
                            refusal: String? = nil) -> PaletteCommand {
        let request = RemotePaletteRequest(scope: scope, action: action)
        return PaletteCommand(id: id, group: group, title: title, detail: detail,
                              shortcut: shortcut, systemImage: image, keywords: keywords,
                              availability: refusal.map(PaletteAvailability.disabled) ?? request.availability(in: workspace),
                              destination: .remote(request))
    }

    private static var missingHost: String { L("请先选择当前远程服务中的主机。") }
    private static var noNativeRoute: String { L("当前远程服务的命令面板没有此 MCP 工具的入口。") }

    private static func selectedHost(in workspace: Workspace) -> RemotePaletteHost? {
        workspace.selected.map { RemotePaletteHost($0, workspace: workspace) }
    }

    private static func knownHost(_ alias: String, in workspace: Workspace) -> RemotePaletteHost? {
        workspace.hosts.contains { $0.name == alias } ? RemotePaletteHost(alias, workspace: workspace) : nil
    }

    static func mcpCommands(query: String, workspace: Workspace) -> [PaletteCommand] {
        let scope = RemotePaletteScope(workspace)
        let directory = McpPaletteDirectory.entries
        let input = RemoteMcpPaletteQuery(query, tools: Set(directory.map(\.tool)))
        let candidates = input.tool.flatMap { tool in directory.first { $0.tool == tool }.map { [$0] } }
            ?? PaletteSearch.mcpResults(directory, query: query)
        return candidates.compactMap { entry in
            let route = mcpAction(tool: entry.tool, argument: input.argument, workspace: workspace)
            if input.tool == nil, PaletteSearch.mcpTerm(query).isEmpty, excludedTools[entry.tool] != nil { return nil }
            let detail: String
            switch route.action {
            case .unavailable:
                detail = "\(entry.title) · \(entry.summary)"
            default:
                detail = "\(entry.title) · " + L("打开、定位或预填原生界面，操作须在目标界面确认。")
            }
            return row("mcp:\(entry.tool)", .mcp, entry.tool, detail,
                       "puzzlepiece.extension", entry.keywords, route.action, scope, workspace, refusal: route.refusal)
        }
    }

    static var excludedTools: [String: String] {
        [
            "local_task": L("请在所选服务所在的机器使用 agent2ssh local task 或 MCP local_task。"),
            "local_environment_inspect": L("请在所选服务的执行环境目录查看环境，或用该服务的 CLI 查询程序版本。"),
            "ssh_load_tools": L("此工具只更改 MCP 客户端会话中加载的工具组。"),
            "ssh_events_subscribe": L("此工具维护 MCP 客户端会话的事件订阅和游标。"),
            "ssh_host_info": L("连接档案与共享记忆仅在本机服务可用。"),
            "ssh_host_update": L("连接档案与共享记忆仅在本机服务可用。"),
            "ssh_memory_search": L("连接档案与共享记忆仅在本机服务可用。"),
            "ssh_memory_read": L("连接档案与共享记忆仅在本机服务可用。"),
            "ssh_memory_write": L("连接档案与共享记忆仅在本机服务可用。"),
            "ssh_memory_history": L("连接档案与共享记忆仅在本机服务可用。"),
        ]
    }

    private static var invalidPath: String { L("远端文件路径无效。") }

    private static var missingTunnel: String { L("当前服务中未找到所指定的隧道。") }
    private static var invalidObjectID: String { L("请输入完整的对象 UUID。") }

    private static func fileArgument(_ argument: String?, workspace: Workspace) -> (RemotePaletteHost, String?)? {
        guard let argument else { return selectedHost(in: workspace).map { ($0, nil) } }
        let aliases = workspace.hosts.map(\.name).sorted { $0.count > $1.count }
        for alias in aliases where argument.hasPrefix(alias) {
            let suffix = argument.dropFirst(alias.count)
            guard suffix.isEmpty || suffix.first?.isWhitespace == true else { continue }
            let path = suffix.drop(while: \.isWhitespace)
            return (RemotePaletteHost(alias, workspace: workspace), path.isEmpty ? nil : String(path))
        }
        if argument.hasPrefix("/"), let host = selectedHost(in: workspace) {
            return (host, argument)
        }
        return (RemotePaletteHost(argument, workspace: workspace), nil)
    }

    private static func mcpAction(tool: String, argument: String?, workspace: Workspace)
        -> (action: RemotePaletteRequest.Action, refusal: String?) {
        let host = argument.map { RemotePaletteHost($0, workspace: workspace) } ?? selectedHost(in: workspace)
        let unexpected = (RemotePaletteRequest.Action.unavailable, L("此工具入口不接受附加参数。"))
        switch tool {
        case "ssh_import_config":
            return argument == nil ? (.management(.importSSH), nil) : unexpected
        case "ssh_add_host":
            return argument == nil ? (.addHost, nil) : unexpected
        case "ssh_remove_host":
            guard argument != nil, let host else { return (.unavailable, missingHost) }
            return (.host(.remove, host), nil)
        case "ssh_connect", "ssh_disconnect", "ssh_connection_status":
            guard let host else { return (.unavailable, missingHost) }
            let operation: RemoteConnectionAction? = switch tool {
            case "ssh_connect": .connect
            case "ssh_disconnect": .disconnect
            default: nil
            }
            return (.connection(operation, host), nil)
        case "ssh_exec_multi", "ssh_exec_compare", "ssh_task_start_multi":
            let operation: RemotePaletteRequest.BatchAction = switch tool {
            case "ssh_exec_multi": .execute
            case "ssh_exec_compare": .compare
            default: .background
            }
            return (.batch(operation, argument == nil ? nil : host), nil)
        case "local_exec":
            guard let argument, argument != "local" else { return (.localExecution(.local), nil) }
            guard argument.hasPrefix("local:"), !argument.utf8.contains(0) else {
                return (.unavailable, L("请先从当前服务加载并核对常驻环境。"))
            }
            return (.localExecution(.namedEnvironment(argument)), nil)
        case "ssh_risk_check":
            return (.risk(host), nil)
        case "ssh_exec", "ssh_preview_exec", "ssh_ping", "ssh_task_start":
            let target = argument.map { RemotePaletteHost($0, workspace: workspace) } ?? selectedHost(in: workspace)
            guard let target else { return (.unavailable, missingHost) }
            let action: RemotePaletteRequest.HostAction
            switch tool {
            case "ssh_ping": action = .ping
            case "ssh_task_start": action = .backgroundTask
            default: action = .execute
            }
            return (.host(action, target), nil)
        case "ssh_sftp_stat", "ssh_sftp_read", "ssh_sftp_write", "ssh_sftp_file", "ssh_sftp_chmod", "ssh_sftp_batch",
             "ssh_sftp_ls", "ssh_sftp_upload", "ssh_sftp_download", "ssh_sftp_mkdir", "ssh_sftp_rename",
             "ssh_sftp_rm", "ssh_sftp_rmdir", "ssh_sftp_rm_rf":
            guard let (host, path) = fileArgument(argument, workspace: workspace) else {
                return (.unavailable, missingHost)
            }
            guard path?.utf8.contains(0) != true, tool != "ssh_sftp_batch" || path == nil else {
                return (.unavailable, L("远端文件路径无效。"))
            }
            let action: RemotePaletteRequest.FileAction
            switch tool {
            case "ssh_sftp_stat": action = .properties
            case "ssh_sftp_read": action = .read
            case "ssh_sftp_write": action = .write
            case "ssh_sftp_file": action = .advanced
            case "ssh_sftp_chmod": action = .chmod
            case "ssh_sftp_ls": action = .list
            case "ssh_sftp_upload": action = .upload
            case "ssh_sftp_download": action = .download
            case "ssh_sftp_mkdir": action = .mkdir
            case "ssh_sftp_rename": action = .rename
            case "ssh_sftp_rm": action = .remove
            case "ssh_sftp_rmdir": action = .rmdir
            case "ssh_sftp_rm_rf": action = .removeTree
            default: action = .batch
            }
            return (.file(action, host, path: path), nil)
        case "ssh_list_hosts":
            guard let argument else { return (.module(.hosts), nil) }
            return (.host(.locate, .init(argument, workspace: workspace)), nil)
        case "ssh_approval_respond", "ssh_approval_list":
            guard let argument else { return (.module(.approvals), nil) }
            guard let approval = workspace.approvals.first(where: { $0.id == argument }) else {
                return (.unavailable, L("该待审批事项已不在当前待办中，未定位。"))
            }
            return (.approval(approval, knownHost(approval.host, in: workspace)), nil)
        case "ssh_task_list", "ssh_task_status", "ssh_task_poll", "ssh_task_result", "ssh_task_stop":
            return (.tasks(argument), nil)
        case "ssh_transfer" where argument == nil:
            return (.transfers, nil)
        case "ssh_playbook_list":
            return (.playbooks(.list, name: argument), nil)
        case "ssh_playbook_save":
            return (.playbooks(.edit, name: argument), nil)
        case "ssh_playbook_delete":
            guard let argument else { return (.unavailable, L("请输入完整的剧本名称。")) }
            return (.playbooks(.delete, name: argument), nil)
        case "ssh_playbook_dry_run":
            return (.playbooks(.preview, name: argument), nil)
        case "ssh_playbook_run":
            return (.playbooks(.run, name: argument), nil)
        case "ssh_playbook_status":
            let id = argument.flatMap(UUID.init(uuidString:))
            guard argument == nil || id != nil else { return (.unavailable, invalidObjectID) }
            return (.playbookRuns(id), nil)
        case "ssh_session_list", "ssh_session_read", "ssh_session_write", "ssh_session_close",
             "resident_session_exec", "resident_session_close":
            guard argument.map({ UUID(uuidString: $0) != nil }) != false else {
                return (.unavailable, invalidObjectID)
            }
            let target: SessionNavigation = tool.hasPrefix("resident_")
                ? .resident(id: argument) : .persistent(id: argument)
            return (.session(target, nil), nil)
        case "ssh_session_usage":
            return argument == nil ? (.session(.occupancy, nil), nil) : unexpected
        case "ssh_session_open":
            let host = argument.map { RemotePaletteHost($0, workspace: workspace) } ?? selectedHost(in: workspace)
            return (.session(.createPersistent(host: host?.alias), host), nil)
        case "resident_session_open":
            return (.session(.createResident(environment: argument ?? "local"), nil), nil)
        case "containers_start_service" where argument == nil:
            return (.containerRuntime, nil)
        case "ssh_snippet_list" where argument == nil:
            return (.snippets, nil)
        case "ssh_snippet_run":
            guard let argument else { return (.snippets, nil) }
            guard let snippet = workspace.snippets.snippets.first(where: { $0.name == argument }) else {
                return (.unavailable, L("该命令片段已不存在。"))
            }
            return (.snippet(snippet, selectedHost(in: workspace)), nil)
        case "ssh_snippet_save", "ssh_snippet_delete":
            let operation: RemotePaletteRequest.SnippetAction = tool == "ssh_snippet_save" ? .save : .delete
            guard let argument else { return (.snippetEditor(operation, nil), nil) }
            let matches = workspace.snippets.snippets.filter { $0.name == argument }
            guard matches.count == 1, let snippet = matches.first else {
                return (.unavailable, L("该命令片段已不存在。"))
            }
            return (.snippetEditor(operation, snippet), nil)
        case "ssh_audit":
            return argument == nil ? (.module(.audit), nil) : unexpected
        case "ssh_audit_export":
            return argument == nil ? (.auditExport, nil) : unexpected
        case "ssh_forward_list":
            return argument == nil ? (.module(.tunnels), nil) : unexpected
        case "ssh_forward_add":
            return (.addTunnel(host), nil)
        case "ssh_forward_control", "ssh_forward_remove":
            let operation: RemotePaletteRequest.TunnelAction = tool == "ssh_forward_control" ? .control : .remove
            guard let argument else { return (.tunnel(operation, nil), nil) }
            guard let id = UUID(uuidString: argument) else { return (.unavailable, invalidObjectID) }
            let matches = workspace.tunnels.rules.filter { $0.id == id }
            guard matches.count == 1, let rule = matches.first else { return (.unavailable, missingTunnel) }
            return (.tunnel(operation, rule), nil)
        case "ssh_approval_policies_list", "ssh_approval_check":
            guard argument == nil else { return unexpected }
            return (.policy(tool == "ssh_approval_check" ? .preview : .policies), nil)
        case "ssh_config_export", "ssh_config_import", "ssh_config_import_preview":
            return argument == nil ? (.management(.settings(.team)), nil) : unexpected
        case "ssh_sync_diff", "ssh_sync_export":
            return argument == nil ? (.management(.settings(.sshSync)), nil) : unexpected
        case "ssh_doctor":
            guard argument == nil || argument == workspace.remoteServiceName else {
                return (.unavailable, L("请输入当前远程服务的完整别名。"))
            }
            return (.management(.settings(.doctor)), nil)
        case "ssh_webhook_config":
            return argument == nil ? (.management(.settings(.webhook)), nil) : unexpected
        case "ssh_redact_rule_list", "ssh_redact_rule_add", "ssh_redact_rule_update", "ssh_redact_rule_remove",
             "ssh_redact_rule_reset":
            return argument == nil ? (.management(.settings(.redaction)), nil) : unexpected
        case "ssh_highlight_rule_list", "ssh_highlight_rule_add", "ssh_highlight_rule_update",
             "ssh_highlight_rule_remove", "ssh_highlight_rule_reset":
            return argument == nil ? (.management(.settings(.highlights)), nil) : unexpected
        case "ssh_algo_prefs_get", "ssh_algo_prefs_set", "ssh_algo_prefs_clear":
            return argument == nil ? (.management(.settings(.algorithms)), nil) : unexpected
        case "ssh_gate_status":
            return argument == nil ? (.module(.dashboard), nil) : unexpected
        case "ssh_metrics", "ssh_metrics_trend", "ssh_health_snapshot":
            guard argument == nil else { return unexpected }
            let section: ServiceMonitorSection = switch tool {
            case "ssh_metrics": .current
            case "ssh_metrics_trend": .trend
            default: .snapshot
            }
            return (.monitor(section), nil)
        case "ssh_list_daemons", "ssh_daemons_view":
            return argument == nil ? (.serviceRegistry(.list), nil) : unexpected
        case "ssh_daemon_diagnose", "ssh_daemon_version_check":
            guard argument == nil || argument == workspace.remoteServiceName else {
                return (.unavailable, L("请输入当前远程服务的完整别名。"))
            }
            return (.serviceRegistry(tool == "ssh_daemon_diagnose" ? .diagnose : .version), nil)
        default:
            return (.unavailable, excludedTools[tool] ?? noNativeRoute)
        }
    }
}

struct RemoteMcpPaletteQuery {
    let tool: String?
    let argument: String?

    init(_ query: String, tools: Set<String>) {
        let term = query.drop(while: \.isWhitespace).dropFirst().drop(while: \.isWhitespace)
        let name = term.prefix(while: { !$0.isWhitespace }).lowercased()
        tool = tools.contains(name) ? name : nil
        let rawArgument = term.dropFirst(name.count).drop(while: \.isWhitespace)
        argument = tool != nil && !rawArgument.isEmpty ? String(rawArgument) : nil
    }
}
