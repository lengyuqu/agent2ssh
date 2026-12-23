import Foundation
import Testing
@testable import Agent2SSHNative

/// The tool names in `src-tauri/src/bin/agent2ssh_mcp/catalog.rs`.
private let mcpCatalog: [String] = """
ssh_list_hosts ssh_add_host ssh_exec ssh_exec_multi ssh_ping ssh_risk_check ssh_audit ssh_sftp_ls ssh_sftp_stat ssh_sftp_mkdir ssh_sftp_rename ssh_sftp_rm ssh_sftp_upload ssh_sftp_download ssh_session_open ssh_session_write ssh_session_read ssh_session_close ssh_session_list ssh_connect ssh_disconnect ssh_connection_status local_exec resident_session_open resident_session_exec resident_session_close ssh_exec_compare ssh_preview_exec ssh_sftp_rmdir ssh_sftp_rm_rf ssh_forward_add ssh_forward_list ssh_forward_remove ssh_playbook_list ssh_playbook_run ssh_playbook_dry_run ssh_snippet_list ssh_snippet_save ssh_snippet_delete containers_start_service ssh_list_daemons ssh_import_config ssh_remove_host ssh_gate_status ssh_approval_list ssh_approval_respond ssh_approval_policies_list ssh_approval_check ssh_webhook_config ssh_config_export ssh_config_import ssh_config_import_preview ssh_sync_diff ssh_sync_export ssh_redact_rule_list ssh_redact_rule_add ssh_redact_rule_update ssh_redact_rule_remove ssh_redact_rule_reset ssh_highlight_rule_list ssh_highlight_rule_add ssh_highlight_rule_update ssh_highlight_rule_remove ssh_highlight_rule_reset ssh_algo_prefs_get ssh_algo_prefs_set ssh_algo_prefs_clear ssh_audit_export ssh_doctor ssh_metrics ssh_metrics_trend ssh_health_snapshot ssh_daemon_diagnose ssh_daemon_version_check ssh_daemons_view ssh_events_subscribe
""".split(whereSeparator: \.isWhitespace).map(String.init)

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
        #expect(titles.contains { $0.contains("Playbooks") })
        #expect(titles.contains { $0.contains("连接拓扑") })
        #expect(titles.contains { $0.contains("概览") })
        #expect(titles.contains { $0.contains("录制与回放") })
        #expect(titles.contains { $0.contains("容器") })
        #expect(titles.contains { $0.contains("设置：外观") || $0.contains("设置：诊断") })
        // No decision, deletion, reset or execute action destinations exist.
        for command in commands {
            switch command.destination {
            case .approval, .hostLocate, .hostConnect, .selectSession, .openExecution, .openPlaybooks,
                 .openTopology, .newHost, .importConfig, .newTunnel, .openFiles, .openBroadcast,
                 .insertSnippet, .searchHosts, .toggleSidebar, .toggleApprovals, .layoutPalette,
                 .layoutMode, .newTab, .split, .refresh, .page, .activity, .settings:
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

    @Test func mcpDirectoryCoversEntireCatalogAndOnlyJumps() throws {
        let entries = McpPaletteDirectory.entries
        #expect(entries.count == 76)
        #expect(Set(entries.map(\.tool)) == Set(mcpCatalog))
        #expect(entries.count == Set(entries.map(\.tool)).count, "工具名不得重复")
        // > prefix lookup.
        let exec = PaletteSearch.mcpResults(entries, query: ">ssh_exec")
        #expect(exec.first?.tool == "ssh_exec")
        #expect(exec.contains { $0.tool == "ssh_exec_multi" })
        let command = try #require(PaletteModel.mcpCommands(query: ">ssh_exec").first { $0.id == "mcp:ssh_exec" })
        #expect(command.destination == .openExecution(host: nil))
        #expect(command.isEnabled)
        // Tools without a native counterpart are explicitly disabled with a reason.
        for (tool, fragment) in [("ssh_approval_respond", "审批"), ("ssh_remove_host", "删除主机"),
                                 ("containers_start_service", "启动")] {
            let command = try #require(PaletteModel.mcpCommands(query: ">" + tool).first { $0.id == "mcp:\(tool)" })
            #expect(!command.isEnabled, "\(tool) 不应伪装为已实现")
            #expect(command.availability.reason?.contains(fragment) == true)
        }
        // Selecting an MCP command never includes invoke/call in its destination type.
        let source = try String(contentsOf: sourceURL("Views/CommandPalette.swift"), encoding: .utf8)
        #expect(source.contains("onChoose(command.destination)"))
        #expect(!source.contains("callTool"))
        #expect(!source.contains("URLSession"))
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
        #expect(commands.contains("Button(L(\"全局命令面板…\")) { actions?.openPalette() }"))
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
        #expect(source.contains("palettePreviousResponder = NSApp.keyWindow?.firstResponder"))
        #expect(source.contains("view.window != nil, view.acceptsFirstResponder"))
        #expect(source.contains("session.focus()"))
        // Palette view guards IME at keyDown level and ignores composed keys.
        let palette = try String(contentsOf: sourceURL("Views/CommandPalette.swift"), encoding: .utf8)
        #expect(palette.contains("editor?.hasMarkedText() == true"))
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
