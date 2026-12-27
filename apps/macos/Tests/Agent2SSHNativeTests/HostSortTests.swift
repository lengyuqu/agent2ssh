import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite struct HostSortTests {
    private let db10 = Host(name: "db10", host: "192.0.2.2", user: "alice", port: 2200, group: "prod", env: "live")
    private let db2 = Host(name: "db2", host: "192.0.2.10", user: "alice", port: 2200, group: "prod", env: "live")
    private let db1 = Host(name: "db1", host: "192.0.2.2", user: "alice", port: 2200, group: "prod", env: "test")
    private let cache = Host(name: "cache", host: "192.0.2.1", group: "prod", env: "live")
    private let lab = Host(name: "lab-db", host: "192.0.2.3", group: "lab", env: "live")
    private let groups = [
        HostGroup(id: "prod", name: "Production", color: "", sortOrder: 0),
        HostGroup(id: "lab", name: "Lab", color: "", sortOrder: 1)
    ]

    @Test func aliasesAndDefaultsKeepGroupOrder() {
        let hosts = [lab, db10, db1, db2]
        func directory(_ order: HostSortOrder) -> HostDirectory {
            HostDirectory(hosts: hosts, groups: groups, query: "", sortOrder: order)
        }

        let ascending = directory(.aliasAscending)
        #expect(ascending.sections.map(\.id) == ["prod", "lab"])
        #expect(ascending.matches.map(\.name) == ["db1", "db2", "db10", "lab-db"])
        #expect(directory(.aliasDescending).matches.map(\.name) == ["db10", "db2", "db1", "lab-db"])
        #expect(directory(.defaultOrder).matches.map(\.name) == ["db10", "db1", "db2", "lab-db"])
    }

    @Test func equalAddressesUseAscendingAliasesAcrossDirectionsAndRefreshes() {
        let hosts = [db10, db1, db2]
        #expect(HostSortOrder.addressAscending.sorted(hosts).map(\.name) == ["db1", "db10", "db2"])
        #expect(HostSortOrder.addressDescending.sorted(hosts).map(\.name) == ["db2", "db1", "db10"])
        #expect(HostSortOrder.addressDescending.sorted(hosts.reversed()).map(\.name) == ["db2", "db1", "db10"])
    }

    @Test func retainedStatusReordersWithSnapshotAndIgnoresUnknownState() {
        let hosts = [db10, db2, db1]
        let before = HostDirectory(hosts: hosts, groups: groups, query: "", sortOrder: .statusAscending,
                                   retainedHosts: ["db1", "retained-alias-outside-this-list"])
        let after = HostDirectory(hosts: hosts, groups: groups, query: "", sortOrder: .statusAscending,
                                  retainedHosts: ["db10", "db2"])
        #expect(before.matches.map(\.name) == ["db2", "db10", "db1"])
        #expect(after.matches.map(\.name) == ["db1", "db2", "db10"])
        #expect(before.target("db1") == db1)
        #expect(after.target("db1") == db1)
        #expect(HostSortOrder.statusDescending.sorted(hosts, retainedHosts: ["db10", "db2"]).map(\.name)
                == ["db2", "db10", "db1"])
        #expect(HostSortOrder.statusAscending.sorted(hosts) == hosts)
        #expect(HostSortOrder.statusAscending.sorted(hosts, retainedHosts: []).map(\.name) == ["db1", "db2", "db10"])
    }

    @Test func filteringNavigationAndBatchUseSortedAliases() {
        let hosts = [lab, db10, cache, db1, db2]
        var filter = HostAttributeFilter()
        filter.toggle(.env, value: "live")
        let directory = HostDirectory(hosts: hosts, groups: groups, query: "Production db",
                                      attributeFilter: filter, sortOrder: .aliasDescending)
        #expect(directory.matches.map(\.name) == ["db10", "db2"])
        #expect(directory.move("db10", by: 1) == "db2")
        #expect(directory.move("db2", by: -1) == "db10")
        #expect(directory.target("db2") == db2)
        #expect(HostDirectory.range(from: "db1", through: "db2", in: directory.matches) == nil)

        // A tick survives a sort change, then Shift extends in the new visual order.
        let unfiltered = HostDirectory(hosts: hosts, groups: groups, query: "", sortOrder: .aliasAscending)
        var selected: Set<String> = ["db10"]
        let section = unfiltered.sections[0].hosts
        let range = HostDirectory.range(from: "db10", through: "db1", in: section)
        #expect(range == ["db1", "db2", "db10"])
        selected.formUnion(range ?? [])
        let plan = HostBatchPlanner.plan(selected: selected, hosts: hosts, visible: Set(section.map(\.name)),
                                      retained: [], connecting: [], canWrite: true)
        #expect(Set(plan.targets.map(\.host.name)) == ["db1", "db2", "db10"])
    }

    @MainActor @Test func sortPreferencesPersistAndRestoreIndependently() throws {
        let suite = "HostSortTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        func sidebar() -> AppStorage<HostSortOrder> {
            AppStorage(wrappedValue: .defaultOrder, HostSortOrder.sidebarDefaultsKey, store: defaults)
        }
        func remote() -> AppStorage<HostSortOrder> {
            AppStorage(wrappedValue: .defaultOrder, HostSortOrder.remoteWorkflowDefaultsKey, store: defaults)
        }

        #expect(sidebar().wrappedValue == .defaultOrder)
        #expect(remote().wrappedValue == .defaultOrder)
        sidebar().wrappedValue = .statusDescending
        remote().wrappedValue = .addressAscending
        #expect(sidebar().wrappedValue == .statusDescending)
        #expect(remote().wrappedValue == .addressAscending)
        sidebar().wrappedValue = .defaultOrder
        #expect(sidebar().wrappedValue == .defaultOrder)
        #expect(remote().wrappedValue == .addressAscending)
        defaults.set("future-order", forKey: HostSortOrder.remoteWorkflowDefaultsKey)
        #expect(remote().wrappedValue == .defaultOrder)
    }
}
