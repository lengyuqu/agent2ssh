import Foundation

struct HealthCollectionOptions: Sendable {
    struct Target: Identifiable, Sendable {
        let route: SharedHostRoute
        var id: String { route.host.name }
    }

    let service: ServiceMonitorService
    let binding: ServiceMonitorBinding
    let registry: String?
    let targets: [Target]

    func plan(hosts: Set<String>, timeout: Int) throws -> HealthCollectionPlan {
        let selected = targets.filter { hosts.contains($0.id) }
        guard !selected.isEmpty, selected.count == hosts.count, (1...120).contains(timeout) else {
            throw HealthCollectionIssue.invalidSelection
        }
        return HealthCollectionPlan(options: self, targets: selected, timeout: timeout)
    }
}

struct HealthCollectionPlan: Sendable {
    let options: HealthCollectionOptions
    let targets: [HealthCollectionOptions.Target]
    let timeout: Int
}

enum HealthCollectionIssue: Error, Sendable {
    case invalidSelection, unavailable, unsupported, refused, changed, invalidResponse, unknown

    init(_ error: any Error) {
        if let issue = error as? Self { self = issue; return }
        if let error = error as? DaemonError, error.kind == .resultUnknown { self = .unknown; return }
        switch ServiceMonitorIssue(error) {
        case .offline: self = .unavailable
        case .unsupported: self = .unsupported
        case .refused: self = .refused
        case .changed: self = .changed
        case .invalidResponse: self = .invalidResponse
        }
    }

    var label: String {
        switch self {
        case .invalidSelection: L("请选择至少一台主机，并输入 1 到 120 秒。")
        case .unavailable: L("健康采集服务不可用。")
        case .unsupported: L("当前服务版本不支持绑定目标的 SSH 健康采集。")
        case .refused: L("远程 SSH 健康采集需要完整的登记和服务权限。")
        case .changed: L("服务、登记或 SSH 路由已变化。请重新选择并确认。")
        case .invalidResponse: L("服务返回了无法识别的采集结果。")
        case .unknown: L("无法确认采集结果。请刷新已保存的健康快照。")
        }
    }
}

extension ServiceMonitorAPI {
    static let healthCollectionCapability = "health.collect.bound_routes"

    private struct HealthAccess: Decodable, Sendable {
        let routes: [RemoteWorkflowInventory.Route]
        let nonFile: Bool?
    }

    private struct HealthRequest: Encodable, Sendable {
        let hosts: [String]
        let timeoutSecs: Int
        let expectedInstance: UUID
        let expectedRoutes: [RemoteEditorRoutePayload]
    }

    static func collectionOptions(_ service: ServiceMonitorService, local: ServiceMonitorBinding,
                                  registry: String?) async throws -> HealthCollectionOptions {
        guard local.health.supports(healthCollectionCapability) else { throw HealthCollectionIssue.unsupported }
        let binding: ServiceMonitorBinding
        let routes: [RemoteWorkflowInventory.Route]
        switch service {
        case .local:
            binding = local
            try await requireCollectionBinding(binding)
            let access = try await local.daemon.get(HealthAccess.self, "/remote-workflow/access",
                                                    revision: local.revision, timeout: 8)
            guard access.nonFile == true else { throw HealthCollectionIssue.refused }
            routes = access.routes
        case .remote(let alias):
            guard let registry else { throw HealthCollectionIssue.changed }
            let (daemon, remote) = try await local.daemon.bindRemoteWorkflow(alias: alias, registry: registry,
                                                                             revision: local.revision)
            guard remote.health.supports(healthCollectionCapability) else { throw HealthCollectionIssue.unsupported }
            guard remote.nonFile == true else { throw HealthCollectionIssue.refused }
            guard let revision = remote.health.revision else { throw HealthCollectionIssue.changed }
            binding = ServiceMonitorBinding(daemon: daemon, health: remote.health, revision: revision,
                                            localRevision: local.revision)
            routes = remote.routes
        }
        let targets = routes.compactMap { entry in
            SharedHostRoute(alias: entry.host, hosts: entry.profiles, proxies: entry.proxies)
                .map(HealthCollectionOptions.Target.init)
        }.sorted { $0.id < $1.id }
        guard Set(targets.map(\.id)).count == targets.count else { throw HealthCollectionIssue.invalidResponse }
        return HealthCollectionOptions(service: service, binding: binding, registry: registry, targets: targets)
    }

    static func collect(_ plan: HealthCollectionPlan) async throws -> ServiceMonitorSnapshot {
        let checked = try plan.options.plan(hosts: Set(plan.targets.map(\.id)), timeout: plan.timeout)
        let binding = checked.options.binding
        guard let instance = binding.health.instanceId.flatMap(UUID.init(uuidString:)) else {
            throw HealthCollectionIssue.changed
        }
        try await requireCollectionBinding(binding)
        let hosts = checked.targets.map(\.id)
        let body = HealthRequest(hosts: hosts, timeoutSecs: checked.timeout, expectedInstance: instance,
                                 expectedRoutes: checked.targets.map { RemoteEditorRoutePayload(route: $0.route) })
        let snapshot = try await binding.daemon.post(ServiceMonitorSnapshot.self, "/health-snapshot", body: body,
                                                      revision: binding.revision, timeout: TimeInterval(checked.timeout + 25))
        guard snapshot.date != nil, let results = snapshot.hosts, results.count == hosts.count,
              Set(results.map(\.host)) == Set(hosts) else { throw HealthCollectionIssue.invalidResponse }
        return snapshot
    }

    private static func requireCollectionBinding(_ binding: ServiceMonitorBinding) async throws {
        guard binding.health.supports(healthCollectionCapability) else { throw HealthCollectionIssue.unsupported }
        let process = try await binding.daemon.get(ServiceMonitorProcess.self, "/health",
                                                   revision: binding.revision, timeout: 8)
        guard process.matches(binding.health) else { throw HealthCollectionIssue.changed }
    }
}
