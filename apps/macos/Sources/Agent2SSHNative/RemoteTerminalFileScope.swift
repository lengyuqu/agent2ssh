import Foundation

/// A terminal selection belongs to one presentation of one registered service.
struct RemoteTerminalFileScope {
    let service: String
    let instance: UUID
    let revision: UUID
    let route: SharedHostRoute
    private let daemonInstance: String?

    @MainActor
    init?(workspace: Workspace, route: SharedHostRoute, revision: UUID) {
        guard let service = workspace.remoteServiceName else { return nil }
        self.service = service
        self.instance = workspace.instanceToken
        self.revision = revision
        self.route = route
        self.daemonInstance = workspace.daemonHealth?.instanceId
        guard isCurrent(in: workspace), workspace.isPresentedService else { return nil }
    }

    @MainActor
    func isCurrent(in workspace: Workspace) -> Bool {
        workspace.available && workspace.remoteServiceName == service &&
            workspace.instanceToken == instance && workspace.hostRevision == revision &&
            workspace.daemonHealth?.instanceId == daemonInstance &&
            workspace.hosts.contains { $0.name == route.host.name } &&
            workspace.sharedHostRoute(route.host.name).map(RemoteEditorRoutePayload.init) ==
                RemoteEditorRoutePayload(route: route)
    }
}

struct OrderedSFTPSelection {
    let scope: RemoteTerminalFileScope
    let paths: [String]

    init?(scope: RemoteTerminalFileScope, directory: String, entries: [FileEntry]) {
        guard let paths = Self.orderedPaths(directory: directory, entries: entries) else { return nil }
        self.scope = scope
        self.paths = paths
    }

    static func orderedPaths(directory: String, entries: [FileEntry]) -> [String]? {
        guard directory.hasPrefix("/"), !directory.utf8.contains(0),
              (1...OrderedSFTPRequest.itemLimit).contains(entries.count),
              entries.allSatisfy({ FilePath.validName($0.name) }),
              Set(entries.map(\.id)).count == entries.count else { return nil }
        return entries.map { FilePath.join(directory, $0.name) }
    }

    var drafts: [OrderedSFTPDraft] { paths.map { OrderedSFTPDraft(action: .stat, path: $0) } }
}
