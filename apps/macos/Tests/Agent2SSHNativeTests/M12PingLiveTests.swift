import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M12_PING_ROOT"] != nil,
                "Requires an isolated pair from apps/macos/scripts/m5-remote-workflow.py"))
@MainActor
struct M12PingLiveTests {
    @Test func localAndRegisteredServiceUseTheirOwnPocRoute() async throws {
        let rootPath = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M12_PING_ROOT"])
        let root = URL(fileURLWithPath: rootPath).resolvingSymlinksInPath()
        let settings = try DaemonSettings()
        let scratch = URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath()
        try #require(root.deletingLastPathComponent().path == scratch.path && root.lastPathComponent.hasPrefix("a5-"))
        try #require(settings.directory.resolvingSymlinksInPath().path == root.appending(path: "local/profile").path)
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)

        let health = try await Daemon(settings: settings).prepare()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == settings.directory.resolvingSymlinksInPath().path)
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("local inventory") { workspace.available && workspace.hosts.contains { $0.name == "poc" } }
        let localRoute = try #require(workspace.sharedHostRoute("poc"))
        let local = ExecutionModel(workspace: workspace)
        local.setMode(.ping)
        #expect(local.runPing(hosts: ["poc"]))
        try await wait("local Ping") { !local.pingBusy }
        #expect(local.pingResults["poc"]?.reachable == true, "\(local.pingError ?? "")")
        let localRun = try #require(local.pingRunID)
        await local.navigateToPingResult("poc", runID: localRun, openTerminal: false)
        #expect(workspace.hostReveal?.alias == "poc", "\(local.pingActionErrors["poc"] ?? "")")
        #expect(workspace.tabs.sessions.isEmpty)
        await local.navigateToPingResult("poc", runID: localRun, openTerminal: true)
        try await wait("local terminal attachment") { workspace.terminal?.terminalId != nil }

        await workspace.remoteWorkflow.refreshRegistry()
        let registration = try #require(workspace.remoteWorkflow.registry?.entries.first { $0.alias == "qa-peer" })
        await workspace.remoteWorkflow.select(registration, from: workspace) { _ in true }
        let peer = try #require(workspace.remoteWorkflow.active)
        let peerRoute = try #require(peer.sharedHostRoute("poc"))
        #expect(peerRoute.host.port != localRoute.host.port)
        let localReveal = workspace.hostReveal
        await local.navigateToPingResult("poc", runID: localRun, openTerminal: true)
        #expect(workspace.hostReveal == localReveal)
        #expect(workspace.tabs.sessions.count == 1)
        #expect(local.pingActionErrors["poc"] == L("请切回发起检查的服务。"))

        let remote = ExecutionModel(workspace: peer)
        remote.setMode(.ping)
        #expect(remote.runPing(hosts: ["poc"]))
        try await wait("registered service Ping") { !remote.pingBusy }
        #expect(remote.pingResults["poc"]?.reachable == true, "\(remote.pingError ?? "")")
        let remoteRun = try #require(remote.pingRunID)
        await remote.navigateToPingResult("poc", runID: remoteRun, openTerminal: false)
        #expect(peer.hostReveal?.alias == "poc", "\(remote.pingActionErrors["poc"] ?? "")")
        #expect(peer.tabs.sessions.isEmpty)
        await remote.navigateToPingResult("poc", runID: remoteRun, openTerminal: true)
        try await wait("registered service terminal attachment") { peer.terminal?.terminalId != nil }
        #expect(peer.terminal?.matches(peerRoute.host) == true)
        #expect(peer.terminal?.matches(localRoute.host) == false)

        let peerHosts = root.appending(path: "peer/profile/hosts.json")
        let prior = try Data(contentsOf: peerHosts)
        defer { try? prior.write(to: peerHosts, options: .atomic) }
        var config = try #require(JSONSerialization.jsonObject(with: prior) as? [String: Any])
        var hosts = try #require(config["hosts"] as? [[String: Any]])
        let index = try #require(hosts.firstIndex { ($0["name"] as? String) == "poc" })
        hosts[index]["port"] = try #require(localRoute.host.port)
        config["hosts"] = hosts
        try JSONSerialization.data(withJSONObject: config).write(to: peerHosts, options: .atomic)

        let remoteReveal = peer.hostReveal
        await remote.navigateToPingResult("poc", runID: remoteRun, openTerminal: true)
        #expect(peer.hostReveal == remoteReveal)
        #expect(peer.tabs.sessions.count == 1)
        #expect(remote.pingActionErrors["poc"] != nil)
        #expect(remote.pingResults["poc"]?.reachable == true)
        try await peer.refreshRemoteWorkflow()
        #expect(remote.pingNavigationRestriction("poc", openTerminal: false) == L("检查目标已变化，请重新选择主机。"))
    }

    private func wait(_ description: String, until ready: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(12)
        while !ready() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(30)) }
        try #require(ready(), "Timed out waiting for \(description)")
    }
}
