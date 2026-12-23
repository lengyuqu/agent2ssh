import Foundation

/// Alias-based work is dispatched through the host configuration, while a
/// terminal file attachment belongs to an already-open transport. Freeze the
/// route the user saw before offering a background operation from that pane.
struct SharedHostRoute: Sendable {
    let profiles: [Host]
    let proxies: [HostProxy]

    var host: Host { profiles[0] }

    init?(alias: String, hosts: [Host], proxies: [HostProxy]) {
        var route: [Host] = []
        var proxyProfiles: [HostProxy] = []
        var next: String? = alias
        var seen = Set<String>()
        while let name = next {
            guard seen.insert(name).inserted,
                  let profile = hosts.first(where: { $0.name == name }) else { return nil }
            route.append(profile)
            if let proxyId = profile.proxyId {
                guard let proxy = proxies.first(where: { $0.id == proxyId }) else { return nil }
                proxyProfiles.append(proxy)
            }
            next = profile.jumpHost
        }
        guard !route.isEmpty else { return nil }
        self.profiles = route
        self.proxies = proxyProfiles
    }

    func matches(hosts: [Host], proxies: [HostProxy]) -> Bool {
        guard let current = SharedHostRoute(alias: host.name, hosts: hosts, proxies: proxies),
              current.profiles.count == profiles.count, current.proxies == self.proxies else { return false }
        return zip(current.profiles, profiles).allSatisfy { !$0.changesConnection(from: $1) }
    }
}
