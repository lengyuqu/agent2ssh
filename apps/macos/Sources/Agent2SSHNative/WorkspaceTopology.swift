import Foundation

extension Workspace {
    var topologyTerminalCounts: [String: Int] {
        Dictionary(grouping: tabs.live.filter { $0.sshHost != nil && $0.terminalId != nil }, by: \.host).mapValues(\.count)
    }

    var topologyDaemonFacts: TopologyDaemonFacts {
        let service = remoteServiceName
        return TopologyDaemonFacts(address: service == nil ? daemonAddress : remoteObservationAddress,
                                   version: daemonHealth?.version, pid: daemonHealth?.pid,
                                   lastOnlineAt: lastOnlineAt, service: service)
    }

    var remoteTopologyRoutes: [String: RemoteEditorRoutePayload] {
        guard remoteServiceName != nil, available, isPresentedService else { return [:] }
        return hosts.reduce(into: [:]) { routes, host in
            routes[host.name] = sharedHostRoute(host.name).map(RemoteEditorRoutePayload.init)
        }
    }

    func existingRemoteTopologyTerminal(for route: SharedHostRoute) -> TerminalSession? {
        let digest = FileDraftRecord.routeSHA256(route)
        return tabs.live.first { $0.matches(route.host) && $0.recoveryRouteDigest == digest }
    }

    func canOpenRemoteTopologyTerminal(_ alias: String) -> Bool {
        guard remoteServiceName != nil, available, isPresentedService, hostRevision != nil,
              remoteAllowsTerminal, let route = sharedHostRoute(alias) else { return false }
        return existingRemoteTopologyTerminal(for: route) != nil || hasSharedCapability("terminal.bound_route")
    }

    var topologyProxies: [HostProxy] {
        guard remoteServiceName != nil else { return proxies }
        guard available, isPresentedService else { return [] }
        let projected = hosts.flatMap { sharedHostRoute($0.name)?.proxies ?? [] }
        return TopologyModel.visibleProxies(projected: projected, managed: remoteManagementSupported ? proxies : [])
    }
}
