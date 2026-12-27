import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M1201FileHostTests {
    private let first = Agent2SSHNative.Host(name: "first", host: "192.0.2.1", port: 2201)
    private let other = Agent2SSHNative.Host(name: "other", host: "192.0.2.2", port: 2202)

    @Test func initialEndpointUsesOnlyTheSelectedHost() throws {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [first, other], online: false)
        #expect(IndependentFileHostTarget.selected(in: workspace) == nil)
        workspace.selected = other.name

        let selected = try #require(IndependentFileHostTarget.selected(in: workspace))
        let pane = IndependentFilePaneModel(workspace: workspace, host: selected)
        pane.synchronize()
        #expect(pane.choice == .host(other.name))
        #expect(pane.address == other.address)
        #expect(pane.error == IndependentFileAPI.unavailable.localizedDescription)

        workspace.selected = "missing"
        let missing = try #require(IndependentFileHostTarget.selected(in: workspace))
        let missingPane = IndependentFilePaneModel(workspace: workspace, host: missing)
        missingPane.synchronize()
        #expect(missingPane.choice == .host("missing"))
        #expect(missingPane.endpoint == nil)
        #expect(missingPane.error == missing.unavailableMessage)
        #expect(workspace.tabs.sessions.isEmpty)
    }

    @Test func aFrozenTargetCanNeverUseAnotherWorkspacesMatchingAlias() {
        let local = Workspace()
        let registered = Workspace()
        local.seedForTest(hosts: [other], online: false)
        registered.seedForTest(hosts: [.init(name: other.name, host: "192.0.2.3", port: 2203)], online: false)
        let localTarget = IndependentFileHostTarget(workspace: local, alias: other.name)
        let peerTarget = IndependentFileHostTarget(workspace: registered, alias: other.name)

        #expect(localTarget.resolve(in: registered) == nil)
        #expect(peerTarget.resolve(in: local) == nil)
        #expect(localTarget.resolve(in: local)?.host.port == 2202)
        #expect(peerTarget.resolve(in: registered)?.host.port == 2203)
    }

    @Test func removingOrChangingAHostRequiresAnExplicitNewSelection() {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [first, other], online: false)
        let captured = IndependentFileHostTarget(workspace: workspace, alias: other.name)
        let pane = IndependentFilePaneModel(workspace: workspace, host: captured)
        pane.synchronize()
        let initialBrowser = pane.browser
        pane.selectHost(captured)
        #expect(pane.browser === initialBrowser)

        var changed = other
        changed.port = 2205
        workspace.seedForTest(hosts: [first, changed], online: false)
        #expect(pane.endpoint == nil)
        #expect(captured.resolve(in: workspace) == nil)
        let oldRow = IndependentFileHostTarget(workspace: workspace, alias: other.name, matching: other)
        #expect(oldRow.resolve(in: workspace) == nil)
        pane.synchronize()
        pane.selectHost(captured)
        #expect(pane.error == captured.unavailableMessage)
        #expect(pane.choice == .host(other.name))
        #expect(pane.endpoint == nil)

        let fresh = IndependentFileHostTarget(workspace: workspace, alias: other.name)
        pane.selectHost(fresh)
        #expect(pane.endpoint?.route?.host.port == 2205)
        workspace.seedForTest(hosts: [first], online: false)
        pane.synchronize()
        #expect(pane.choice == .host(other.name))
        #expect(pane.error == fresh.unavailableMessage)
        #expect(pane.endpoint == nil)
        #expect(workspace.tabs.sessions.isEmpty)
    }
}
