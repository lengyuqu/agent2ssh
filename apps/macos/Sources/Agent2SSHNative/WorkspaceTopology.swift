import Foundation

extension Workspace {
    var topologyTerminalCounts: [String: Int] {
        Dictionary(grouping: tabs.live.filter { $0.terminalId != nil }, by: \.host).mapValues(\.count)
    }

    var topologyDaemonFacts: TopologyDaemonFacts {
        TopologyDaemonFacts(address: daemonAddress, version: daemonHealth?.version,
                            pid: daemonHealth?.pid, lastOnlineAt: lastOnlineAt)
    }
}
