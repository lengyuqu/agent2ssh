import Foundation

enum HostSortOrder: String, CaseIterable, Codable, Identifiable {
    case defaultOrder = "default"
    case aliasAscending = "alias-ascending"
    case aliasDescending = "alias-descending"
    case addressAscending = "address-ascending"
    case addressDescending = "address-descending"
    case statusAscending = "status-ascending"
    case statusDescending = "status-descending"

    static let sidebarDefaultsKey = "hostSidebarSortOrder"
    static let remoteWorkflowDefaultsKey = "remoteWorkflowHostSortOrder"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .defaultOrder: L("默认顺序")
        case .aliasAscending: L("别名升序")
        case .aliasDescending: L("别名降序")
        case .addressAscending: L("地址升序")
        case .addressDescending: L("地址降序")
        case .statusAscending: L("连接状态升序")
        case .statusDescending: L("连接状态降序")
        }
    }

    var isStatus: Bool { self == .statusAscending || self == .statusDescending }

    private var descending: Bool {
        self == .aliasDescending || self == .addressDescending || self == .statusDescending
    }

    /// Input order is the existing view default. An absent connection snapshot
    /// leaves that order intact until there is a snapshot to sort by.
    func sorted(_ hosts: [Host], retainedHosts: Set<String>? = nil) -> [Host] {
        let rank = retainedHosts.map { retained in
            { (name: String) -> Int? in retained.contains(name) ? 1 : 0 }
        }
        return sorted(hosts, connectionRank: rank)
    }

    func sorted(_ hosts: [Host], connectionRanks: [String: Int]) -> [Host] {
        guard !connectionRanks.isEmpty else { return sorted(hosts) }
        return sorted(hosts, connectionRank: { connectionRanks[$0] })
    }

    private func sorted(_ hosts: [Host], connectionRank: ((String) -> Int?)?) -> [Host] {
        guard self != .defaultOrder, !isStatus || connectionRank != nil else { return hosts }
        return hosts.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch self {
            case .defaultOrder:
                primary = .orderedSame
            case .aliasAscending, .aliasDescending:
                primary = Self.compareAliases(lhs, rhs)
            case .addressAscending, .addressDescending:
                primary = lhs.address.localizedStandardCompare(rhs.address)
            case .statusAscending, .statusDescending:
                switch (connectionRank?(lhs.name), connectionRank?(rhs.name)) {
                case let (lhsRank?, rhsRank?):
                    primary = lhsRank == rhsRank ? .orderedSame
                        : (lhsRank < rhsRank ? .orderedAscending : .orderedDescending)
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): primary = .orderedSame
                }
            }
            // Equal address/status values keep the same alias order in either
            // direction and across refreshes that change the incoming order.
            if primary == .orderedSame {
                return Self.compareAliases(lhs, rhs) == .orderedAscending
            }
            return primary == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    private static func compareAliases(_ lhs: Host, _ rhs: Host) -> ComparisonResult {
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        return comparison == .orderedSame ? lhs.name.compare(rhs.name, options: .literal) : comparison
    }
}
