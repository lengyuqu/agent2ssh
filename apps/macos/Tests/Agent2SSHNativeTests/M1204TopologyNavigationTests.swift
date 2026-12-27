import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1204TopologyNavigationTests {
    @Test func offlineDaemonAndProxyNavigateWithinTheirWorkspace() {
        let workspace = Workspace()
        let expectedProxy = proxy("chosen")
        workspace.seedForTest(proxies: [proxy("other"), expectedProxy], online: false)
        let scope = TopologyNavigationScope(workspace)
        var visited: [TopologyNavigationDestination] = []
        workspace.topology.onOpenActivity = { [weak workspace] in
            if let destination = workspace?.topology.reveal?.destination { visited.append(destination) }
        }
        workspace.topology.onOpenProxyManagement = { [weak workspace] in
            if let destination = workspace?.topology.reveal?.destination { visited.append(destination) }
        }
        workspace.topology.onOpenTerminal = { _ in Issue.record("Navigation opened a terminal") }
        workspace.topology.onOpenExecution = { _ in Issue.record("Navigation opened execution") }

        #expect(workspace.topology.navigate(.activity, in: workspace, from: scope) == nil)
        #expect(workspace.topology.navigate(.proxy(nodeID: TopologyModel.proxyID(expectedProxy.id)),
                                            in: workspace, from: scope) == nil)
        #expect(visited == [.activity, .proxy(expectedProxy)])
        #expect(workspace.tabs.tabs.isEmpty)
        #expect(workspace.selected == nil)
    }

    @Test func sharedEndpointLocatesRulesForEachRealHostWithoutOpeningAnEditor() throws {
        let workspace = Workspace()
        let first = rule(host: "alpha", target: "[2001:DB8::1]")
        let second = rule(host: "beta", target: "2001:db8::1")
        let orphan = rule(host: "removed", target: "[2001:db8::1]")
        let unrelated = rule(host: "alpha", target: "[2001:db8::1]", port: 8443)
        workspace.seedForTest(hosts: [host("alpha"), host("beta")], online: false,
                              rules: [first, second, orphan, unrelated])
        let scope = TopologyNavigationScope(workspace)
        let endpoint = TopologyModel.endpointID(host: first.targetHost, port: first.targetPort)
        let graph = TopologyModel.graph(of: workspace)
        #expect(Set(graph.tunnels(targeting: endpoint).map(\.id))
                == Set([first, second, orphan].map { TopologyModel.tunnelID($0.id) }))

        var opened = 0
        workspace.topology.onOpenTunnels = { opened += 1 }
        #expect(workspace.topology.navigate(.endpoint(nodeID: endpoint, address: "[2001:db8::1]:443"),
                                            in: workspace, from: scope) == nil)
        #expect(opened == 1)
        let destination = try #require(workspace.topology.reveal?.destination)
        guard case .tunnels(let target) = destination else {
            Issue.record("Expected a related-tunnel reveal")
            return
        }
        #expect(Set(target.ruleIDs) == Set([first.id, second.id]))
        #expect(target.unavailableCount == 1)
        #expect(workspace.openTunnelEditor == nil)
        #expect(workspace.tunnels.rules == [first, second, orphan, unrelated])
    }

    @Test func refreshedInventoryRejectsRemovedAndAmbiguousObjects() {
        let workspace = Workspace()
        let item = proxy("duplicate")
        let existing = rule(host: "alpha", target: "demo.invalid")
        let endpoint = TopologyModel.endpointID(host: existing.targetHost, port: existing.targetPort)
        workspace.seedForTest(hosts: [host("alpha")], proxies: [item, item], online: false,
                              rules: [existing])
        let scope = TopologyNavigationScope(workspace)
        workspace.topology.onOpenProxyManagement = { Issue.record("Ambiguous proxy opened management") }
        workspace.topology.onOpenTunnels = { Issue.record("Removed target opened management") }
        let request = TopologyNavigationRequest.proxy(nodeID: TopologyModel.proxyID(item.id))

        #expect(workspace.topology.navigate(request, in: workspace, from: scope) == .proxyUnavailable)
        workspace.seedForTest(hosts: [host("alpha")], online: false)
        #expect(workspace.topology.navigate(request, in: workspace, from: scope) == .proxyUnavailable)
        #expect(workspace.topology.navigate(.endpoint(nodeID: endpoint, address: "demo.invalid:443"),
                                            in: workspace, from: scope) == .tunnelsUnavailable)
        #expect(workspace.topology.reveal == nil)
    }

    @Test func staleRevisionAndForeignWorkspaceDoNotCallNavigation() {
        let first = Workspace()
        let second = Workspace()
        first.seedForTest()
        second.seedForTest()
        let oldScope = TopologyNavigationScope(first)
        first.seedForTest()
        first.topology.onOpenActivity = { Issue.record("Stale request opened first workspace") }
        second.topology.onOpenActivity = { Issue.record("Stale request opened second workspace") }

        #expect(first.topology.navigate(.activity, in: first, from: oldScope) == .snapshotChanged)
        #expect(second.topology.navigate(.activity, in: second, from: oldScope) == .snapshotChanged)
        #expect(first.topology.navigate(.activity, in: second,
                                        from: TopologyNavigationScope(second)) == .snapshotChanged)
        #expect(first.topology.reveal == nil)
        #expect(second.topology.reveal == nil)
    }

    @Test func missingManagementEntryReportsRatherThanRoutingElsewhere() {
        let workspace = Workspace()
        workspace.seedForTest()
        #expect(workspace.topology.navigate(.activity, in: workspace, from: TopologyNavigationScope(workspace))
                == .destinationUnavailable)
        #expect(workspace.topology.reveal == nil)
    }

    private func proxy(_ id: String) -> HostProxy {
        HostProxy(id: id, name: "Same Name", protocolName: "https",
                  host: "proxy.invalid", port: 3128, username: nil)
    }

    private func host(_ alias: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: alias, host: "\(alias).invalid")
    }

    private func rule(host: String, target: String, port: Int = 443) -> ForwardRule {
        ForwardRule(id: UUID(), host: host, direction: .local, bindPort: 0,
                    targetHost: target, targetPort: port, name: host, groupId: nil, via: nil)
    }
}
