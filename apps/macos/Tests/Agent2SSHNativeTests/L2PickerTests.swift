import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct L2PickerTests {
    private func catalog() throws -> LocalEnvironmentCatalog {
        let json = """
        {"environments":[
          {"id":"local","valid":true},
          {"id":"local:zsh","base":"zsh","valid":true,"available":true,"terminal_available":true},
          {"id":"local:pwsh","valid":true,"available":false,"terminal_available":false,"terminal_problem":"no PowerShell found on PATH"},
          {"id":"local:mac-dev","source":"user","base":"zsh","valid":true,"available":true,"terminal_available":true},
          {"id":"local:mac-dev","source":"user","valid":false,"problem":"duplicate id"},
          {"id":"local:exec","valid":true,"available":true},
          {"id":"local:cmd","valid":true,"available":true,"terminal_available":true},
          {"id":"local:wsl:Ubuntu","valid":true,"available":true,"terminal_available":true},
          {"id":"local:docker:container","valid":true,"available":true,"terminal_available":true},
          {"id":"environments.toml","valid":false,"problem":"invalid environment configuration"}
        ],"shells":[{"name":"other","path":"/bin/other","family":"sh"}]}
        """
        let inventory = try Daemon.decode(LocalEnvironmentsResponse.self, from: Data(json.utf8))
        return LocalEnvironmentCatalog(rows: inventory.environments, inventory: inventory)
    }

    private func workspace() throws -> Workspace {
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory() + UUID().uuidString,
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50123"
        ])
        let workspace = Workspace(daemon: Daemon(settings: settings))
        workspace.seedForTest(capabilities: ["terminal.local"],
                              recoveryIdentity: (NSTemporaryDirectory(), UUID().uuidString))
        return workspace
    }

    @Test func catalogKeepsOnlyExplicitMacTargetsAndDistinctDiagnosticRows() throws {
        let picker = LocalTerminalPicker(catalog: try catalog(), loaded: true, unavailable: nil, supportsNamed: true)
        #expect(picker.rows.filter { picker.permits($0) }.map(\.id) == ["local", "local:zsh", "local:mac-dev"])
        #expect(picker.rows.count == 7)
        #expect(Set(picker.rows.map(\.id)).count == picker.rows.count)
        let duplicates = picker.rows.filter { $0.environmentID == "local:mac-dev" }
        #expect(duplicates.count == 2 && duplicates.first?.reason == nil && duplicates.last?.reason == "duplicate id")
        #expect(picker.rows.last?.reason == "invalid environment configuration")
        #expect(picker.rows.first { $0.id == "local:pwsh" }?.reason == "no PowerShell found on PATH")
        #expect(picker.rows.first { $0.id == "local:exec" }?.reason != nil)
        #expect(!picker.rows.contains { $0.title.contains("/bin/other") })
    }

    @Test func refreshFailureMissingCapabilitiesAndOfflineDoNotReuseNamedRows() throws {
        let catalog = try catalog()
        let current = LocalTerminalPicker(catalog: catalog, loaded: true, unavailable: nil, supportsNamed: true)
        let row = try #require(current.rows.first { $0.id == "local:mac-dev" })
        let old = LocalTerminalPicker(catalog: catalog, loaded: true, unavailable: nil, supportsNamed: false)
        let pending = LocalTerminalPicker(catalog: catalog, loaded: false, unavailable: nil, supportsNamed: true)
        let failed = LocalTerminalPicker(catalog: .init(rows: catalog.rows, failure: "read failed"),
                                         loaded: true, unavailable: nil, supportsNamed: true)
        let offline = LocalTerminalPicker(catalog: catalog, loaded: true, unavailable: "offline", supportsNamed: true)
        for state in [old, pending, failed, offline] {
            #expect(!state.permits(row) && state.notice != nil)
            #expect(state.rows.map(\.id) == ["local"])
        }
        #expect(!old.canRefresh && !offline.canRefresh && pending.canRefresh && failed.canRefresh)
        #expect(offline.rows[0].reason == "offline")
        #expect(failed.notice == "read failed" && failed.permits(failed.rows[0]))
        #expect(old.permits(old.rows[0]) && pending.permits(pending.rows[0]))
        let removed = LocalTerminalPicker(catalog: .init(rows: []), loaded: true, unavailable: nil, supportsNamed: true)
        #expect(!removed.permits(row))
    }

    @Test func paletteSearchAndKeyboardSelectionCannotSubstituteAChangedRow() throws {
        let workspace = try workspace()
        let scope = LocalTerminalMenuScope(workspace)
        let picker = LocalTerminalPicker(catalog: try catalog(), loaded: true, unavailable: nil, supportsNamed: true)
        let commands = PaletteModel.localEnvironmentCommands(picker, scope: scope)
        let results = PaletteSearch.filter(commands, query: "MAC-dev")
        var state = PaletteState(query: "MAC-dev", openedRevision: workspace.hostRevision)
        state.refresh(results: results)
        let command = try #require(state.selected(in: results))
        #expect(command.id == "local-environment:local:mac-dev" && command.isEnabled)
        guard case let .localEnvironment(choice) = command.destination else {
            Issue.record("A named terminal must have an explicit local destination")
            return
        }
        #expect(choice.row.environmentID == "local:mac-dev" && choice.split == nil)
        #expect(PaletteKeyPolicy.decide(.returnKey, isComposing: true, query: state.query,
                                        hasSelection: true, resultCount: results.count) == .handledByIME)
        state.move(1, results: results)
        #expect(state.selected(in: results)?.isEnabled == false)
        state.move(-1, results: results)
        state.refresh(results: Array(results.dropFirst()))
        #expect(state.selectedID == nil)
        choice.open(in: workspace) // stale menu, current service only offers L1
        #expect(workspace.tabs.sessions.isEmpty && workspace.actionError != nil)
    }

    @Test func defaultWorksWithoutSSHAndRegistrationInvalidatesLocalMenu() throws {
        let workspace = try workspace()
        let scope = LocalTerminalMenuScope(workspace)
        let commands = PaletteModel.commands(for: workspace)
        #expect(workspace.hosts.isEmpty && workspace.localTerminalUnavailable == nil)
        #expect(commands.first { $0.id == "local-environment:local" }?.isEnabled == true)
        workspace.selectLocalTerminalRow()
        #expect(workspace.tabs.sessions.isEmpty && scope.matches(workspace))
        workspace.seedForTest(capabilities: ["terminal.local"],
                              recoveryIdentity: (NSTemporaryDirectory(), UUID().uuidString))
        #expect(!scope.matches(workspace))
        let replacement = LocalTerminalMenuScope(workspace)
        let remote = Workspace()
        remote.seedRegisteredPresentationForTest(alias: "registered", workflow: workspace.remoteWorkflow,
                                                  settingsAllowed: false, trustedTransport: false)
        #expect(!replacement.matches(workspace) && !LocalTerminalMenuScope(remote).matches(remote))
        #expect(!PaletteModel.commands(for: remote).contains { $0.id.hasPrefix("local-environment:") })
    }

    @Test func explicitSplitInheritsOnlyOnRequestAndStalePaneCannotMoveFocus() throws {
        let workspace = try workspace()
        let tabs = workspace.tabs
        defer { tabs.endAll() }
        tabs.viewport = CGSize(width: 1500, height: 900)
        let source = try #require(tabs.openLocal(environmentID: "local:mac-dev"))
        let scope = LocalTerminalMenuScope(workspace)
        let inherited = try #require(tabs.openLocal(split: .right))
        let explicit = try #require(tabs.openLocal(environmentID: "local:zsh", split: .below))
        #expect(source.host == inherited.host && source.title != inherited.title)
        #expect(explicit.host == "local:zsh" && source.host == "local:mac-dev")
        let stale = LocalTerminalChoice(scope: scope, row: LocalTerminalPicker(workspace).rows[0], split: .right)
        stale.open(in: workspace)
        #expect(tabs.current === explicit && tabs.sessions.count == 3)
        let normal = try #require(tabs.openLocal())
        #expect(normal.localEnvironmentID == "local")
        let ssh = tabs.insert(Host(name: source.host, host: "example.test"))
        #expect(ssh.displayHost != source.displayHost && ssh.localEnvironmentID == nil)
        workspace.selectLocalTerminalRow()
        #expect(tabs.current === ssh)
    }

    @Test func narrowToolbarKeepsMenusInAllLayoutsWithoutOpeningAnotherPane() throws {
        let workspace = try workspace()
        defer { workspace.tabs.endAll() }
        for _ in 0..<4 { _ = workspace.tabs.openLocal(environmentID: "local:long-named-environment") }
        let layout = testLayoutPreferences()
        for mode in LayoutMode.allCases {
            layout.select(mode)
            let view = TerminalTabBar(workspace: workspace, layout: layout, action: .constant(nil),
                                      open: { _, _ in }, search: {}, newTab: {})
                .environment(\.terminalTabBarInToolbar, true)
            let size = NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: 650, height: 90))
            #expect(size.width <= 650 && size.height == ChromeMetrics.titleBarHeight)
            #expect(workspace.tabs.sessions.count == 4)
        }
    }
}
