import Foundation
import Testing
@testable import Agent2SSHNative

@Suite
struct M073SessionPresentationTests {
    @Test func interactivePanesAndAutomaticTransportLeaveOtherCountsAtZero() {
        let pooled = Connection(host: "alpha", connected: false, healthy: false, reconnecting: false,
                                lastError: nil, autoReuse: .init(state: "active", activeChannels: 2,
                                                               reusedChannels: 1, idleRemainingSecs: nil))
        let counts = SessionCounts(interactiveTerminals: 2, connections: [pooled], persistent: [], resident: [])
        #expect(counts.interactiveTerminals == 2)
        #expect(counts.retainedHosts == 0)
        #expect(counts.persistentTerminals == 0)
        #expect(counts.residentShells == 0)
    }

    @Test func persistentTerminalsAndResidentShellsComeFromTheirOwnLists() {
        let retained = Connection(host: "alpha", connected: true, healthy: true, reconnecting: false, lastError: nil)
        let reconnecting = Connection(host: "beta", connected: false, healthy: false, reconnecting: true, lastError: nil)
        let ptys = [PersistentSession(id: "one", host: "alpha"), PersistentSession(id: "two", host: "alpha")]
        let shells = [ResidentSessionSummary(id: "one", host: "local", label: "shell", idleSecs: nil, dead: false)]
        let counts = SessionCounts(interactiveTerminals: 3, connections: [retained, reconnecting],
                                   persistent: ptys, resident: shells)
        #expect(counts.interactiveTerminals == 3)
        #expect(counts.retainedHosts == 1)
        #expect(counts.persistentTerminals == 2)
        #expect(counts.residentShells == 1)
    }

    @Test @MainActor func unboundListsAreUnknownAndLoadedEmptyConnectionsAreZero() {
        let workspace = Workspace()
        let unavailable = SessionCounts.snapshot(workspace)
        #expect(unavailable.retainedHosts == nil)
        #expect(unavailable.persistentTerminals == nil)
        #expect(unavailable.residentShells == nil)
        workspace.seedForTest()
        let partial = SessionCounts.snapshot(workspace)
        #expect(partial.retainedHosts == 0)
        #expect(partial.persistentTerminals == nil)
        #expect(partial.residentShells == nil)
    }

    @Test func overviewLabelsInteractivePanesAndDistinguishesUnconfirmedConnections() throws {
        var inputs = OverviewInputs()
        inputs.available = true
        inputs.hostsLoaded = true
        inputs.hosts = [Agent2SSHNative.Host(name: "alpha", host: "127.0.0.1")]
        inputs.openTerminalCount = 2

        let unknown = try #require(OverviewModel.build(inputs).card(.hosts))
        #expect(unknown.detail.contains(L("交互终端 \(2) 个")))
        #expect(unknown.detail.contains(L("保持连接状态未知")))

        inputs.localConnectionsKnown = true
        let known = try #require(OverviewModel.build(inputs).card(.hosts))
        #expect(known.detail.contains(L("交互终端 \(2) 个")))
        #expect(known.detail.contains(L("保持连接 \(0) 台")))
    }

    @Test func occupancyLabelsKeepExactSourceForDetailsAndNormalizedLimitKey() throws {
        let payload = """
        {"sessions":[
          {"id":"00000000-0000-0000-0000-000000000001","host":"alpha","source":" Daemon_Terminal ","tags":[],
           "kind":"terminal","pending":false,"age_secs":10,"idle_secs":5},
          {"id":"00000000-0000-0000-0000-000000000002","host":"alpha","source":"custom-bridge","tags":[],
           "kind":"agent","pending":false,"age_secs":9,"idle_secs":4}
        ],"limits":{"enabled":true,"default_source_max_sessions":5,"default_host_max_sessions":5,
        "default_tag_max_sessions":5,"source":{"daemon_terminal":{"max_sessions":2}},"host":{},"tag":{}}}
        """
        let report = try Daemon.decode(SessionOccupancy.self, from: Data(payload.utf8))
        let terminal = try #require(report.sessions.first)
        let count = try #require(report.counts.first { $0.id.hasSuffix(": daemon_terminal") })
        #expect(terminal.source == " Daemon_Terminal ")
        #expect(terminal.kind == "terminal")
        #expect(SessionOccupancyLabels.source(terminal.source) == L("SSH 交互终端"))
        #expect(count.title.hasSuffix(L("SSH 交互终端")))
        #expect(count.count == 1)
        #expect(count.limit == 2)
        #expect(report.sessions.last?.source == "custom-bridge")
        #expect(SessionOccupancyLabels.source("custom-bridge") == L("自定义来源"))
        #expect(SessionOccupancyLabels.source("native-file-browser") == L("文件浏览"))
    }
}
