import Foundation

enum RemoteManagementDestination: Equatable {
    case hosts, importSSH, groups, proxies, proxy(HostProxy), keys, environments, containers
    case settings(RemoteServiceSettingsSection)
    case review, audit

    init?(module: NavigationModule) {
        switch module {
        case .proxies: self = .proxies
        case .keys: self = .keys
        case .recordings: self = .settings(.recordings)
        case .sync: self = .settings(.webdav)
        case .config: self = .settings(.snapshots)
        case .containers: self = .containers
        default: return nil
        }
    }

    @MainActor
    func isAvailable(in workspace: Workspace) -> Bool {
        guard workspace.remoteServiceName != nil, workspace.isPresentedService,
              workspace.available, workspace.hostRevision != nil, workspace.remoteManagementSupported
        else { return false }
        switch self {
        case .hosts: return true
        case .importSSH: return workspace.canImportHosts
        case .groups: return workspace.canWriteGroups
        case .proxies, .proxy: return workspace.canWriteProxies
        case .keys: return workspace.canEditCredentials && workspace.canManageKeys
        case .environments: return workspace.remoteServiceManagementSupported
        case .containers:
            return workspace.remoteServiceManagementSupported && workspace.supportsShared("containers.discover")
        case .settings(let section):
            return section.isAvailable(in: workspace)
        case .review: return workspace.approvalPolicyTarget != nil
        case .audit: return workspace.remoteOperationsSupported && workspace.canMaintainAudit
        }
    }

    /// Names can be shared and IDs can be reused after a delete. Locate only
    /// the exact record in an unambiguous inventory.
    static func matchingProxy(_ target: HostProxy, in proxies: [HostProxy]) -> HostProxy? {
        let candidates = proxies.filter { $0.id == target.id }
        guard candidates.count == 1, candidates.first == target else { return nil }
        return candidates.first
    }
}

struct RemoteManagementLocation: Identifiable, Equatable {
    let id = UUID()
    let scope: RemotePaletteScope
    let destination: RemoteManagementDestination

    @MainActor
    init(_ destination: RemoteManagementDestination, workspace: Workspace) {
        self.scope = RemotePaletteScope(workspace)
        self.destination = destination
    }

    @MainActor
    func matches(_ workspace: Workspace) -> Bool {
        scope.matches(workspace) && destination.isAvailable(in: workspace)
    }
}

struct RegisteredResidentOneShot: Equatable {
    let scope: RemotePaletteScope
    let selectedID: String?
    let target: SingleTarget?

    @MainActor
    init(_ workspace: Workspace) {
        scope = RemotePaletteScope(workspace)
        selectedID = workspace.sessions.selectedResidentId
        target = Self.resolve(selectedID, sessions: workspace.sessions.resident)
    }

    static func resolve(_ selectedID: String?, sessions: [ResidentSessionSummary]) -> SingleTarget? {
        guard let selectedID else { return .local }
        guard let shell = sessions.first(where: { $0.id == selectedID }) else { return nil }
        if shell.host == "local" { return .local }
        guard shell.host.hasPrefix("local:") else { return nil }
        return .namedEnvironment(shell.host)
    }

    @MainActor
    func matches(_ workspace: Workspace) -> Bool {
        guard let target, scope.matches(workspace), workspace.available, workspace.remoteOperationsSupported,
              workspace.supportsShared("remote.workflow.advanced"), self == Self(workspace) else { return false }
        if case .namedEnvironment(let id) = target, workspace.localEnvironmentsLoaded {
            return workspace.localEnvironments.isUsable(id: id)
        }
        return true
    }
}
