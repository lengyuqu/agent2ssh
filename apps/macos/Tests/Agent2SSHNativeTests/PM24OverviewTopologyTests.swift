import Foundation
import Testing
@testable import Agent2SSHNative

private func host(_ name: String, address: String = "127.0.0.1", jump: String? = nil,
                  proxy: String? = nil, tags: [String] = [], group: String? = nil) -> Agent2SSHNative.Host {
    Agent2SSHNative.Host(name: name, host: address, user: "tester", port: 22, jumpHost: jump,
         proxyId: proxy, tags: tags, group: group)
}

private func rule(_ id: UUID = UUID(), host: String, bind: Int = 9000, via: String? = nil,
                  target: String = "127.0.0.1") -> ForwardRule {
    ForwardRule(id: id, host: host, direction: .local, bindPort: bind, targetHost: target,
                targetPort: 8080, name: nil, groupId: nil, via: via)
}

private func stat(_ id: UUID, host: String, state: ForwardStats.State,
                  connections: Int = 0, port: Int? = 9000) -> ForwardStats {
    ForwardStats(id: id, host: host, state: state, connected: state == .active,
                 listening: state == .active, connections: connections, bytesTx: 10,
                 bytesRx: 20, effectivePort: port)
}

private func audit(_ id: String, exit: Int?, decision: String? = nil, outcome: String? = nil) -> AuditEntry {
    AuditEntry(id: id, ts: "2026-12-21T10:00:00Z", host: "poc", command: "echo hi",
               exitCode: exit, durationMs: 12, riskLevel: "low", reason: nil,
               changeId: nil, source: "native", action: nil, outcome: outcome,
               decision: decision, decidedBy: nil, originalCommand: nil, riskUnclassified: nil)
}

private func auditSample(_ rows: [AuditEntry]) -> OverviewAuditSample {
    let cutoff = Date(timeIntervalSince1970: 1_797_876_000)
    return OverviewAuditSample(rows: rows, window: OverviewAuditWindow(endingAt: cutoff))
}

@Suite @MainActor
struct PM24OverviewTests {
    @Test func summaryCountsMatchInputsWithoutProbingHosts() throws {
        var inputs = OverviewInputs()
        inputs.available = true
        inputs.hostsLoaded = true
        inputs.hosts = [host("a"), host("b"), host("c")]
        inputs.connections = [
            Connection(host: "a", connected: true, healthy: true, reconnecting: false, lastError: nil),
            Connection(host: "b", connected: false, healthy: false, reconnecting: false, lastError: nil)
        ]
        inputs.pendingApprovals = 2
        inputs.resolvedApprovals = 1
        inputs.tunnelsLoaded = true
        let id = UUID()
        inputs.tunnels = [Tunnel(rule: rule(id, host: "a"), stats: stat(id, host: "a", state: .active),
                                 statsAvailable: true)]
        inputs.audit = auditSample([audit("1", exit: 0), audit("2", exit: 1)])
        inputs.credentialsSupported = true
        inputs.credentialStatus = CredentialStatus(initialized: true, unlocked: true, migrationWarning: nil,
                                                   automatic: true, keyMissing: false)
        inputs.daemonVersion = "0.6.0"
        inputs.daemonPID = 42
        inputs.eventStreamOnline = true
        let snapshot = OverviewModel.build(inputs)
        #expect(snapshot.cards.count == 6)
        #expect(snapshot.card(.hosts)?.value.contains("3") == true)
        #expect(snapshot.card(.hosts)?.state == .ready)
        #expect(snapshot.card(.approvals)?.value.hasPrefix("2") == true)
        #expect(snapshot.card(.anomalies)?.state == .ready)
        #expect(snapshot.card(.anomalies)?.value.contains("1") == true, "审计中 1 条失败执行")
        #expect(snapshot.card(.executions)?.scope?.contains("5000") == true)
        #expect(snapshot.card(.credentials)?.value == inputs.credentialStatus?.label)
        #expect(snapshot.card(.daemon)?.state == .ready)
        #expect(snapshot.card(.hosts)?.route == .hosts)
        #expect(snapshot.card(.credentials)?.route == .credentials)
        #expect(snapshot.card(.anomalies)?.route == .anomalies)
    }

    @Test func unconnectedHostIsNeverReportedAsOfflineOrAbnormal() throws {
        var inputs = OverviewInputs()
        inputs.available = true
        inputs.hostsLoaded = true
        inputs.hosts = [host("idle")]
        inputs.audit = auditSample([])
        let snapshot = OverviewModel.build(inputs)
        let hosts = try #require(snapshot.card(.hosts))
        #expect(hosts.value == "1 台主机")
        #expect(hosts.detail.contains("未连接的主机不计为异常"))
        #expect(!hosts.detail.contains("离线"))
        #expect(hosts.state == .ready)
        // With no failures, anomalies is empty rather than invented.
        #expect(snapshot.card(.anomalies)?.state == .empty)
    }

    @Test func offlineKeepsLastSnapshotAndMarksUncertain() throws {
        var inputs = OverviewInputs()
        inputs.available = false
        inputs.hostsLoaded = true
        inputs.hosts = [host("a")]
        inputs.connections = [Connection(host: "a", connected: true, healthy: true, reconnecting: false, lastError: nil)]
        inputs.pendingApprovals = 1
        inputs.audit = auditSample([audit("1", exit: 0)])
        inputs.lastOnlineAt = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = OverviewModel.build(inputs)
        #expect(snapshot.online == false)
        #expect(snapshot.card(.hosts)?.state == .offline)
        #expect(snapshot.card(.hosts)?.detail.contains("离线") == true)
        #expect(snapshot.card(.hosts)?.detail.contains("最后快照") == true)
        #expect(snapshot.card(.approvals)?.state == .offline)
        #expect(snapshot.card(.executions)?.state == .offline)
        #expect(snapshot.card(.credentials)?.state == .offline)
        #expect(snapshot.card(.daemon)?.state == .offline)
        #expect(snapshot.generatedAt != nil)
    }

    @Test func loadingEmptyFailureUnknownAreDistinct() throws {
        var loading = OverviewInputs()
        loading.available = true
        loading.hostsLoaded = false
        #expect(OverviewModel.build(loading).card(.hosts)?.state == .loading)

        var empty = OverviewInputs()
        empty.available = true
        empty.hostsLoaded = true
        #expect(OverviewModel.build(empty).card(.hosts)?.state == .empty)

        var failed = OverviewInputs()
        failed.available = true
        failed.hostsLoaded = true
        failed.hostsReadError = "boom"
        let failedCard = try #require(OverviewModel.build(failed).card(.hosts))
        #expect(failedCard.state == .failed("boom"))
        #expect(failedCard.value != "0 台主机")

        var unknown = OverviewInputs()
        unknown.available = true
        unknown.credentialsSupported = true
        #expect(OverviewModel.build(unknown).card(.credentials)?.state == .loading)

        var unsupported = OverviewInputs()
        unsupported.available = true
        unsupported.credentialsSupported = false
        #expect(OverviewModel.build(unsupported).card(.credentials)?.state == .unknown("未声明 secrets.unlock"))
    }

    @Test func credentialsSummaryNeverContainsSecrets() throws {
        var inputs = OverviewInputs()
        inputs.available = true
        inputs.hostsLoaded = true
        inputs.credentialsSupported = true
        inputs.credentialStatus = CredentialStatus(initialized: true, unlocked: false, migrationWarning: "hint",
                                                   automatic: false, keyMissing: false)
        let card = try #require(OverviewModel.build(inputs).card(.credentials))
        #expect(card.value == "凭据库已锁定")
        #expect(!card.detail.lowercased().contains("password"))
        #expect(!card.detail.contains("token"))
        #expect(card.detail.contains("自动加密：否"))
    }

    @Test func overviewRouteSetOnlyNavigates() throws {
        let allowed: Set<OverviewRoute> = [.hosts, .approvals, .anomalies, .audit, .tunnels,
                                           .credentials, .diagnostics, .topology]
        var inputs = OverviewInputs()
        inputs.available = true
        inputs.hostsLoaded = true
        let snapshot = OverviewModel.build(inputs)
        for card in snapshot.cards {
            #expect(allowed.contains(card.route))
        }
    }
}

@Suite
struct PM24TopologyTests {
    private func graph(hosts: [Agent2SSHNative.Host], proxies: [HostProxy] = [], rules: [ForwardRule] = [],
                       stats: [UUID: ForwardStats] = [:], statsAvailable: Bool = true,
                       connections: [Connection] = [], online: Bool = true) -> TopologyGraph {
        TopologyModel.build(hosts: hosts, proxies: proxies, rules: rules, stats: stats,
                            statsAvailable: statsAvailable, connections: connections, online: online)
    }

    @Test func buildsDirectedJumpProxyTunnelEdgesWithStableIDs() throws {
        let proxy = HostProxy(id: "p1", name: "corp", protocolName: "socks5", host: "10.0.0.2", port: 1080)
        let id = UUID()
        let r = rule(id, host: "edge", bind: 9000, via: "bastion")
        let g = graph(hosts: [host("bastion"), host("edge", jump: "bastion", proxy: "p1")],
                      proxies: [proxy], rules: [r],
                      stats: [id: stat(id, host: "edge", state: .active, connections: 2)],
                      connections: [Connection(host: "edge", connected: true, healthy: true,
                                               reconnecting: false, lastError: nil)])
        #expect(g.nodes.contains { $0.id == "host:bastion" })
        #expect(g.nodes.contains { $0.id == "host:edge" })
        #expect(g.nodes.contains { $0.id == "proxy:p1" })
        #expect(g.nodes.contains { $0.id == "tunnel:\(id.uuidString)" })
        // Jump dependency: edge -> bastion.
        let jump = try #require(g.edges.first { $0.kind == .jump })
        #expect(jump.from == "host:edge")
        #expect(jump.to == "host:bastion")
        let proxyEdge = try #require(g.edges.first { $0.kind == .proxy })
        #expect(proxyEdge.from == "host:edge")
        #expect(proxyEdge.to == "proxy:p1")
        let tunnelEdge = try #require(g.edges.first { $0.kind == .tunnel })
        #expect(tunnelEdge.from == "host:edge")
        #expect(tunnelEdge.to == "tunnel:\(id.uuidString)")
        let viaEdge = try #require(g.edges.first { $0.kind == .tunnelVia })
        #expect(viaEdge.from == "tunnel:\(id.uuidString)")
        #expect(viaEdge.to == "host:bastion")
        // Runtime state is separate from configuration edges.
        #expect(g.node("host:edge")?.runtime == .connected)
        #expect(g.node("host:bastion")?.runtime == .notConnected)
        #expect(g.node("tunnel:\(id.uuidString)")?.runtime == .active)
        #expect(g.issues.isEmpty)
    }

    @Test func missingReferencesAreReportedNotFabricated() throws {
        let id = UUID()
        let r = rule(id, host: "ghost", via: "missing-jump")
        let g = graph(hosts: [host("edge", jump: "missing-jump", proxy: "nope")], rules: [r])
        #expect(Set(g.edges.map(\.kind)) == [.managedHost, .tunnelTarget], "configured relations must still resolve")
        #expect(Set(g.issues.map(\.kind)) == Set([TopologyIssue.Kind.missingJump, TopologyIssue.Kind.missingProxy, TopologyIssue.Kind.missingVia]))
        let issueHosts = g.issues.flatMap(\.nodeIDs)
        #expect(issueHosts.contains("host:edge"))
        #expect(g.node("host:edge")?.missingReferences.count == 2)
        // Tunnel exists as a node but its host/via relations are marked missing.
        let tunnel = try #require(g.node("tunnel:\(id.uuidString)"))
        #expect(tunnel.missingReferences.count == 2)
        #expect(g.node("host:edge")?.runtime == .notConnected)
    }

    @Test func duplicateHostNamesAndCyclesAreHandled() throws {
        let a = host("a", jump: "b")
        let b = host("b", jump: "a")
        let dup = host("a", jump: nil)
        let g = graph(hosts: [a, b, dup])
        #expect(g.hostNodes.count == 2, "重名主机只显示一条")
        #expect(g.issues.contains { $0.kind == .duplicateHost })
        let cycle = try #require(g.issues.first { $0.kind == .cycle })
        #expect(Set(cycle.nodeIDs) == ["host:a", "host:b"])
        #expect(g.node("host:a")?.inCycle == true)
        #expect(g.node("host:b")?.inCycle == true)
        let selfJump = graph(hosts: [host("solo", jump: "solo")])
        #expect(selfJump.issues.contains { $0.kind == .selfJump })
        #expect(!selfJump.edges.contains { $0.kind == .jump })
    }

    @Test func offlineAndMissingStatsBecomeUnknownNotEmpty() throws {
        let id = UUID()
        let offline = graph(hosts: [host("a")], rules: [rule(id, host: "a")],
                            stats: [id: stat(id, host: "a", state: .active)],
                            connections: [Connection(host: "a", connected: true, healthy: true,
                                                     reconnecting: false, lastError: nil)],
                            online: false)
        #expect(offline.node("host:a")?.runtime == .unknown)
        #expect(offline.node("tunnel:\(id.uuidString)")?.runtime == .unknown)
        let noStats = graph(hosts: [host("a")], rules: [rule(id, host: "a")],
                            stats: [id: stat(id, host: "a", state: .active)], statsAvailable: false)
        #expect(noStats.node("tunnel:\(id.uuidString)")?.runtime == .unknown)
        let failed = graph(hosts: [host("a")], rules: [rule(id, host: "a")],
                           stats: [id: stat(id, host: "a", state: .error, port: nil)])
        #expect(failed.node("tunnel:\(id.uuidString)")?.runtime == .failed)
    }

    @Test func layoutIsDeterministicAndRespectsJumpOrder() throws {
        let g = graph(hosts: [host("web", jump: "bastion"), host("bastion"), host("db")],
                      proxies: [HostProxy(id: "p", name: "proxy", protocolName: "http", host: "h", port: 80)],
                      rules: [rule(UUID(), host: "web")])
        let first = TopologyModel.layout(g)
        let second = TopologyModel.layout(g)
        #expect(first == second)
        let edge = try #require(first.point("host:web"))
        let bastion = try #require(first.point("host:bastion"))
        #expect(bastion.x < edge.x, "跳板机排在依赖它的主机左侧")
        let proxy = try #require(first.point("proxy:p"))
        #expect(proxy.x > max(bastion.x, edge.x))
        // A managed host without another dependency still connects to the daemon.
        #expect(first.point("host:db") != nil)
        #expect(g.edges.contains { $0.from == TopologyModel.daemonID && $0.to == "host:db" })
        #expect(Set(g.orphanIDs).contains("proxy:p"))
    }

    @Test func largeTopologyLayoutIsFastAndBounded() throws {
        let count = 1200
        var hosts: [Agent2SSHNative.Host] = []
        var rules: [ForwardRule] = []
        for i in 0..<count {
            hosts.append(host("h\(i)", jump: i % 5 == 0 ? nil : "h\(i - i % 5)"))
            if i % 4 == 0 { rules.append(rule(UUID(), host: "h\(i)", bind: 8000 + i)) }
        }
        let start = ContinuousClock.now
        let g = TopologyModel.build(hosts: hosts, proxies: [], rules: rules, stats: [:],
                                    statsAvailable: false,
                                    connections: [], online: true)
        let layout = TopologyModel.layout(g)
        let elapsed = ContinuousClock.now - start
        #expect(g.nodes.count == count + rules.count + 2, "daemon and one shared endpoint")
        #expect(layout.positions.count == g.nodes.count)
        #expect(elapsed < .milliseconds(1500), "1200 节点布局耗时 \(elapsed)")
    }

    @Test func emptyTopologyStillShowsLocalDaemonAndFitsInsideNarrowCanvas() throws {
        let g = graph(hosts: [])
        #expect(g.nodes.map(\.id) == [TopologyModel.daemonID])
        #expect(g.node(TopologyModel.daemonID)?.runtime == .online)
        #expect(g.edges.isEmpty)
        #expect(graph(hosts: [], online: false).node(TopologyModel.daemonID)?.runtime == .offline)
        let canvas = CGSize(width: 208, height: 147)
        let content = CGSize(width: 2_400, height: 800)
        let scale = TopologyGeometry.fittedScale(canvas: canvas, content: content)
        #expect(content.width * scale <= canvas.width - 28)
        #expect(content.height * scale <= canvas.height - 28)
        #expect(scale > 0)
    }

    @Test func tunnelEndpointsDeduplicateWithoutConflatingProxyOrTunnelNames() throws {
        let first = rule(host: "poc", target: "APP.Example")
        let second = rule(host: "missing", target: "app.example")
        let proxyA = HostProxy(id: "one", name: "app.example:8080", protocolName: "http", host: "p", port: 1)
        let proxyB = HostProxy(id: "two", name: proxyA.name, protocolName: "http", host: "p", port: 2)
        let g = graph(hosts: [host("poc", proxy: proxyA.id)], proxies: [proxyA, proxyB],
                      rules: [first, first, first, second])
        let endpoint = try #require(g.nodes.first { $0.kind == .endpoint })
        #expect(g.nodes.filter { $0.kind == .endpoint }.count == 1)
        #expect(g.nodes.filter { $0.kind == .tunnel }.count == 2)
        #expect(g.nodes.filter { $0.kind == .proxy }.count == 2)
        #expect(g.edges.filter { $0.kind == .tunnelTarget }.map(\.to) == [endpoint.id, endpoint.id])
        #expect(g.edges.first { $0.kind == .proxy }?.to == TopologyModel.proxyID(proxyA.id))
        #expect(g.issues.filter { $0.kind == .duplicateTunnel }.count == 1)
        #expect(TopologyModel.endpointID(host: "[::1]", port: 80) == TopologyModel.endpointID(host: "::1", port: 80))
        let layout = TopologyModel.layout(g)
        #expect(try #require(layout.columns[endpoint.id]) > #require(layout.columns[TopologyModel.tunnelID(first.id)]))
    }

    @Test func manualRetentionAutoReuseAndPTYAreSeparateFacts() throws {
        let reuse = Connection.AutoReuse(state: "idle", activeChannels: 0, reusedChannels: 3, idleRemainingSecs: 5)
        let pool = Connection(host: "pool", connected: false, healthy: false, reconnecting: false,
                              lastError: nil, autoReuse: reuse)
        let retained = Connection(host: "retained", connected: true, healthy: true, reconnecting: false,
                                  lastError: nil, autoReuse: reuse)
        let inputs = [host("pool"), host("retained"), host("pty-only")]
        let graph = TopologyModel.build(hosts: inputs, proxies: [], rules: [], stats: [:],
                                        statsAvailable: true, connections: [pool, retained], online: true,
                                        terminalCounts: ["pool": 2, "pty-only": 1],
                                        daemon: .init(address: "127.0.0.1:7722", version: "fixture", pid: 1234))
        #expect(graph.node("host:pool")?.runtime == .reuseIdle)
        #expect(graph.node("host:retained")?.runtime == .connected)
        #expect(graph.node("host:pty-only")?.runtime == .notConnected)
        #expect(graph.node("host:pool")?.facts.contains { $0.label == L("PTY 会话") && $0.value == "2" } == true)
        #expect(graph.node(TopologyModel.daemonID)?.facts.contains { $0.value == "fixture" } == true)
        let unread = TopologyModel.build(hosts: inputs, proxies: [], rules: [], stats: [:],
                                         statsAvailable: true, connections: [], online: true, connectionsKnown: false)
        #expect(unread.node("host:pool")?.runtime == .unknown)
    }

    @Test func runtimeStatesDistinguishReconnectDegradedFailure() throws {
        let hosts = [host("a"), host("b"), host("c"), host("d")]
        let connections = [
            Connection(host: "a", connected: false, healthy: false, reconnecting: true, lastError: nil),
            Connection(host: "b", connected: true, healthy: false, reconnecting: false, lastError: nil),
            Connection(host: "c", connected: false, healthy: false, reconnecting: false, lastError: "boom")
        ]
        let g = graph(hosts: hosts, connections: connections)
        #expect(g.node("host:a")?.runtime == .reconnecting)
        #expect(g.node("host:b")?.runtime == .degraded)
        #expect(g.node("host:c")?.runtime == .failed)
        #expect(g.node("host:d")?.runtime == .notConnected)
    }
}
