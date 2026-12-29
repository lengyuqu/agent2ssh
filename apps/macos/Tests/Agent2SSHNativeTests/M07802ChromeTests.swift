import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07802ChromeTests {
    @Test func countersUseThreeGlyphsAtMost() {
        #expect(ChromeMetrics.displayedCount(-1) == nil)
        #expect(ChromeMetrics.displayedCount(0) == nil)
        #expect(ChromeMetrics.displayedCount(1) == 1.formatted())
        #expect(ChromeMetrics.displayedCount(99) == 99.formatted())
        #expect(ChromeMetrics.displayedCount(100) == "99+")
        #expect(ChromeMetrics.displayedCount(Int.max) == "99+")
    }

    @Test(arguments: LayoutMode.allCases)
    func chromeFitsWithLongTargetsAndManyPendingItems(_ mode: LayoutMode) {
        let local = Workspace()
        let remote = Workspace()
        let approvals = (1...120).map {
            Approval(id: "fixture-\($0)", host: "fixture-host", command: "fixture-command",
                     riskLevel: "low", requestedAt: APITime.string(.now), ttlSecs: 300,
                     status: "pending", context: nil, rewrittenCommand: nil, revokedAt: nil)
        }
        let host = Host(name: String(repeating: "long-terminal-name-", count: 8),
                        host: "2001:db8:0000:0000:0000:0000:0000:1234")
        let gate = Gate(mode: "paused", reason: String(repeating: "long gate status ", count: 16),
                        updatedAt: nil, updatedBy: nil)
        local.seedForTest(hosts: [host], approvals: approvals, gate: gate)
        _ = local.tabs.insert(host)
        remote.seedForTest(hosts: [host], approvals: approvals, gate: gate, online: false,
                           capabilities: ["remote.workflow.non_file", "exec.tasks"])
        remote.seedRegisteredPresentationForTest(alias: String(repeating: "long-service-name-", count: 10),
                                                 workflow: local.remoteWorkflow, settingsAllowed: false,
                                                 trustedTransport: false)
        _ = remote.tabs.insert(host)
        let layout = testLayoutPreferences()
        layout.select(mode)
        let proposed = NSSize(width: 720, height: 90)
        for workspace in [local, remote] {
            let footer = FootChrome(workspace: workspace, layout: layout, retry: {}, openTerminal: {},
                                    locate: { _ in }, page: .terminal, revealApprovals: {})
            let size = NSHostingController(rootView: footer).sizeThatFits(in: proposed)
            #expect(size.width <= proposed.width)
            #expect(size.height <= 36)
        }
        for toolsOpen in [false, true] {
            let toolbar = TopChrome(workspace: local, layout: layout, page: .constant(.terminal),
                                    paletteOpen: .constant(false), toggleSidebar: {}, toggleApprovals: {},
                                    leaveFocus: {}, focusToolsOpen: toolsOpen)
            let row = toolbar.padding(.leading, ChromeMetrics.windowButtonsWidth)
            let size = NSHostingController(rootView: row).sizeThatFits(in: proposed)
            #expect(size.width <= proposed.width)
            #expect(size.height == 30)
        }
        if mode != .focus {
            let rail = WorkbenchRail(page: .constant(.credentials), mode: mode, credentialsWaiting: .max)
            let size = NSHostingController(rootView: rail)
                .sizeThatFits(in: NSSize(width: WorkbenchRail.width(for: mode), height: 300))
            #expect(size.width == WorkbenchRail.width(for: mode))
        }
    }
}
