import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor @Suite("M13-01 Tunnel Host Filtering")
struct TunnelHostFilterTests {
    @Test func owningHostIsIndependentOfJumpAndDestination() {
        let first = rule(host: "host2", via: "host10")
        let second = rule(host: "host10", via: "host2")
        let store = TunnelStore()
        store.seedForTest(rules: [second, first], capability: .withoutStats, stats: [])
        store.filterHosts(to: first.host)
        let scope = TunnelListScope(sorted: store.sorted, host: store.hostFilter)
        #expect(first.targetHost == second.targetHost)
        #expect(scope.hosts == ["host2", "host10"])
        #expect(scope.visible.map(\.id) == [first.id])
        #expect(scope.selectedRules(scope.visibleIDs) == [first])
        #expect(scope.selectedRules([first.id, second.id]) == nil)
        #expect(!scope.hasStats)
    }

    @Test func deletionAndServiceChangeInvalidateTheFilter() {
        let first = rule(host: "one")
        let second = rule(host: "two")
        let store = TunnelStore()
        store.seedForTest(rules: [first, second], capability: .withoutStats, stats: [])
        store.filterHosts(to: first.host)
        store.seedForTest(rules: [second, first], capability: .withoutStats, stats: [])
        #expect(store.hostFilter == first.host)
        #expect(TunnelStore().hostFilter == nil)

        store.seedForTest(rules: [second], capability: .withoutStats, stats: [])
        #expect(store.hostFilter == nil)
        #expect(TunnelListScope(sorted: store.sorted, host: store.hostFilter).visible.map(\.id) == [second.id])
        store.filterHosts(to: second.host)
        store.reset()
        store.seedForTest(rules: [second, first], capability: .withoutStats, stats: [])
        #expect(store.hostFilter == nil)
    }

    @Test func stateChangesOnlyAffectTheVisibleStatisticsAndSorting() {
        let first = rule(host: "one")
        let peer = rule(host: "one")
        let hidden = rule(host: "two")
        let store = TunnelStore()
        store.seedForTest(rules: [hidden, peer, first], capability: .live,
                          stats: [stats(first, running: true), stats(hidden, running: true)])
        store.filterHosts(to: first.host)
        var scope = TunnelListScope(sorted: store.sorted, host: store.hostFilter)
        #expect(scope.visible.map(\.id) == [first.id, peer.id])
        #expect(scope.listeningCount == 1)
        #expect(scope.totalConnections == 2)
        #expect(scope.totalBytes == 30)

        store.seedForTest(rules: [first, peer, hidden], capability: .live,
                          stats: [stats(first, running: false), stats(hidden, running: true)])
        scope = TunnelListScope(sorted: store.sorted, host: store.hostFilter)
        #expect(scope.listeningCount == 0)
        #expect(scope.hasStats)
        #expect(scope.totalConnections == 2)
        #expect(scope.totalBytes == 30)
        #expect(scope.visibleIDs == [first.id, peer.id])

        store.seedForTest(rules: [first, peer, hidden], capability: .withoutStats, stats: [])
        let tied = TunnelListScope(sorted: store.sorted, host: store.hostFilter).visible.map(\.id)
        store.seedForTest(rules: [hidden, peer, first], capability: .withoutStats, stats: [])
        #expect(TunnelListScope(sorted: store.sorted, host: store.hostFilter).visible.map(\.id) == tied)
    }

    @Test func topologyRevealsRelatedRulesAcrossHostsAndRestoresTheFilter() {
        let owned = rule(host: "one")
        let related = rule(host: "two")
        let store = TunnelStore()
        store.seedForTest(rules: [owned, related], capability: .withoutStats, stats: [])
        store.filterHosts(to: owned.host)

        let sameHost = TunnelListScope(sorted: store.sorted, host: store.hostFilter, revealing: [owned.id])
        #expect(!sameHost.liftedForTopology)
        #expect(sameHost.visibleIDs == [owned.id])
        let acrossHosts = TunnelListScope(sorted: store.sorted, host: store.hostFilter,
                                         revealing: [owned.id, related.id])
        #expect(acrossHosts.liftedForTopology)
        #expect(acrossHosts.host == nil)
        #expect(acrossHosts.visibleIDs == [owned.id, related.id])
        #expect(store.hostFilter == owned.host)

        let afterClose = TunnelListScope(sorted: store.sorted, host: store.hostFilter)
        #expect(afterClose.host == owned.host)
        #expect(afterClose.visibleIDs == [owned.id])
    }

    @Test func confirmationRejectsChangedRulesHiddenRulesAndStaleServices() throws {
        let first = rule(host: "one")
        let second = rule(host: "two")
        let store = TunnelStore()
        store.seedForTest(rules: [first, second], capability: .withoutStats, stats: [])
        let all = TunnelListScope(sorted: store.sorted, host: nil)
        let instance = UUID()
        let revision = UUID()
        let rules = try #require(all.selectedRules(all.visibleIDs))
        let confirmation = TunnelControlSelection(action: .stop, rules: rules, instance: instance, revision: revision)
        #expect(confirmation.ids == [first.id, second.id])
        #expect(confirmation.matches(all, instance: instance, revision: revision))
        #expect(!confirmation.matches(all, instance: UUID(), revision: revision))
        #expect(!confirmation.matches(all, instance: instance, revision: UUID()))

        let hidden = TunnelListScope(sorted: store.sorted, host: first.host)
        #expect(!confirmation.matches(hidden, instance: instance, revision: revision))

        store.seedForTest(rules: [first, second], capability: .live, stats: [stats(second, running: true)])
        let reordered = TunnelListScope(sorted: store.sorted, host: nil)
        #expect(reordered.visible.map(\.id) == [second.id, first.id])
        #expect(confirmation.matches(reordered, instance: instance, revision: revision))

        store.seedForTest(rules: [rule(id: first.id, host: first.host, via: "changed-jump"), second],
                          capability: .withoutStats, stats: [])
        let changed = TunnelListScope(sorted: store.sorted, host: nil)
        #expect(!confirmation.matches(changed, instance: instance, revision: revision))
    }

    private func rule(id: UUID = UUID(), host: String, via: String? = nil) -> ForwardRule {
        ForwardRule(id: id, host: host, direction: .local, bindPort: 0,
                    targetHost: "127.0.0.1", targetPort: 8080, name: nil, groupId: nil, via: via)
    }

    private func stats(_ rule: ForwardRule, running: Bool) -> ForwardStats {
        ForwardStats(id: rule.id, host: rule.host, state: running ? .active : .stopped,
                     connected: running, listening: running, connections: 2, bytesTx: 10, bytesRx: 20,
                     effectivePort: running ? 50123 : nil)
    }
}
