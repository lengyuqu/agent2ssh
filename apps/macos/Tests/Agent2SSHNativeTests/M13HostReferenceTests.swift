import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M13HostReferenceTests {
    private let host = Agent2SSHNative.Host(name: "shared", host: "127.0.0.1", port: 2022,
                                           keyPath: "/fixture/demo-key", proxyId: "tunnel-proxy")
    private let proxy = HostProxy(id: "tunnel-proxy", name: "Fixture", protocolName: "socks5",
                                  host: "127.0.0.1", port: 1111, username: nil)
    private let key = ManagedKey(name: "demo-key", privatePath: "/fixture/demo-key", publicPath: "/fixture/demo-key.pub",
                                 publicKey: "synthetic", keyType: "ed25519", createdAt: nil)

    @Test func equalAliasesAreBoundToOneServiceAndRevision() {
        let local = Workspace(), other = Workspace()
        local.seedForTest(hosts: [host], proxies: [proxy])
        other.seedForTest(hosts: [host], proxies: [proxy])
        let target = HostReferenceTarget(workspace: local, alias: host.name, source: .proxy(proxy))
        #expect(target.matches(local))
        #expect(!target.matches(other))
        local.seedForTest(hosts: [host], proxies: [proxy])
        #expect(!target.matches(local))
        #expect(local.tabs.sessions.isEmpty && other.tabs.sessions.isEmpty)
    }

    @Test func hostReferencesValidateTheSourceNotJustItsLabel() throws {
        let local = Workspace()
        let rule = ForwardRule(id: UUID(), host: host.name, direction: .local, bindPort: 0,
                               targetHost: "localhost", targetPort: 8100, name: "forward", groupId: nil, via: nil)
        local.seedForTest(hosts: [host], proxies: [proxy], rules: [rule])
        let route = try #require(local.sharedHostRoute(host.name))
        let reference = HostReferenceTarget(workspace: local, alias: host.name, source: .tunnel(rule))
        #expect(reference.matches(local))
        let changedProxy = HostProxy(id: "unrelated", name: proxy.name, protocolName: proxy.protocolName,
                                     host: proxy.host, port: proxy.port, username: nil)
        #expect(!HostReferenceSource.proxy(changedProxy).matches(route, remote: false))
        #expect(HostReferenceSource.key(key).matches(route, remote: true))
        #expect(!HostReferenceSource.keyMatches(key, path: "/other/demo-key", remote: true))
        local.tunnels.seedForTest(rules: [], capability: .live, stats: [])
        #expect(!reference.matches(local))
    }

    @Test func visibleReferenceNamesHaveAStableNaturalOrder() {
        #expect(HostReferenceList.ordered(["db10", "db2", "db1", "db2"]) == ["db1", "db2", "db10"])
    }
}
