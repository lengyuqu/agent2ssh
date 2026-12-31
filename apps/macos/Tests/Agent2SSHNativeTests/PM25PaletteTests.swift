import Foundation
import Testing
@testable import Agent2SSHNative

/// Reads the authoritative Rust catalog instead of hand-copying tool names.
/// Both `CATALOG` (group + hints) and `tool_definitions()` (registered tools)
/// are parsed so a missing, extra or duplicated tool fails the Swift suite.
private enum RustCatalogReader {
    struct Table {
        let catalog: [String]
        let core: [String]
        let admin: [String]
        let registered: [String]
    }

    static func load() throws -> Table {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let catalogSource = try String(
            contentsOf: root.appending(path: "src-tauri/src/bin/agent2ssh_mcp/catalog.rs"),
            encoding: .utf8)
        let start = try #require(catalogSource.range(of: "const CATALOG: &[(&str, Group, u8)] = &[")?.upperBound)
        let end = try #require(catalogSource[start...].range(of: "\n];")?.lowerBound)
        let block = String(catalogSource[start..<end])
        let row = try NSRegularExpression(
            pattern: #"\("([a-z0-9_]+)",\s*(Core|Ops|Admin|Rules|Diagnostics),"#)
        var catalog: [String] = []
        var core: [String] = []
        var admin: [String] = []
        for match in row.matches(in: block, range: NSRange(location: 0, length: block.utf16.count)) {
            guard let nameRange = Range(match.range(at: 1), in: block),
                  let groupRange = Range(match.range(at: 2), in: block) else { continue }
            let name = String(block[nameRange])
            catalog.append(name)
            if block[groupRange] == "Core" { core.append(name) }
            if block[groupRange] == "Admin" { admin.append(name) }
        }
        let toolsSource = try String(
            contentsOf: root.appending(path: "src-tauri/src/bin/agent2ssh_mcp/tools.rs"),
            encoding: .utf8)
        let defsStart = try #require(toolsSource.range(of: "pub(super) fn tool_definitions()")?.upperBound)
        let defsEnd = try #require(toolsSource[defsStart...].range(of: "])")?.lowerBound)
        let defs = String(toolsSource[defsStart..<defsEnd])
        let field = try NSRegularExpression(pattern: #""name":\s*"([a-z0-9_]+)""#)
        let registered = field.matches(in: defs, range: NSRange(location: 0, length: defs.utf16.count))
            .compactMap { match -> String? in
                guard let range = Range(match.range(at: 1), in: defs) else { return nil }
                return String(defs[range])
            }
        return Table(catalog: catalog, core: core, admin: admin, registered: registered)
    }
}


private func paletteHost(_ name: String, address: String, user: String = "ops",
                         tags: [String] = [], group: String? = nil) -> Agent2SSHNative.Host {
    Agent2SSHNative.Host(name: name, host: address, user: user, port: 22, tags: tags, group: group)
}

@Suite @MainActor
struct PM25PaletteTests {
    private func seededWorkspace() -> Workspace {
        let ws = Workspace()
        ws.seedForTest(
            hosts: [paletteHost("api-prod", address: "10.0.0.8", tags: ["生产", "web"], group: "prod"),
                    paletteHost("db-staging", address: "10.0.0.9", user: "dba", tags: ["数据库"], group: "dev")],
            connections: [Connection(host: "api-prod", connected: true, healthy: true,
                                     reconnecting: false, lastError: nil)],
            proxies: [], approvals: [], online: true, hostsLoaded: true,
            version: "0.6.0", capabilities: ["containers.discover", "sftp.terminal", "approvals.write"])
        return ws
    }

    @Test func opensWithDocumentedCommandSurfaceAndNoForbiddenAction() throws {
        let ws = seededWorkspace()
        let commands = PaletteModel.commands(for: ws)
        let titles = commands.map(\.title)
        #expect(titles.contains { $0.contains("打开主机终端：api-prod") })
        #expect(titles.contains { $0.contains("在主机栏定位：db-staging") })
        #expect(titles.contains { $0.contains("执行命令") })
        let playbooks = commands.first { $0.id == "tool:playbooks" }
        #expect(playbooks?.title == L("剧本…"))
        #expect(playbooks?.destination == .openPlaybooks)
        #expect(titles.contains { $0.contains("连接拓扑") })
        #expect(titles.contains { $0.contains("概览") })
        #expect(titles.contains { $0.contains("录制与回放") })
        #expect(titles.contains { $0.contains("容器") })
        #expect(titles.contains { $0.contains("设置：外观") || $0.contains("设置：诊断") })
        // No decision, deletion, reset or execute action destinations exist.
        for command in commands {
            switch command.destination {
            case .module, .remote, .approval, .approvalQueue, .hostLocate, .hostConnect, .hostContext, .selectSession, .openExecution, .openPlaybooks,
                 .riskCheck, .fileProperties, .snippetRun,
                 .openTopology, .newHost, .importConfig, .newTunnel, .openFiles, .independentFiles, .binaryFile, .filePermissions, .orderedSFTPBatch, .executionForm, .jobs, .session, .openBroadcast,
                 .insertSnippet, .searchHosts, .toggleSidebar, .toggleApprovals, .layoutPalette,
                 .layoutMode, .newTab, .localEnvironment, .refreshLocalEnvironments, .split, .refresh, .page, .activity, .settings, .webDavSync, .approvalReview, .remoteServices, .remoteVersionCheck, .monitor:
                break
            }
            #expect(command.destination != .approval("x") || command.isEnabled)
        }
        let source = try String(contentsOf: sourceURL("PaletteModel.swift"), encoding: .utf8)
        let enumStart = try #require(source.range(of: "enum PaletteDestination")?.lowerBound)
        let enumEnd = try #require(source.range(of: "enum PaletteAvailability")?.lowerBound)
        let enumText = source[enumStart..<enumEnd].lowercased()
        for forbidden in ["approve", "reject", "delete", "remove", "resetconfig", "runcommand", "execute("] {
            #expect(!enumText.contains(forbidden), "命令面板目标不得包含 \(forbidden)")
        }
    }

    @Test func chineseAndEnglishSearchAreCaseInsensitiveAcrossHostFields() throws {
        let ws = seededWorkspace()
        let commands = PaletteModel.commands(for: ws)
        let chinese = PaletteSearch.filter(commands, query: "生产")
        #expect(!chinese.isEmpty)
        #expect(chinese.allSatisfy { $0.group == .hosts || $0.title.contains("生产") || $0.detail.contains("生产") })
        #expect(chinese.contains { $0.id == "host-connect:api-prod" || $0.id == "host-locate:api-prod" })
        let upper = PaletteSearch.filter(commands, query: "API-PROD")
        #expect(upper.contains { $0.id == "host-connect:api-prod" })
        let byAddress = PaletteSearch.filter(commands, query: "10.0.0.9")
        #expect(byAddress.contains { $0.id == "host-connect:db-staging" })
        let byUser = PaletteSearch.filter(commands, query: "dba")
        #expect(byUser.contains { $0.id == "host-locate:db-staging" })
        let byTag = PaletteSearch.filter(commands, query: "数据库")
        #expect(byTag.contains { $0.id == "host-connect:db-staging" })
        let byEnglishPurpose = PaletteSearch.filter(commands, query: "terminal topology")
        #expect(byEnglishPurpose.isEmpty, "Unrelated terms must not match a single command")
        let caseInsensitiveAction = PaletteSearch.filter(commands, query: "playbooks")
        #expect(caseInsensitiveAction.contains { $0.destination == .openPlaybooks })
        // Multi-token AND.
        let both = PaletteSearch.filter(commands, query: "api 终端")
        #expect(both.contains { $0.id == "host-connect:api-prod" })
        #expect(both.allSatisfy { $0.title.localizedCaseInsensitiveContains("api") || $0.detail.localizedCaseInsensitiveContains("api") || $0.keywords.contains { $0.localizedCaseInsensitiveContains("api") } })
    }

    @Test func disabledActionsExplainWhyInsteadOfExecuting() throws {
        let ws = Workspace()
        ws.seedForTest(hosts: [], online: false, hostsLoaded: true)
        let commands = PaletteModel.commands(for: ws)
        let disabled = commands.filter { !$0.isEnabled }
        #expect(!disabled.isEmpty)
        for command in disabled {
            let reason = try #require(command.availability.reason)
            #expect(!reason.isEmpty)
        }
        let container = try #require(commands.first { $0.destination == .activity(.containers) })
        #expect(!container.isEnabled)
        #expect(container.availability.reason?.contains("容器") == true)
    }

    @Test func selectionIsKeyedByIDAndRevisionChangeInvalidatesOldTargets() throws {
        let ws = seededWorkspace()
        let commands = PaletteModel.commands(for: ws)
        var state = PaletteState(openedRevision: UUID())
        state.refresh(results: commands)
        let initial = try #require(state.selectedID)
        #expect(state.selected(in: commands)?.id == initial)
        // Move down wraps through the list.
        state.move(1, results: commands)
        let second = try #require(state.selectedID)
        #expect(second != initial)
        state.move(-1, results: commands)
        #expect(state.selectedID == initial)
        // Removing the selected row clears selection instead of pointing at the new row at that index.
        let remaining = commands.filter { $0.id != initial }
        let hadChanged = state.refresh(results: remaining)
        #expect(hadChanged)
        #expect(state.selectedID == nil)
        state.refresh(results: remaining)
        #expect(state.selected(in: remaining) == nil)
        state.move(1, results: remaining)
        #expect(state.selectedID == remaining.first?.id)
        // Revision change clears selection and refuses stale execution targets.
        let newRevision = UUID()
        state.syncRevision(newRevision)
        #expect(state.selectedID == nil)
        #expect(state.openedRevision == newRevision)
        state.refresh(results: remaining)
        #expect(state.selected(in: remaining) == nil)
        let mcp = PaletteModel.mcpCommands(query: ">ssh_exec")
        #expect(!mcp.isEmpty)
        #expect(mcp.contains { $0.destination == .openExecution(host: nil) })
    }

    @Test func disappearingHostCannotArmAnotherConnection() throws {
        let rows = PaletteModel.commands(for: seededWorkspace())
        let hosts = rows.filter { $0.id.hasPrefix("host-connect:") }
        try #require(hosts.count == 2)
        var state = PaletteState(openedRevision: UUID())
        state.refresh(results: hosts)
        let original = try #require(state.selected(in: hosts))
        let other = hosts.filter { $0.id != original.id }
        state.refresh(results: other)
        #expect(state.selected(in: other) == nil)
        state.refresh(results: hosts)
        #expect(state.selected(in: hosts) == nil, "A background refresh cannot re-arm a connection")
        state.move(1, results: other)
        #expect(state.selected(in: other) == other.first)
        state.syncRevision(UUID())
        state.refresh(results: other)
        #expect(state.selected(in: other) == nil)
        state.query = "db"
        state.refresh(results: other)
        #expect(state.selected(in: other) == other.first, "Explicit input can select again")
    }

    @Test func arrowsFollowRenderedGroupOrder() throws {
        let commands = PaletteModel.commands(for: seededWorkspace())
        for query in ["", "设置", "host"] {
            let results = PaletteSearch.filter(commands, query: query)
            let displayed = PaletteGroup.allCases.flatMap { group in results.filter { $0.group == group } }
            try #require(!displayed.isEmpty)
            var state = PaletteState(query: query)
            for row in displayed {
                state.move(1, results: results)
                #expect(state.selected(in: results)?.id == row.id)
            }
        }
    }

    @Test func paletteOmitsCommandBodiesAndRejectsChangedSnippets() throws {
        let workspace = Workspace()
        let marker = "SYNTHETIC_PALETTE_VALUE"
        let card = Approval(id: "request-42", host: "example", command: "echo " + marker,
                            riskLevel: "low", requestedAt: "2026-12-21T12:00:00Z",
                            ttlSecs: 60, status: "pending", context: nil,
                            rewrittenCommand: nil, revokedAt: nil)
        workspace.seedForTest(approvals: [card])
        workspace.snippets.seed([Snippet(name: "sample", command: "echo " + marker, description: marker)])
        let rows = PaletteModel.commands(for: workspace)
        let snippet = try #require(rows.first { $0.id == "snippet:sample" })
        #expect(rows.contains { $0.destination == .approval(card.id) })
        #expect(PaletteSearch.filter(rows, query: marker).isEmpty)
        var state = PaletteState()
        state.refresh(results: [snippet])
        #expect(state.selectedID == snippet.id)
        workspace.snippets.seed([Snippet(name: "sample", command: "echo other", description: nil)])
        let updated = PaletteModel.commands(for: workspace)
        #expect(state.selected(in: updated) == nil)
    }

    @Test func mcpDirectoryMatchesFullRustCatalogBidirectionally() throws {
        let table = try RustCatalogReader.load()
        // Rust registration and CATALOG must be the same complete set (104),
        // not the 36-tool default core profile.
        #expect(table.catalog.count == 104)
        #expect(table.core.count == 36)
        #expect(table.admin.count == 15)
        #expect(table.core.contains("local_task"))
        #expect(table.admin.contains("local_environment_inspect"))
        #expect(table.registered.count == 104)
        #expect(Set(table.catalog) == Set(table.registered), "Rust CATALOG 与注册表不一致")
        #expect(table.catalog.count == Set(table.catalog).count, "Rust CATALOG 不得重复")

        let entries = McpPaletteDirectory.entries
        let swiftNames = entries.map(\.tool)
        #expect(entries.count == Set(swiftNames).count, "Swift 条目不得重复")
        #expect(entries.count == table.catalog.count)
        let missing = Set(table.catalog).subtracting(swiftNames).sorted()
        let extra = Set(swiftNames).subtracting(table.catalog).sorted()
        #expect(missing.isEmpty, "Swift 目录漏项：\(missing)")
        #expect(extra.isEmpty, "Swift 目录多项：\(extra)")
        #expect(Set(swiftNames) == Set(table.catalog))
        #expect(swiftNames == swiftNames.sorted(), "目录按工具名稳定排序")
        for entry in entries {
            #expect(!entry.title.isEmpty && !entry.summary.isEmpty, "\(entry.tool) 缺少中英文描述")
            #expect(!entry.keywords.isEmpty, "\(entry.tool) 缺少搜索词")
        }
        // M13 owns ssh_audit_export; navigation destination stays aligned.
        #expect(McpPaletteDirectory.entry(named: "ssh_audit_export")?.destination == .page(.audit))
    }

    @Test func mcpDirectoryCoversEntireCatalogAndOnlyJumps() throws {
        let entries = McpPaletteDirectory.entries
        let catalog = try RustCatalogReader.load().catalog
        #expect(entries.count == catalog.count)
        #expect(Set(entries.map(\.tool)) == Set(catalog))
        #expect(entries.count == Set(entries.map(\.tool)).count, "工具名不得重复")
        // > prefix lookup.
        let exec = PaletteSearch.mcpResults(entries, query: ">ssh_exec")
        #expect(exec.first?.tool == "ssh_exec")
        #expect(exec.contains { $0.tool == "ssh_exec_multi" })
        let command = try #require(PaletteModel.mcpCommands(query: ">ssh_exec").first { $0.id == "mcp:ssh_exec" })
        #expect(command.destination == .openExecution(host: nil))
        #expect(command.isEnabled)
        #expect(McpPaletteDirectory.entry(named: "ssh_approval_respond")?.destination == .approvalRequest)
        #expect(McpPaletteDirectory.entry(named: "ssh_remove_host")?.destination == .removeHost)
        // Selecting an MCP command never includes invoke/call in its destination type.
        let source = try String(contentsOf: sourceURL("Views/CommandPalette.swift"), encoding: .utf8)
        #expect(source.contains("onChoose(command.destination)"))
        #expect(!source.contains("callTool"))
        #expect(!source.contains("URLSession"))
        #expect(source.contains("mcpCommands(query: mcpQuery, workspace: workspace)"))
    }

    @Test func mcpNewTwentyEntriesHaveBilingualMetadataConditionsAndRoutes() throws {
        let table = try RustCatalogReader.load()
        let expectedNew = Set([
            "ssh_task_start", "ssh_task_start_multi", "ssh_task_poll", "ssh_task_status",
            "ssh_task_stop", "ssh_task_list", "ssh_task_result",
            "ssh_sftp_read", "ssh_sftp_write", "ssh_sftp_file", "ssh_sftp_chmod", "ssh_sftp_batch", "ssh_transfer",
            "ssh_forward_control", "ssh_session_usage", "ssh_snippet_run",
            "ssh_playbook_save", "ssh_playbook_delete", "ssh_playbook_status", "ssh_load_tools"
        ])
        // The 20 additions span both the default core profile and optional groups.
        #expect(expectedNew.count == 20)
        #expect(expectedNew.isSubset(of: Set(table.catalog)))
        #expect(expectedNew.contains("ssh_task_start") && expectedNew.contains("ssh_load_tools"))
        #expect(!Set(table.core).contains("ssh_forward_control"))
        #expect(Set(table.core).contains("ssh_playbook_save") == false)
        #expect(Set(table.core).union(expectedNew).count > table.core.count)

        let ws = seededWorkspace()
        ws.selected = "api-prod"
        let commands = PaletteModel.mcpCommands(query: ">", workspace: ws)
        let byTool = Dictionary(uniqueKeysWithValues: commands.map { ($0.title, $0) })
        let routes: [String: PaletteDestination] = [
            "ssh_task_start": .executionForm(.single, host: "api-prod"),
            "ssh_task_start_multi": .executionForm(.batch, host: nil),
            "ssh_task_poll": .jobs(.exec),
            "ssh_task_status": .jobs(.exec),
            "ssh_task_stop": .jobs(.exec),
            "ssh_task_list": .jobs(.exec),
            "ssh_task_result": .jobs(.exec),
            "ssh_sftp_read": .binaryFile(.read, host: "api-prod"),
            "ssh_sftp_write": .binaryFile(.write, host: "api-prod"),
            "ssh_sftp_file": .openFiles,
            "ssh_sftp_chmod": .openFiles,
            "ssh_sftp_batch": .orderedSFTPBatch(host: "api-prod"),
            "ssh_transfer": .jobs(.transfer),
            "ssh_forward_control": .activity(.tunnels),
            "ssh_session_usage": .session(.occupancy),
            "ssh_snippet_run": .settings(.snippets),
            "ssh_playbook_save": .openPlaybooks,
            "ssh_playbook_delete": .openPlaybooks,
            "ssh_playbook_status": .jobs(.playbook),
            "ssh_load_tools": .settings(.integrations)
        ]
        for tool in expectedNew {
            let row = try #require(byTool[tool], "\(tool) 未在 > 检索中出现")
            #expect(row.destination == routes[tool], "\(tool) 目的地错误")
            #expect(row.detail.contains("·"), "\(tool) 缺少中英文说明")
            #expect(PaletteSearch.mcpResults(McpPaletteDirectory.entries, query: ">" + tool)
                .contains { $0.tool == tool })
        }
        // Every new tool is searchable by a Chinese keyword as well.
        for (query, tool) in [("后台 任务", "ssh_task_list"), ("托管 传输", "ssh_transfer"),
                              ("会话 占用", "ssh_session_usage"), ("工具组", "ssh_load_tools"),
                              ("剧本 保存", "ssh_playbook_save")] {
            #expect(PaletteSearch.mcpResults(McpPaletteDirectory.entries, query: ">" + query)
                .contains { $0.tool == tool }, "中文关键词未命中 \(tool)")
        }
        // Explicit unavailable reasons where no native capability exists.
        for (tool, fragment) in [("ssh_sftp_write", "sftp.content"),
                                 ("ssh_sftp_file", "sftp.batch"),
                                 ("ssh_snippet_run", "snippets.params")] {
            let row = try #require(byTool[tool])
            #expect(!row.isEnabled)
            #expect(row.availability.reason?.contains(fragment) == true)
        }
        // ssh_load_tools explains the per-MCP-session profile behavior.
        let loadTools = try #require(byTool["ssh_load_tools"])
        #expect(loadTools.isEnabled)
        #expect(loadTools.detail.contains("MCP 会话"))
        #expect(loadTools.detail.contains("core 组 \(table.core.count) 项"))
        #expect(loadTools.detail.contains("其余 \(table.catalog.count - table.core.count) 项"))
        #expect(loadTools.detail.contains("面板的 \(table.catalog.count) 项目录"))
        #expect(McpPaletteDirectory.entry(named: "ssh_audit_export")?.destination == .page(.audit))
    }

    @Test func localShellToolsNavigateWithoutTargetingTheSelectedSSHHost() throws {
        let workspace = seededWorkspace()
        workspace.selected = "api-prod"
        let routes: [String: PaletteDestination] = [
            "local_environment_inspect": .executionForm(.single, host: "local"),
            "local_exec": .executionForm(.single, host: "local"),
            "local_task": .settings(.integrations)
        ]
        for (tool, destination) in routes {
            let rows = PaletteModel.mcpCommands(query: ">" + tool, workspace: workspace)
            let row = try #require(rows.first { $0.title == tool })
            #expect(row.isEnabled)
            #expect(row.destination == destination)
        }
        #expect(workspace.selected == "api-prod")
    }

    @Test func mcpAvailabilityHonorsPrerequisitesAndOffline() throws {
        let empty = Workspace()
        empty.seedForTest(hosts: [], online: false, hostsLoaded: true)
        let offlineRows = Dictionary(uniqueKeysWithValues:
            PaletteModel.mcpCommands(query: ">", workspace: empty).map { ($0.title, $0) })
        for tool in ["ssh_task_start", "ssh_sftp_read", "ssh_transfer", "ssh_forward_control",
                     "ssh_session_usage", "ssh_playbook_save"] {
            let row = try #require(offlineRows[tool])
            #expect(!row.isEnabled, "\(tool) 离线时不得可用")
            #expect(row.availability.reason?.contains("离线") == true)
        }

        let online = Workspace()
        online.seedForTest(
            hosts: [paletteHost("api-prod", address: "10.0.0.8")],
            online: true, hostsLoaded: true, version: "0.6.0",
            capabilities: ["exec.tasks", "exec.multi_tasks", "sftp.terminal", "sftp.terminal.read",
                           "sftp.batch", "snippets.params", "sftp.managed_transfers", "forwards.control",
                           "sessions.usage", "playbooks.write", "playbooks.runs"])
        let rows = Dictionary(uniqueKeysWithValues:
            PaletteModel.mcpCommands(query: ">", workspace: online).map { ($0.title, $0) })
        #expect(rows["ssh_task_start"]?.isEnabled == true)
        #expect(rows["ssh_task_start_multi"]?.isEnabled == false)
        #expect(rows["ssh_task_start_multi"]?.availability.reason?.contains("至少 2 台") == true)
        #expect(rows["ssh_forward_control"]?.isEnabled == true)
        #expect(rows["ssh_playbook_save"]?.isEnabled == true)
        #expect(rows["ssh_playbook_status"]?.isEnabled == true)
        #expect(rows["ssh_session_usage"]?.isEnabled == true)
        #expect(rows["ssh_transfer"]?.isEnabled == true)
        #expect(rows["ssh_sftp_batch"]?.availability.reason?.contains("sftp.batch.bound_route") == true)
        #expect(rows["ssh_sftp_read"]?.availability.reason?.contains("sftp.content") == true)
        #expect(rows["ssh_snippet_run"]?.isEnabled == true)
        #expect(rows["ssh_snippet_run"]?.destination == .settings(.snippets))
        #expect(rows["ssh_snippet_run"]?.detail.contains("选择执行主机") == true)
        #expect(rows["ssh_sftp_file"]?.availability.reason?.contains("终端窗格") == true)
        #expect(McpPaletteDirectory.entry(named: "ssh_sftp_file")?.note.contains("SHA-256") == true)
        let advanced = Workspace()
        advanced.seedForTest(capabilities: ["sftp.terminal", "sftp.terminal.advanced"])
        let fileTool = McpPaletteDirectory.entry(named: "ssh_sftp_file")
        #expect(fileTool?.condition.availability(in: advanced).reason?.contains("终端窗格") == true)
        #expect(fileTool?.note.contains("通配符") == true)
        #expect(fileTool?.note.contains("请使用 CLI") == false)


        let richer = Workspace()
        richer.seedForTest(
            hosts: [paletteHost("api-prod", address: "10.0.0.8"),
                    paletteHost("db-staging", address: "10.0.0.9")],
            online: true, hostsLoaded: true, version: "0.6.0",
            capabilities: ["exec.tasks", "exec.multi_tasks", "sftp.terminal",
                           "sftp.terminal.read", "sftp.batch", "sftp.content", "sftp.content.bound_route"])
        let richerRows = Dictionary(uniqueKeysWithValues:
            PaletteModel.mcpCommands(query: ">", workspace: richer).map { ($0.title, $0) })
        #expect(richerRows["ssh_task_start_multi"]?.isEnabled == true)
        #expect(richerRows["ssh_sftp_read"]?.isEnabled == true, "完整 Base64 读取无需终端窗格")
    }

    @Test func mcpInspectionArgumentsAndDestructiveOperationsOnlyLocate() {
        let ws = Workspace(daemon: nil)
        let host = paletteHost("app server", address: "127.0.0.1")
        ws.seedForTest(hosts: [host], capabilities: ["hosts.write", "sftp.metadata"])
        ws.selected = host.name
        func row(_ query: String) -> PaletteCommand? {
            PaletteModel.mcpCommands(query: ">" + query, workspace: ws).first
        }
        #expect(row("ssh_risk_check printf '%s' test")?.destination
                == .riskCheck(command: "printf '%s' test", host: host.name))
        #expect(row("ssh_sftp_stat /tmp/report 01.txt ")?.destination
                == .fileProperties(host: host.name, path: "/tmp/report 01.txt "))
        #expect(row("ssh_connect app server")?.destination == .hostLocate(host.name))
        #expect(row("ssh_disconnect app server")?.destination == .hostLocate(host.name))
        #expect(row("ssh_remove_host app server")?.destination == .hostLocate(host.name))
        #expect(row("ssh_remove_host missing")?.isEnabled == false)
        #expect(row("ssh_approval_respond")?.destination == .approvalQueue)
        #expect(row("ssh_approval_respond missing")?.isEnabled == false)
    }

    @Test func mcpPaletteHasNoSideEffectDestinations() throws {
        let source = try String(contentsOf: sourceURL("Agent2SSHNative.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "private func runPaletteCommand")?.lowerBound)
        let end = try #require(source[start...].range(of: "private func overviewNavigate")?.lowerBound)
        let router = String(source[start..<end])
            .split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        for forbidden in ["POST", "DELETE", "PUT", "approve", "reject", "run()", "start()"] {
            #expect(!router.contains(forbidden), "runPaletteCommand 不得包含 \(forbidden)")
        }
        let palette = try String(contentsOf: sourceURL("PaletteModel.swift"), encoding: .utf8)
        let enumStart = try #require(palette.range(of: "enum McpPaletteDestination")?.lowerBound)
        let enumEnd = try #require(palette[enumStart...].range(of: "enum McpPaletteCondition")?.lowerBound)
        let enumText = String(palette[enumStart..<enumEnd]).lowercased()
        for forbidden in ["call", "invoke", "execute", "stop", "delete", "write", "approve"] {
            #expect(!enumText.contains(forbidden), "MCP 目标不得包含执行语义 \(forbidden)")
        }
    }

    @Test func remoteVersionCheckMapsToTheRequestedService() {
        let commands = PaletteModel.mcpCommands(query: ">ssh_daemon_version_check qa-peer")
        #expect(commands.count == 1)
        #expect(commands.first?.destination == .remoteVersionCheck(alias: "qa-peer"))
        let generic = PaletteModel.mcpCommands(query: ">ssh_daemon_version_check")
        #expect(generic.first?.destination == .remoteVersionCheck(alias: nil))
    }

    @Test func dedicatedMcpDirectoryKeepsModeWhileTypingAndClearing() throws {
        let query = try #require(PaletteSearch.mcpQuery("ssh_sftp_write", directory: true))
        #expect(PaletteModel.mcpCommands(query: query).first?.id == "mcp:ssh_sftp_write")
        #expect(PaletteSearch.mcpQuery("", directory: true) == ">")
        #expect(PaletteSearch.mcpQuery("ssh_sftp_write", directory: false) == nil)
        #expect(PaletteSearch.mcpQuery(">ssh_sftp_write", directory: false) == query)
        #expect(PaletteKeyPolicy.decide(.escape, isComposing: false, query: "ssh_sftp_write",
                                       hasSelection: true, resultCount: 1) == .clearQuery)
        #expect(PaletteKeyPolicy.decide(.escape, isComposing: false, query: "",
                                       hasSelection: true, resultCount: 96) == .close)
    }

    @Test func imeAndLayeredKeyboardPolicy() throws {
        // Composing always wins: Enter, arrows and Esc go to the input method.
        for key in [PaletteKey.up, .down, .returnKey, .escape] {
            #expect(PaletteKeyPolicy.decide(key, isComposing: true, query: "zhong", hasSelection: true,
                                            resultCount: 3) == .handledByIME)
        }
        #expect(PaletteKeyPolicy.decide(.returnKey, isComposing: false, query: "x", hasSelection: true,
                                        resultCount: 3) == .execute)
        #expect(PaletteKeyPolicy.decide(.returnKey, isComposing: false, query: "x", hasSelection: false,
                                        resultCount: 0) == .passThrough)
        #expect(PaletteKeyPolicy.decide(.escape, isComposing: false, query: "abc", hasSelection: true,
                                        resultCount: 2) == .clearQuery)
        #expect(PaletteKeyPolicy.decide(.escape, isComposing: false, query: "", hasSelection: true,
                                        resultCount: 2) == .close)
        #expect(PaletteKeyPolicy.decide(.up, isComposing: false, query: "", hasSelection: true,
                                        resultCount: 2) == .move(-1))
        #expect(PaletteKeyPolicy.decide(.down, isComposing: false, query: "", hasSelection: true,
                                        resultCount: 2) == .move(1))
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 126) == .up)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 125) == .down)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 36) == .returnKey)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 76) == .returnKey)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 53) == .escape)
        #expect(PaletteEventRouter.paletteKey(forKeyCode: 49) == nil, "空格应交给文本输入而不是面板")
    }

    @Test func shortcutConflictResolvedAndMenuDocumentationUpdated() throws {
        let commands = try String(contentsOf: sourceURL("Views/ConsoleCommands.swift"), encoding: .utf8)
        #expect(commands.contains("Button(L(\"全局命令面板…\")) { lifecycle.openGlobalCommandPalette() }"))
        #expect(commands.contains(".keyboardShortcut(\"p\", modifiers: [.command, .shift])\n                .accessibilityIdentifier(\"menu-open-palette\")"))
        #expect(commands.contains(".keyboardShortcut(\"p\", modifiers: [.command, .option])\n                .accessibilityIdentifier(\"menu-open-playbooks\")"))
        // No duplicate menu shortcuts: collect every keyboardShortcut argument in ConsoleCommands.
        let regex = try NSRegularExpression(pattern: #"keyboardShortcut\(([^\n]+)\)"#)
        let ns = commands as NSString
        var shortcuts: [String] = []
        for match in regex.matches(in: commands, range: NSRange(location: 0, length: ns.length)) {
            shortcuts.append(ns.substring(with: match.range(at: 1)))
        }
        // Navigation shortcuts repeat by design (tab 1-9 are generated in a loop);
        // the open-palette combo appears exactly once.
        #expect(shortcuts.filter { $0.contains("\"p\"") && $0.contains(".command, .shift") }.count == 1)
        #expect(shortcuts.filter { $0.contains("\"p\"") && $0.contains(".command, .option") }.count == 1)
        let help = try String(contentsOf: sourceURL("Views/HelpAboutView.swift"), encoding: .utf8)
        #expect(help.contains("⌘⇧P"))
        #expect(help.contains("⌘⌥P"))
        #expect(help.contains("全局命令面板"))
        let readme = try String(contentsOf: sourceURL("../../README.md"), encoding: .utf8)
        #expect(readme.contains("全局命令面板"))
        #expect(readme.contains("⌘⇧P"))
        #expect(readme.contains("⌘⌥P"))
    }

    @Test func paletteOverlayIsSingleInstanceAndRestoresFocus() throws {
        let source = try String(contentsOf: sourceURL("Agent2SSHNative.swift"), encoding: .utf8)
        #expect(source.contains("guard !commandPaletteOpen else { return }"))
        #expect(source.contains("mainNavigationBlocker(window: window, source: scope.workspace)"))
        #expect(source.contains("paletteFocusReturn = CommandPaletteFocusReturn(window: window)"))
        #expect(source.contains("window.isKeyWindow"))
        #expect(source.contains("session.focus()"))
        // Palette view guards IME at keyDown level and ignores composed keys.
        let palette = try String(contentsOf: sourceURL("Views/CommandPalette.swift"), encoding: .utf8)
        #expect(palette.contains("NativeKeyboardInput.hasMarkedText(event.window?.firstResponder)"))
        #expect(palette.contains("NSEvent.addLocalMonitorForEvents"))
        #expect(palette.contains("guard event.window === paletteWindow"))
        #expect(!palette.contains("addGlobalMonitorForEvents"))
    }

    @MainActor @Test func macFix06CommandWClosesPaletteBeforeActiveTerminalPane() {
        let workspace = Workspace()
        let host = Host(name: "poc", host: "127.0.0.1")
        let session = workspace.tabs.insert(host)
        workspace.tabs.displayed = true
        workspace.isCommandPaletteOpen = true
        var paletteDismissed = 0
        workspace.dismissCommandPalette = {
            paletteDismissed += 1
            workspace.isCommandPaletteOpen = false
        }

        let handled = WindowCloseHook.handleCommandW(workspace: workspace)
        #expect(handled)
        #expect(paletteDismissed == 1, "⌘W 必须优先关闭命令面板")
        #expect(!workspace.isCommandPaletteOpen)
        #expect(workspace.tabs.live.contains { $0 === session }, "关闭命令面板不得穿透关闭终端窗格")
    }

    private func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative")
            .appending(path: relative)
    }
}
