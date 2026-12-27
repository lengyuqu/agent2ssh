import Testing
@testable import Agent2SSHNative

@MainActor
struct M12HostRevealTests {
    private let first = Host(name: "alpha", host: "127.0.0.1", user: "one", port: 1001)
    private let second = Host(name: "beta", host: "127.0.0.1", user: "two", port: 1002)

    @Test func locateRepeatsWithoutOpeningATerminalOrFallingBack() throws {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [first, second])
        workspace.selected = first.name
        #expect(workspace.navigateToInspectedHost(second.name, openTerminal: false))
        let firstID = try #require(workspace.hostReveal?.id)
        #expect(workspace.selected == second.name)
        #expect(workspace.navigateToInspectedHost(second.name, openTerminal: false))
        #expect(workspace.hostReveal?.id != firstID)
        workspace.seedForTest(hosts: [first])
        let last = workspace.hostReveal
        #expect(!workspace.navigateToInspectedHost(second.name, openTerminal: false))
        #expect(!workspace.navigateToInspectedHost(second.name, openTerminal: true))
        #expect(workspace.hostReveal == last)
        #expect(workspace.tabs.sessions.isEmpty)
    }

    @Test func anOfflineInspectionCanLocateButCannotConnect() {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [first, second], online: false)
        #expect(workspace.navigateToInspectedHost(second.name, openTerminal: false))
        #expect(!workspace.navigateToInspectedHost(first.name, openTerminal: true))
        #expect(workspace.selected == second.name)
        #expect(workspace.tabs.sessions.isEmpty)
    }
}
