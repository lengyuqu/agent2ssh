import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1303ProxyHostReferencesTests {
    @Test func sameDisplayNameKeepsReferencesSeparateByID() {
        let first = proxy("first")
        let second = proxy("second")
        let hosts = [
            host("host10", proxyID: first.id), host("host2", proxyID: first.id),
            host("host1", proxyID: first.id), host("host5", proxyID: first.id),
            host("host3", proxyID: first.id), host("host4", proxyID: first.id),
            host("host2", proxyID: first.id), host("other", proxyID: second.id),
            host("direct"),
        ]

        #expect(first.name == second.name)
        #expect(HostReferenceList.ordered(ConnectionSettingsView.proxyHostAliases(first.id, in: hosts))
                == ["host1", "host2", "host3", "host4", "host5", "host10"])
        #expect(ConnectionSettingsView.proxyHostAliases(second.id, in: hosts) == ["other"])
        #expect(ConnectionSettingsView.proxyHostAliases("unused", in: hosts).isEmpty)
    }

    @Test func reassignedOrRemovedHostInvalidatesItsPreviousReference() {
        let workspace = Workspace()
        let first = proxy("first")
        let second = proxy("second")
        let original = host("shared", proxyID: first.id)
        workspace.seedForTest(hosts: [original], proxies: [first, second])
        let oldTarget = HostReferenceTarget(workspace: workspace, alias: original.name, source: .proxy(first))
        #expect(oldTarget.matches(workspace))

        let reassigned = host(original.name, proxyID: second.id)
        workspace.hosts = [reassigned]
        #expect(ConnectionSettingsView.proxyHostAliases(first.id, in: workspace.hosts).isEmpty)
        #expect(!oldTarget.matches(workspace))
        #expect(ConnectionSettingsView.proxyHostAliases(second.id, in: workspace.hosts) == [original.name])
        let newTarget = HostReferenceTarget(workspace: workspace, alias: reassigned.name, source: .proxy(second))
        #expect(newTarget.matches(workspace))

        workspace.hosts = []
        #expect(ConnectionSettingsView.proxyHostAliases(second.id, in: workspace.hosts).isEmpty)
        #expect(!newTarget.matches(workspace))
        #expect(workspace.selected == nil)
        #expect(workspace.tabs.sessions.isEmpty)
    }

    @Test func identicalProxyAndHostCannotResolveInAnotherWorkspace() {
        let first = Workspace()
        let second = Workspace()
        let profile = proxy("proxy")
        let shared = host("shared", proxyID: profile.id)
        first.seedForTest(hosts: [shared], proxies: [profile])
        second.seedForTest(hosts: [shared, host("other", proxyID: profile.id)], proxies: [profile])

        #expect(ConnectionSettingsView.proxyHostAliases(profile.id, in: first.hosts) == ["shared"])
        #expect(ConnectionSettingsView.proxyHostAliases(profile.id, in: second.hosts) == ["shared", "other"])
        let target = HostReferenceTarget(workspace: first, alias: shared.name, source: .proxy(profile))
        #expect(target.matches(first))
        #expect(!target.matches(second))
    }

    private func proxy(_ id: String) -> HostProxy {
        HostProxy(id: id, name: "Same Proxy", protocolName: "socks5",
                  host: "proxy.invalid", port: 1080)
    }

    private func host(_ alias: String, proxyID: String? = nil) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: alias, host: "\(alias).invalid", proxyId: proxyID)
    }
}
