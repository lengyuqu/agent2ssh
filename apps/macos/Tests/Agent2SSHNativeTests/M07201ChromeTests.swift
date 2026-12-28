import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07201ChromeTests {
    @Test(arguments: [LayoutMode.standard, .compact])
    func focusToggleRestoresTheSourceProfile(_ source: LayoutMode) {
        let storage = MemoryLayoutStorage()
        let layout = LayoutPreferences(storage: storage)
        layout.select(source)
        layout.set(.files, shown: false)
        layout.setWidth(280)
        let previous = layout.profile

        layout.toggleFocus()
        #expect(layout.mode == .focus)
        #expect(layout.back == source)
        layout.toggleFocus()
        #expect(layout.mode == source)
        #expect(layout.profile == previous)

        layout.toggleFocus()
        let reopened = LayoutPreferences(storage: storage)
        #expect(reopened.mode == .focus)
        reopened.toggleFocus()
        #expect(reopened.mode == source)
        #expect(reopened.profile == previous)
    }

    @Test func inlineLinksSkipPrimaryDestinationsAndPreserveContextualHostActions() {
        let workspace = Workspace()
        workspace.seedForTest()
        let primary: Set<NavigationModule> = [.terminal, .audit]
        let hostLinks = RelatedNavigation(source: .hosts, workspace: workspace, inline: true,
                                          excluding: primary) { _ in }
        #expect(hostLinks.modules == [.execute, .files, .tunnels, .topology])

        let fileLinks = RelatedNavigation(source: .files, workspace: workspace, inline: true) { _ in }
        #expect(fileLinks.modules == [.hosts])

        let originalLinks = RelatedNavigation(source: .hosts, workspace: workspace) { _ in }
        #expect(originalLinks.modules == [.execute, .files, .tunnels, .terminal, .audit, .topology])
    }

    @Test func physicalEscapeReturnAndKeypadEnterCancelClose() {
        #expect(TerminalClosePrompt.isSafeCancelKey(53))
        #expect(TerminalClosePrompt.isSafeCancelKey(36))
        #expect(TerminalClosePrompt.isSafeCancelKey(76))
        #expect(!TerminalClosePrompt.isSafeCancelKey(49))
        #expect(!TerminalClosePrompt.isSafeCancelKey(13))
    }
}
