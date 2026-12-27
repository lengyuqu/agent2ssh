import Foundation

/// The service and public SSH routes associated with one explicit Ping request.
struct PingInspection {
    struct Service: Equatable {
        let instance: UUID
        let revision: UUID?
        let remoteName: String?

        @MainActor init(_ workspace: Workspace) {
            instance = workspace.instanceToken
            revision = workspace.hostRevision
            remoteName = workspace.remoteServiceName
        }
    }

    let id = UUID()
    let service: Service?
    let routes: [String: SharedHostRoute]
    let routesBound: Bool
    private(set) var invalidated: Set<String> = []

    @MainActor init(workspace: Workspace?, routes: [String: SharedHostRoute], routesBound: Bool) {
        self.service = workspace.map { Service($0) }
        self.routes = routes
        self.routesBound = routesBound
    }

    @MainActor func hasCurrentRoute(_ host: String, in workspace: Workspace) -> Bool {
        guard !invalidated.contains(host),
              let route = routes[host],
              let current = workspace.sharedHostRoute(host),
              workspace.hosts.contains(where: { $0.name == host }) else { return false }
        return current.profiles == route.profiles && current.proxies == route.proxies
    }

    @MainActor mutating func invalidateChangedRoutes(in workspace: Workspace) {
        for host in routes.keys where !hasCurrentRoute(host, in: workspace) {
            invalidated.insert(host)
        }
    }
}
