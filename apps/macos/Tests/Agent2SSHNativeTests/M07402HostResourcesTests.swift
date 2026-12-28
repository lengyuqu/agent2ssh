import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07402HostResourcesTests {
    @Test func selectingARemoteHostKeepsTheCurrentTerminalPane() {
        let alpha = Host(name: "alpha", host: "192.0.2.10")
        let beta = Host(name: "beta-long-alias-in-registered-service", host: "192.0.2.20")
        let workspace = Workspace()
        workspace.seedForTest(hosts: [alpha, beta])
        let workflow = RemoteWorkflowStore(management: nil)
        workspace.seedRegisteredPresentationForTest(alias: "peer", workflow: workflow,
                                                     settingsAllowed: false, trustedTransport: false)
        let betaPane = workspace.tabs.insert(beta)
        let alphaPane = workspace.tabs.insert(alpha)
        workspace.selected = alpha.name
        let searching = FocusState<Bool>()
        var openedTerminalPage = false
        let sidebar = RemoteHostSidebar(workspace: workspace, service: "peer", searching: searching.projectedValue,
                                        openTerminalPage: { openedTerminalPage = true }, onReveal: { _ in })

        #expect(sidebar.selectHost(beta))
        #expect(workspace.selected == beta.name)
        #expect(workspace.terminal === alphaPane)
        #expect(workspace.tabs.sessions.map(\.id) == [betaPane.id, alphaPane.id])
        #expect(!openedTerminalPage)

        workspace.hosts = [alpha, Host(name: beta.name, host: "192.0.2.99")]
        #expect(sidebar.selectHost(alpha))
        #expect(!sidebar.selectHost(beta))
        #expect(workspace.selected == alpha.name)
        #expect(workspace.terminal === alphaPane)

        workflow.seedActiveForTest(nil)
        #expect(!sidebar.selectHost(alpha))
    }

    @Test func resourcePickerIsConditionalAndMountedAboveHostSearch() throws {
        let sourceDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative/Views")
        let sidebar = try String(contentsOf: sourceDirectory.appending(path: "HostSidebar.swift"), encoding: .utf8)
        let picker = try #require(sidebar.range(of: "RemoteWorkflowPicker(local: workspace, showFileButton: false,"))
        let search = try #require(sidebar.range(of: "                searchField"))
        #expect(picker.lowerBound < search.lowerBound)
        #expect(sidebar[picker.upperBound..<search.lowerBound].contains("inHostSidebar: true"))

        let workflow = try String(contentsOf: sourceDirectory.appending(path: "RemoteWorkflowView.swift"), encoding: .utf8)
        let pickerBody = try #require(workflow.range(of: "} else if inHostSidebar {"))
        #expect(String(workflow[pickerBody.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("if workflow.hasRegisteredServices { sidebarControl }"))
    }
}
