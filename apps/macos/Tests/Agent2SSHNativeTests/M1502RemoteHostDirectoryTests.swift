import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1502RemoteHostDirectoryTests {
    private let production = HostGroup(id: "prod", name: "Production Rack", color: "red", sortOrder: 0)
    private let lab = HostGroup(id: "lab", name: "Lab Rack", color: "blue", sortOrder: 1)

    @Test func multiWordSearchCombinesWithAllFourFacets() {
        let api = Host(name: "api", host: "192.0.2.10", tags: ["blue", "shared"], group: "prod",
                       env: "Prod", role: "Web", owner: "Alice")
        let build = Host(name: "build", host: "192.0.2.20", tags: ["Blue"], group: "prod",
                         env: "QA", role: " ", owner: "Alice")
        let rogue = Host(name: "rogue", host: "192.0.2.30", tags: ["red"], group: "prod",
                         env: "Prod", role: "Web", owner: "Alice")
        let other = Host(name: "other", host: "192.0.2.40", tags: ["blue"], group: "lab",
                         env: "Prod", role: "Web", owner: "Alice")
        let hosts = [api, build, rogue, other]
        var state = RemoteHostDirectoryState()
        state.query = "production   192.0.2."
        state.filter.toggle(.env, value: "prod")
        state.filter.toggle(.env, value: "qa")
        state.filter.toggle(.role, value: "web")
        state.filter.toggleUnset(.role)
        state.filter.toggle(.owner, value: "alice")
        state.filter.toggle(.tags, value: "blue")
        #expect(HostAttributeCatalog(hosts: hosts).options(for: .role).hasUnset)

        func names() -> [String] {
            state.directory(hosts: hosts, groups: [production, lab], sort: .defaultOrder,
                            connectionState: .unknown).matches.map(\.name)
        }

        #expect(names() == ["api", "build"])
        state.query = "api 192.0.2.10"
        #expect(names() == ["api"])
        state.query = "api 192.0.2.20"
        #expect(names().isEmpty)
        state.clear()
        #expect(names() == ["api", "build", "rogue", "other"])
        #expect(!state.isFiltering)
    }

    @Test func connectionSortOrdersPeersAndKeepsUnknownAtTheEnd() {
        let hosts = [
            Host(name: "alpha", host: "192.0.2.10", group: "prod"),
            Host(name: "zeta", host: "192.0.2.20", group: "prod"),
            Host(name: "beta", host: "192.0.2.30", group: "prod"),
            Host(name: "gamma", host: "192.0.2.40", group: "lab"),
            Host(name: "legacy", host: "192.0.2.50", group: "old-group"),
        ]
        let state = RemoteHostDirectoryState()
        let loaded = RemoteConnectionSnapshot.State.loaded([
            "zeta": .retained, "beta": .unretained, "gamma": .retained,
        ])
        let descending = state.directory(hosts: hosts, groups: [production, lab], sort: .statusDescending,
                                         connectionState: loaded)
        #expect(descending.sections.map(\.id) == ["prod", "lab", "old-group"])
        #expect(descending.sections.map(\.title) == ["Production Rack", "Lab Rack", "old-group"])
        #expect(descending.matches.map(\.name) == ["zeta", "beta", "alpha", "gamma", "legacy"])
        let ascending = state.directory(hosts: hosts, groups: [production, lab], sort: .statusAscending,
                                        connectionState: loaded)
        #expect(ascending.matches.map(\.name) == ["beta", "zeta", "alpha", "gamma", "legacy"])
        let unknown = state.directory(hosts: hosts, groups: [production, lab], sort: .statusDescending,
                                      connectionState: .permissionRequired)
        #expect(unknown.matches.map(\.name) == hosts.map(\.name))
    }

    @Test func referencedHostIsRevealedWithoutChangingTheFoldPreferenceOrTabs() throws {
        let first = Host(name: "alpha", host: "192.0.2.10", group: "lab", env: "QA")
        let target = Host(name: "beta", host: "192.0.2.20", group: "prod", env: "Prod")
        let workspace = Workspace()
        workspace.seedForTest(hosts: [first, target])
        workspace.selected = first.name
        var preferences = RemoteHostDirectoryPreferences()
        preferences.foldedGroups = ["prod"]
        var state = RemoteHostDirectoryState()
        #expect(!state.isExpanded("prod", preferences: preferences))
        state.query = "alpha"
        state.filter.toggle(.env, value: "QA")
        let filtered = state.directory(hosts: workspace.hosts, groups: [production, lab], sort: .defaultOrder,
                                       connectionState: .unknown)
        #expect(filtered.matches.map(\.name) == [first.name])

        #expect(workspace.navigateToInspectedHost(target.name, openTerminal: false))
        let request = try #require(workspace.hostReveal)
        let scroll = try #require(RemoteHostScrollTarget(request, in: workspace))
        state.reveal(scroll.host, in: filtered, foldedGroups: preferences.foldedGroups)

        #expect(scroll.matches(workspace))
        #expect(state.isExpanded("prod", preferences: preferences))
        #expect(preferences.foldedGroups == ["prod"])
        #expect(!state.isFiltering)
        #expect(workspace.selected == target.name)
        #expect(workspace.tabs.sessions.isEmpty)
        state.toggle("prod", preferences: &preferences)
        #expect(!state.isExpanded("prod", preferences: preferences))
        #expect(preferences.foldedGroups == ["prod"])
    }

    @Test func delayedScrollRejectsAnotherWorkspaceAndChangesToTheTarget() throws {
        let host = Host(name: "target", host: "192.0.2.10", jumpHost: "jump")
        let jump = Host(name: "jump", host: "192.0.2.20")
        let workspace = Workspace()
        let other = Workspace()
        workspace.seedForTest(hosts: [host, jump])
        other.seedForTest(hosts: [host, jump])
        #expect(workspace.navigateToInspectedHost(host.name, openTerminal: false))
        let request = try #require(workspace.hostReveal)
        let scroll = try #require(RemoteHostScrollTarget(request, in: workspace))
        #expect(other.navigateToInspectedHost(host.name, openTerminal: false))
        #expect(!scroll.matches(other))
        #expect(scroll.matches(workspace))

        workspace.hosts = [host, Host(name: jump.name, host: "192.0.2.30")]
        #expect(!scroll.matches(workspace))
        workspace.hosts = [jump]
        #expect(!scroll.matches(workspace))
        #expect(RemoteHostScrollTarget(request, in: workspace) == nil)
    }

    @Test func servicePreferencesDoNotOverwriteLocalOrAnotherRegistration() throws {
        let suite = "M1502RemoteHostDirectoryTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = HostDisplayPreferences(owner: true)
        #expect(local.save(to: defaults))
        defaults.set(HostSortOrder.addressDescending.rawValue, forKey: HostSortOrder.sidebarDefaultsKey)
        var first = RemoteHostDirectoryPreferences()
        first.sort = .statusDescending
        first.foldedGroups = ["prod"]
        first.display.set(.tags, true)
        let firstKey = RemoteHostDirectoryPreferences.defaultsKey(service: "peer-a")
        let secondKey = RemoteHostDirectoryPreferences.defaultsKey(service: "peer-b")
        defaults.set(try #require(first.encode()), forKey: firstKey)

        #expect(RemoteHostDirectoryPreferences(data: defaults.data(forKey: firstKey) ?? Data()) == first)
        #expect(RemoteHostDirectoryPreferences(data: defaults.data(forKey: secondKey) ?? Data()) == .init())
        #expect(HostDisplayPreferences.load(from: defaults) == local)
        #expect(defaults.string(forKey: HostSortOrder.sidebarDefaultsKey) == HostSortOrder.addressDescending.rawValue)
    }
}
