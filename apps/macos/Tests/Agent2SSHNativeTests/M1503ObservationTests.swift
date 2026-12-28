import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1503ObservationTests {
    @Test func registeredOverviewShowsOnlyConfirmedSummaries() throws {
        var inputs = OverviewInputs()
        inputs.remoteService = "peer-a"
        inputs.available = true
        inputs.hostsLoaded = true
        inputs.hosts = [Agent2SSHNative.Host(name: "peer-host", host: "peer.example")]
        inputs.openTerminalCount = 1
        inputs.connections = [Connection(host: "peer-host", connected: true, healthy: true,
                                         reconnecting: false, lastError: nil)]
        inputs.pendingApprovals = 3
        inputs.credentialsSupported = true
        inputs.credentialStatus = CredentialStatus(initialized: true, unlocked: true, migrationWarning: nil,
                                                   automatic: true, keyMissing: false)
        inputs.daemonVersion = "0.9.4"
        inputs.daemonPID = 5150

        let restricted = OverviewModel.build(inputs)
        #expect(restricted.card(.hosts)?.state == .ready)
        #expect(restricted.card(.hosts)?.detail.contains(L("保持连接状态未知")) == true)
        #expect(restricted.card(.hosts)?.detail.contains(L("交互终端 \(1) 个")) == true)
        #expect(restricted.card(.approvals)?.state == .unknown(L("不可用")))
        #expect(restricted.card(.executions)?.state == .unknown(L("不可用")))
        #expect(restricted.card(.credentials)?.actionTitle.isEmpty == true)
        #expect(restricted.card(.daemon)?.detail.contains("PID 5150") == true)
        #expect(restricted.card(.daemon)?.route == .topology)

        inputs.remoteConnectionsKnown = true
        inputs.remoteOperationsAllowed = true
        inputs.remoteApprovalsKnown = true
        inputs.remoteEventsSupported = true
        inputs.eventStreamOnline = true
        inputs.audit = .init(rows: [], window: .init(endingAt: .now))
        let confirmed = OverviewModel.build(inputs)
        #expect(confirmed.card(.hosts)?.detail.contains(L("保持连接 \(1) 台")) == true)
        #expect(confirmed.card(.hosts)?.detail.contains(L("重连中 \(0) 台")) == true)
        #expect(confirmed.card(.hosts)?.detail.contains(L("交互终端 \(1) 个")) == true)
        #expect(confirmed.card(.approvals)?.value == L("\(3) 条待审批"))
        #expect(confirmed.card(.executions)?.state == .empty)
        #expect(confirmed.card(.daemon)?.detail.contains(L("事件流在线")) == true)

        inputs.available = false
        inputs.syncedAt = .now
        let offline = OverviewModel.build(inputs)
        #expect(offline.generatedAt == nil)
        #expect(offline.card(.hosts)?.value == L("未知"))
        #expect(offline.card(.approvals)?.state == .unknown(L("不可用")))
    }

    @Test func registeredGraphUsesServiceIdentityAndVisibleRouteProxies() throws {
        let proxy = HostProxy(id: "p", name: "peer-proxy", protocolName: "socks5",
                              host: "proxy.example", port: 1080)
        let host = Agent2SSHNative.Host(name: "peer-host", host: "peer.example", proxyId: proxy.id)
        let proxies = TopologyModel.visibleProxies(projected: [proxy, proxy], managed: [])
        let graph = TopologyModel.build(hosts: [host], proxies: proxies, rules: [], stats: [:],
                                        statsAvailable: false, connections: [], online: true,
                                        connectionsKnown: false,
                                        daemon: .init(address: "peer.example:7722", service: "peer-a"))
        let service = try #require(graph.node(TopologyModel.daemonID))
        #expect(service.label == L("登记服务 · \("peer-a")"))
        #expect(service.subtitle == "peer.example:7722")
        #expect(graph.node(TopologyModel.hostID(host.name))?.runtime == .unknown)
        #expect(graph.edges.filter { $0.kind == .proxy }.count == 1)
        #expect(graph.nodes.filter { $0.kind == .proxy }.count == 1)
    }

    @Test func tunnelLocateRejectsRemovedReplacedOrAmbiguousRules() {
        let id = UUID()
        let rule = ForwardRule(id: id, host: "peer-host", direction: .local, bindPort: 9000,
                               targetHost: "target.example", targetPort: 443, name: nil, groupId: nil, via: nil)
        let target = TopologyTunnelTarget(nodeID: TopologyModel.tunnelID(id), address: rule.label,
                                          ruleIDs: [id], unavailableCount: 0, frozenRules: [rule])
        let replaced = ForwardRule(id: id, host: "peer-host", direction: .local, bindPort: 9000,
                                   targetHost: "another.example", targetPort: 443, name: nil, groupId: nil, via: nil)
        #expect(target.matches([rule]) == Set([id]))
        #expect(target.matches([]) == [])
        #expect(target.matches([replaced]) == [])
        #expect(target.matches([rule, rule]) == [])
    }

    @Test func clearedAuditDropsLateReadAndPreviousSample() async {
        let store = OverviewAuditStore()
        let revision = UUID()
        await store.refresh(revision: revision) { .init(rows: [], window: $0) }.value
        #expect(store.sample != nil)

        let started = AsyncStream<Void>.makeStream()
        let read = store.refresh(revision: revision) { window in
            started.continuation.yield(())
            started.continuation.finish()
            try? await Task.sleep(for: .seconds(5))
            return .init(rows: [], window: window)
        }
        for await _ in started.stream { break }
        store.reset()
        await read.value

        #expect(store.sample == nil)
        #expect(store.requestedWindow == nil)
        #expect(!store.loading)
    }
}
