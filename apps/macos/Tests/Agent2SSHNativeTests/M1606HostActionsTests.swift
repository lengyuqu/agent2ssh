import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1606HostActionsTests {
    @Test func searchingKeepsLocateAndOpenSeparateWithoutStartingATerminal() throws {
        let workflow = RemoteWorkflowStore()
        let host = Host(name: "Fixture SSH", host: "192.0.2.10", port: 2201)
        let workspace = registered(workflow, hosts: [host])
        let rows = PaletteSearch.filter(RemotePaletteModel.commands(for: workspace, query: host.name),
                                        query: host.name)
        let locate = try #require(rows.first { $0.id == "host-locate:\(host.name)" })
        let open = try #require(rows.first { $0.id == "host-terminal:\(host.name)" })
        let target = RemotePaletteHost(host.name, workspace: workspace)

        #expect(locate.destination == .remote(RemotePaletteRequest(scope: .init(workspace), action: .host(.locate, target))))
        #expect(open.destination == .remote(RemotePaletteRequest(scope: .init(workspace), action: .hostTerminal(.open, target))))
        #expect(open.isEnabled)
        #expect(workspace.selected == nil)
        #expect(workspace.tabs.sessions.isEmpty)
    }

    @Test func openingRequiresTheRegisteredServiceCapabilityAndPermission() {
        let workflow = RemoteWorkflowStore()
        let host = Host(name: "shared", host: "192.0.2.10")
        let old = registered(workflow, hosts: [host], capability: false)
        let oldAction = RemotePaletteRequest.Action.hostTerminal(.open, .init(host.name, workspace: old))
        #expect(!RemotePaletteRequest(scope: .init(old), action: oldAction).availability(in: old).isEnabled)
        let denied = registered(workflow, hosts: [host], terminalAllowed: false)
        let deniedAction = RemotePaletteRequest.Action.hostTerminal(.open, .init(host.name, workspace: denied))
        #expect(!RemotePaletteRequest(scope: .init(denied), action: deniedAction).availability(in: denied).isEnabled)

        let permitted = registered(workflow, hosts: [host])
        let action = RemotePaletteRequest.Action.hostTerminal(.open, .init(host.name, workspace: permitted))
        let request = RemotePaletteRequest(scope: .init(permitted), action: action)
        let replacement = registered(workflow, hosts: [host])
        #expect(!request.availability(in: permitted).isEnabled)
        #expect(!request.availability(in: replacement).isEnabled)
        #expect(replacement.tabs.sessions.isEmpty)
    }

    @Test func changedJumpAndClosedPaneNeverResolveToAnotherAction() throws {
        let workflow = RemoteWorkflowStore()
        let host = Host(name: "fixture", host: "192.0.2.10", jumpHost: "jump")
        let jump = Host(name: "jump", host: "192.0.2.20")
        let workspace = registered(workflow, hosts: [host, jump])
        let target = RemotePaletteHost(host.name, workspace: workspace)
        let pane = workspace.tabs.insert(host)
        let replacement = workspace.tabs.insert(host)
        let scope = RemotePaletteScope(workspace)
        let open = RemotePaletteRequest(scope: scope, action: .hostTerminal(.open, target))
        let focus = RemotePaletteRequest(scope: scope, action: .hostTerminal(.focus(pane.id), target))
        let route = try #require(target.route)

        #expect(open.availability(in: workspace).isEnabled)
        #expect(!focus.availability(in: workspace).isEnabled)
        #expect(RemotePaletteModel.boundPane(replacement.id, route: route, in: workspace) == nil)
        workspace.removeTerminal(pane)
        #expect(!focus.availability(in: workspace).isEnabled)
        #expect(workspace.tabs.sessions.map(\.id) == [replacement.id])

        var changed = jump
        changed.host = "192.0.2.30"
        workspace.hosts = [host, changed]
        workspace.seedRegisteredPresentationForTest(alias: "fixture-service", workflow: workflow,
                                                     settingsAllowed: true, trustedTransport: true)
        #expect(scope.matches(workspace))
        #expect(!open.availability(in: workspace).isEnabled)
    }

    @Test func localHostMenuPrefillsExactAddressAndPreservesInputAndPreview() throws {
        let workspace = Workspace()
        let first = Host(name: "Alias", host: "2001:db8::42", user: "fixture", port: 2201)
        let second = Host(name: "Second", host: "fixture.example")
        workspace.seedForTest(hosts: [first, second], capabilities: ["known-hosts.system-forget"])
        let target = LocalSystemTrustTarget(workspace: workspace, host: first)
        let other = LocalSystemTrustTarget(workspace: workspace, host: second)
        let draft = workspace.systemTrustDraft

        #expect(workspace.showSystemTrust(for: target))
        #expect(workspace.settingsSection == .trust)
        #expect(draft.hostName == "2001:db8::42")
        #expect(draft.portText == "2201")
        #expect(draft.preview == nil)
        #expect(!draft.busy)

        let preview = SystemTrustResult(hostName: "2001:db8::42", port: 2201, path: "/fixture/known_hosts",
                                        backupPath: "/fixture/known_hosts.bak", revision: "fixture",
                                        matching: 1, removed: 0)
        draft.setPreview(preview, hostRevision: workspace.hostRevision)
        #expect(workspace.showSystemTrust(for: other))
        #expect(draft.prefillRefused)
        #expect(draft.preview?.revision == "fixture")
        #expect(draft.hostName == "2001:db8::42")

        draft.portText = "2302"
        #expect(draft.preview == nil)
        #expect(workspace.showSystemTrust(for: other))
        #expect(draft.prefillRefused)
        #expect(draft.portText == "2302")

        draft.hostName = ""
        draft.portText = "22"
        #expect(workspace.showSystemTrust(for: other))
        #expect(draft.hostName == "fixture.example")
        #expect(draft.port == 22)
        #expect(!draft.prefillRefused)
    }

    @Test func staleOrRegisteredHostCannotSeedLocalTrust() {
        let workspace = Workspace()
        let host = Host(name: "fixture", host: "192.0.2.10")
        workspace.seedForTest(hosts: [host], capabilities: ["known-hosts.system-forget"])
        let captured = LocalSystemTrustTarget(workspace: workspace, host: host)
        var changed = host
        changed.port = 2202
        workspace.hosts = [changed]
        #expect(!workspace.showSystemTrust(for: captured))
        #expect(workspace.systemTrustDraft.hostName.isEmpty)

        let workflow = RemoteWorkflowStore()
        let remote = registered(workflow, hosts: [host])
        remote.seedForTest(hosts: [host], capabilities: ["terminal.bound_route", "known-hosts.system-forget"])
        #expect(!remote.canForgetSystemTrust)
        #expect(!remote.showSystemTrust(for: LocalSystemTrustTarget(workspace: remote, host: host)))
        #expect(remote.systemTrustDraft.hostName.isEmpty)
    }

    private func registered(_ workflow: RemoteWorkflowStore, hosts: [Agent2SSHNative.Host], capability: Bool = true,
                            terminalAllowed: Bool = true) -> Workspace {
        let workspace = Workspace()
        workspace.seedForTest(hosts: hosts, capabilities: capability ? ["terminal.bound_route"] : [])
        workspace.seedRegisteredPresentationForTest(alias: "fixture-service", workflow: workflow,
                                                     settingsAllowed: true, trustedTransport: true,
                                                     terminalAllowed: terminalAllowed)
        return workspace
    }
}
