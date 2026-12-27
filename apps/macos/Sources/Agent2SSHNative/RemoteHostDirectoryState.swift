import Foundation

struct RemoteHostDirectoryPreferences: Codable, Equatable {
    var sort = HostSortOrder.defaultOrder
    var display = HostDisplayPreferences.none
    var foldedGroups = Set<String>()

    static func defaultsKey(service: String) -> String {
        "remoteWorkflowHostDirectory.\(service)"
    }

    init() {}

    init(data: Data) {
        self = (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func encode() -> Data? { try? JSONEncoder().encode(self) }
}

struct RemoteHostDirectoryState {
    var query = ""
    var filter = HostAttributeFilter()
    private(set) var revealedGroup: String?

    var isFiltering: Bool { HostDirectory.isFiltering(query: query, attributeFilter: filter) }

    func directory(hosts: [Host], groups: [HostGroup], sort: HostSortOrder,
                   connectionState: RemoteConnectionSnapshot.State) -> HostDirectory {
        HostDirectory(hosts: hosts, groups: groups, query: query, attributeFilter: filter,
                      sortOrder: sort, connectionRanks: connectionState.statuses.mapValues(\.rank))
    }

    func isExpanded(_ group: String, preferences: RemoteHostDirectoryPreferences) -> Bool {
        revealedGroup == group || HostDirectory.isSectionExpanded(
            sectionId: group, query: query, attributeFilter: filter, foldedGroups: preferences.foldedGroups
        )
    }

    mutating func clear() {
        query = ""
        filter.clearAll()
    }

    mutating func reveal(_ host: Host, in directory: HostDirectory, foldedGroups: Set<String>) {
        if !directory.matches.contains(where: { $0.name == host.name }) { clear() }
        let group = host.group ?? "default"
        revealedGroup = foldedGroups.contains(group) ? group : nil
    }

    mutating func toggle(_ group: String, preferences: inout RemoteHostDirectoryPreferences) {
        guard !isFiltering else { return }
        if revealedGroup == group { revealedGroup = nil }
        else if preferences.foldedGroups.remove(group) == nil { preferences.foldedGroups.insert(group) }
    }
}

struct RemoteHostScrollTarget {
    let request: Workspace.HostReveal
    let host: Host
    private let instance: UUID
    private let revision: UUID?
    private let route: RemoteEditorRoutePayload?

    @MainActor init?(_ request: Workspace.HostReveal, in workspace: Workspace) {
        guard workspace.isPresentedService, workspace.hostReveal == request, workspace.selected == request.alias,
              let host = workspace.hosts.first(where: { $0.name == request.alias }) else { return nil }
        self.request = request
        self.host = host
        instance = workspace.instanceToken
        revision = workspace.hostRevision
        route = workspace.sharedHostRoute(request.alias).map(RemoteEditorRoutePayload.init)
    }

    @MainActor func matches(_ workspace: Workspace) -> Bool {
        guard workspace.isPresentedService, workspace.hostReveal == request, workspace.selected == request.alias,
              workspace.instanceToken == instance, workspace.hostRevision == revision,
              let current = workspace.hosts.first(where: { $0.name == request.alias }),
              !current.changesConnection(from: host) else { return false }
        return workspace.sharedHostRoute(request.alias).map(RemoteEditorRoutePayload.init) == route
    }
}
