import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct RemoteConnectionSnapshotTests {
    typealias Host = Agent2SSHNative.Host

    @Test func theDaemonRowsDistinguishRetainedReconnectingAndAutomaticReuse() throws {
        let hosts = ["same", "retry", "idle", "active", "starting", "absent", "duplicate", "none", "bad"]
            .map { Host(name: $0, host: "peer.example") }
        let scope = scope("peer", hosts: hosts)
        var snapshot = RemoteConnectionSnapshot()
        let readRequest = snapshot.begin(scope)
        let read = try #require(readRequest)
        let rows = try Daemon.decode([Connection].self, from: Data(#"""
        [
            {"host":"same","connected":true,"healthy":true,"reconnecting":false},
            {"host":"retry","connected":true,"healthy":false,"reconnecting":true},
            {"host":"idle","connected":false,"healthy":false,"reconnecting":false,
             "auto_reuse":{"state":"idle","active_channels":0,"reused_channels":3,"idle_remaining_secs":4}},
            {"host":"active","connected":false,"healthy":false,"reconnecting":false,
             "auto_reuse":{"state":"active","active_channels":2,"reused_channels":3}},
            {"host":"starting","connected":false,"healthy":false,"reconnecting":false,
             "auto_reuse":{"state":"connecting","active_channels":0,"reused_channels":0}},
            {"host":"none","connected":false,"healthy":false,"reconnecting":false},
            {"host":"bad","connected":false,"healthy":false,"reconnecting":false,"state":"recovery_failed"},
            {"host":"duplicate","connected":false,"healthy":false,"reconnecting":false},
            {"host":"duplicate","connected":true,"healthy":true,"reconnecting":false},
            {"host":"out-of-inventory","connected":true,"healthy":true,"reconnecting":false}
        ]
        """#.utf8))

        let readApplied = snapshot.finish(read, current: scope, result: .success(rows))
        #expect(readApplied)
        #expect(snapshot.state == .loaded([
            "same": .retained, "retry": .reconnecting, "idle": .automatic("idle"),
            "active": .automatic("active"), "starting": .automatic("connecting"),
            "none": .unretained, "bad": .unhealthy,
        ]))
        let ranks = snapshot.state.statuses.mapValues(\.rank)
        #expect(HostSortOrder.statusAscending.sorted(hosts, connectionRanks: ranks).map(\.name)
                == ["none", "active", "idle", "starting", "bad", "retry", "same", "absent", "duplicate"])
        #expect(HostSortOrder.statusDescending.sorted(hosts, connectionRanks: ranks).map(\.name)
                == ["same", "retry", "bad", "active", "idle", "starting", "none", "absent", "duplicate"])
        #expect(HostSortOrder.defaultOrder.sorted(hosts, connectionRanks: ranks) == hosts)
        #expect(HostSortOrder.statusDescending.sorted(hosts, connectionRanks: [:]) == hosts)
    }

    @Test func delayedReadCannotCrossServicesRevisionsOrRouteChanges() throws {
        let hostA = Host(name: "same", host: "peer-a.example")
        let hostB = Host(name: "same", host: "peer-b.example")
        let a = scope("peer-a", hosts: [hostA])
        let b = scope("peer-b", hosts: [hostB], instance: a.instance, revision: a.revision)
        let restarted = scope(a.service, hosts: [hostA], revision: a.revision)
        let revised = scope(a.service, hosts: [hostA], instance: a.instance)
        let rerouted = scope(a.service, hosts: [hostB], instance: a.instance, revision: a.revision)
        let retained = connection("same", connected: true)
        for current in [b, restarted, revised, rerouted] {
            var snapshot = RemoteConnectionSnapshot()
            let delayedRequest = snapshot.begin(a)
            let delayed = try #require(delayedRequest)
            let repeated = snapshot.begin(a)
            #expect(repeated == nil)
            let delayedApplied = snapshot.finish(delayed, current: current, result: .success([retained]))
            #expect(!delayedApplied)
            #expect(snapshot.state == .unknown)
            let nextRequest = snapshot.begin(current)
            let next = try #require(nextRequest)
            let nextApplied = snapshot.finish(next, current: current, result: .success([connection("same")]))
            #expect(nextApplied)
            #expect(snapshot.state.statuses["same"] == .unretained)
            let replayApplied = snapshot.finish(delayed, current: a, result: .success([retained]))
            #expect(!replayApplied)
            #expect(snapshot.state.statuses["same"] == .unretained)
        }
    }

    @Test func capabilityAndPermissionFailuresExposeUnknownState() throws {
        typealias State = RemoteConnectionSnapshot.State
        #expect(State.accessIssue(proxySupported: true, peerSupported: true, permitted: true) == nil)
        #expect(State.accessIssue(proxySupported: true, peerSupported: true, permitted: false) == .permissionRequired)
        #expect(State.accessIssue(proxySupported: true, peerSupported: true, permitted: nil) == .unsupported)
        #expect(State.accessIssue(proxySupported: false, peerSupported: true, permitted: true) == .unsupported)
        #expect(State.accessIssue(proxySupported: true, peerSupported: false, permitted: true) == .unsupported)

        let scope = scope("peer", hosts: [Host(name: "same", host: "peer.example")])
        var snapshot = RemoteConnectionSnapshot()
        let firstRequest = snapshot.begin(scope)
        let first = try #require(firstRequest)
        let firstApplied = snapshot.finish(first, current: scope, result: .success([connection("same", connected: true)]))
        #expect(firstApplied)

        let refusedRequest = snapshot.begin(scope)
        let refused = try #require(refusedRequest)
        let refusedApplied = snapshot.finish(refused, current: scope,
                                result: .failure(DaemonError(message: "forbidden", status: 403)))
        #expect(refusedApplied)
        #expect(snapshot.state == .permissionRequired)
        #expect(snapshot.state.statuses.isEmpty)
        let legacyRequest = snapshot.begin(scope)
        let legacy = try #require(legacyRequest)
        let legacyApplied = snapshot.finish(legacy, current: scope,
                                result: .failure(DaemonError(message: "missing route", status: 404)))
        #expect(legacyApplied)
        #expect(snapshot.state == .unsupported)
        #expect(snapshot.state.statuses.isEmpty)
    }

    @Test func lostServiceInvalidatesPendingReadAndCanRecoverAtTheSameRevision() throws {
        let scope = scope("peer", hosts: [Host(name: "same", host: "peer.example")])
        var snapshot = RemoteConnectionSnapshot()
        let firstRequest = snapshot.begin(scope)
        let first = try #require(firstRequest)
        let firstApplied = snapshot.finish(first, current: scope, result: .success([connection("same", connected: true)]))
        #expect(firstApplied)

        let offlineRequest = snapshot.begin(scope)
        let offline = try #require(offlineRequest)
        let offlineApplied = snapshot.finish(offline, current: scope,
                                result: .failure(DaemonError(message: "offline", code: "remote_unavailable")))
        #expect(offlineApplied)
        #expect(snapshot.state == .offline)
        #expect(snapshot.state.statuses.isEmpty)

        let delayedRequest = snapshot.begin(scope)
        let delayed = try #require(delayedRequest)
        snapshot.invalidate()
        let recoveredRequest = snapshot.begin(scope)
        let recovered = try #require(recoveredRequest)
        let lateApplied = snapshot.finish(delayed, current: scope, result: .success([connection("same", connected: true)]))
        #expect(!lateApplied)
        #expect(snapshot.state.statuses.isEmpty)
        let recoveredApplied = snapshot.finish(recovered, current: scope, result: .success([connection("same")]))
        #expect(recoveredApplied)
        #expect(snapshot.state.statuses["same"] == .unretained)
    }

    private func scope(_ service: String, hosts: [Host], instance: UUID = UUID(),
                       revision: UUID = UUID()) -> RemoteConnectionSnapshot.Scope {
        let routes = hosts.compactMap { host in
            SharedHostRoute(alias: host.name, hosts: hosts, proxies: []).map {
                (host.name, RemoteEditorRoutePayload(route: $0))
            }
        }
        return .init(service: service, instance: instance, revision: revision,
                     routes: Dictionary(uniqueKeysWithValues: routes))
    }

    private func connection(_ alias: String, connected: Bool = false) -> Connection {
        Connection(host: alias, connected: connected, healthy: connected, reconnecting: false, lastError: nil)
    }
}
