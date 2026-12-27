import Foundation

/// The rules displayed by the tunnel page. The owning host is part of the
/// rule, so a shared destination or a jump alias never puts it in another host's filter.
struct TunnelListScope {
    let hosts: [String]
    let host: String?
    let liftedForTopology: Bool
    let visible: [Tunnel]

    init(sorted: [Tunnel], host: String?, revealing relatedIDs: Set<UUID> = []) {
        let hosts = Set(sorted.map(\.rule.host)).sorted(by: Self.hostPrecedes)
        self.hosts = hosts
        let filteredHost = host.flatMap { hosts.contains($0) ? $0 : nil }
        liftedForTopology = filteredHost.map { alias in
            sorted.contains { relatedIDs.contains($0.id) && $0.rule.host != alias }
        } ?? false
        self.host = liftedForTopology ? nil : filteredHost
        visible = if let host = self.host { sorted.filter { $0.rule.host == host } } else { sorted }
    }

    static func hostPrecedes(_ left: String, _ right: String) -> Bool {
        let order = left.localizedStandardCompare(right)
        return order == .orderedSame ? left < right : order == .orderedAscending
    }

    var visibleIDs: Set<UUID> { Set(visible.map(\.id)) }
    var hasStats: Bool { visible.contains { $0.stats != nil } }
    var listeningCount: Int { visible.filter { $0.listeningPort != nil }.count }
    var totalConnections: Int { visible.compactMap(\.connections).reduce(0, +) }
    var totalBytes: Int64 {
        visible.reduce(into: 0) { $0 += ($1.bytesTx ?? 0) + ($1.bytesRx ?? 0) }
    }

    /// The entire selection must still be visible. Never reinterpret a stale
    /// batch as permission to silently run against a smaller selection.
    func selectedRules(_ ids: Set<UUID>) -> [ForwardRule]? {
        guard !ids.isEmpty, ids.isSubset(of: visibleIDs) else { return nil }
        return visible.filter { ids.contains($0.id) }.map(\.rule)
    }
}

enum TunnelControlAction: String {
    case start, stop, restart, probe

    var title: String {
        switch self {
        case .start: L("启动所选")
        case .stop: L("停止所选")
        case .restart: L("重启所选")
        case .probe: L("检测目标")
        }
    }
}

/// The exact rule definitions and service in the batch confirmation. Statistics
/// can change their display order while the confirmation is open.
struct TunnelControlSelection {
    let action: TunnelControlAction
    let rules: [ForwardRule]
    let instance: UUID
    let revision: UUID

    var ids: [UUID] { rules.map(\.id) }

    func matches(_ scope: TunnelListScope, instance: UUID, revision: UUID?) -> Bool {
        guard self.instance == instance, self.revision == revision,
              let current = scope.selectedRules(Set(ids)) else { return false }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        return rules.allSatisfy { byID[$0.id] == $0 }
    }
}
