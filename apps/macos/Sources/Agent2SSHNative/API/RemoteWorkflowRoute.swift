import Foundation

struct RemoteWorkflowSelection: Encodable, Sendable {
    let alias: String
    let registry: String
}

struct RemoteWorkflowBinding: Decodable, Sendable {
    var health: Health
    let hosts: [Host]
    let routes: [RemoteWorkflowInventory.Route]
    let terminal: Bool
    let files: Bool
    var management: Bool? = nil
    var privateManagement: Bool? = nil
    var serviceManagement: Bool? = nil
    var serviceSettings: Bool? = nil
    var webdavDatasetV2: Bool? = nil
    var trustedServiceManagement: Bool? = nil
    var nonFile: Bool? = nil
    var advanced: Bool? = nil
    var containerTerminal: Bool? = nil
    var managedExchangeTree: Bool? = nil
    var managedBatchPreview: Bool? = nil
    var terminalBoundRoute: Bool? = nil
    var fileExtensions: [String]? = nil
    var approvalRecoveryOrigin: String? = nil
}

struct RemoteWorkflowInventory: Decodable, Sendable {
    struct Route: Decodable, Sendable {
        let host: String
        let profiles: [Host]
        let proxies: [HostProxy]
    }

    let hosts: [Host]
    let routes: [Route]
    var management: Bool? = nil
    var privateManagement: Bool? = nil
    var serviceManagement: Bool? = nil
    var serviceSettings: Bool? = nil
    var webdavDatasetV2: Bool? = nil
    var trustedServiceManagement: Bool? = nil
    var nonFile: Bool? = nil
    var advanced: Bool? = nil

    func hostRoutes() throws -> [String: SharedHostRoute] {
        guard Set(hosts.map(\.name)).count == hosts.count else {
            throw DaemonError(message: L("远程服务主机别名重复。请在该服务核对主机配置。"))
        }
        var result: [String: SharedHostRoute] = [:]
        for entry in routes {
            guard let profile = hosts.first(where: { $0.name == entry.host }),
                  let route = SharedHostRoute(alias: entry.host, hosts: entry.profiles, proxies: entry.proxies),
                  !profile.changesConnection(from: route.host), result[entry.host] == nil else { continue }
            result[entry.host] = route
        }
        return result
    }
}

struct RemoteWorkflowRoute: Sendable {
    let alias: String
    let registry: String
    let instance: UUID

    var prefix: String {
        "/remote-workflow/\(DaemonSettings.pathSegment(alias))/\(registry)/\(instance.uuidString)"
    }
}
