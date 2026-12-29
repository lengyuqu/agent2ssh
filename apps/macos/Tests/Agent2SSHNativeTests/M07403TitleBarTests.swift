import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07403TitleBarTests {
    @Test func manyLongTabsFitTheMinimumWindowInEveryMode() {
        let hosts = (1...12).map { Host(name: "long-terminal-title-for-host-\($0)", host: "192.0.2.\($0)") }
        let workspace = Workspace()
        workspace.seedForTest(hosts: hosts, gate: Gate(mode: "paused", reason: nil, updatedAt: nil, updatedBy: nil))
        for host in hosts { _ = workspace.tabs.insert(host) }
        let layout = testLayoutPreferences()
        for mode in LayoutMode.allCases {
            layout.select(mode)
            let chrome = TopChrome(
                workspace: workspace, layout: layout, page: .constant(.terminal),
                paletteOpen: .constant(false), toggleSidebar: {}, toggleApprovals: {}, leaveFocus: {},
                relatedNavigation: RelatedNavigation(source: .terminal, workspace: workspace) { _ in },
                focusToolsOpen: true,
                terminalTabs: AnyView(TerminalTabBar(
                    workspace: workspace, layout: layout, action: .constant(nil),
                    open: { _, _ in }, search: {}, newTab: {}))
            )
            let window = HStack(spacing: 0) {
                chrome.padding(.leading, ChromeMetrics.windowButtonsWidth)
                // Reserve the width of the service switcher and its error button.
                Color.clear.frame(width: 52, height: 24)
            }
            let size = NSHostingController(rootView: window).sizeThatFits(in: NSSize(width: 950, height: 90))
            #expect(size.width <= 950, "The title row overflowed in \(mode)")
            #expect(size.height == 30, "The title row grew in \(mode)")
        }
    }

    @Test func retainedFilesActionUsesTheCurrentLayoutAndRequiresTheTerminalPage() {
        let workspace = Workspace()
        let host = Host(name: "test", host: "192.0.2.1")
        workspace.seedForTest(hosts: [host], capabilities: ["sftp.terminal"])
        _ = workspace.tabs.insert(host)
        let layout = testLayoutPreferences()
        let action = TerminalFilePanelAction(workspace: workspace, layout: layout)
        #expect(!action.isOpen)
        for mode in LayoutMode.allCases {
            layout.select(mode)
            layout.set(.files, shown: true)
            workspace.tabs.displayed = false
            action.toggle()
            #expect(layout.visible(.files))
            workspace.tabs.displayed = true
            action.toggle()
            #expect(!layout.visible(.files))
        }
    }

    @Test func layoutDismissalLeavesMarkedTextAndModifiedKeysToTheResponder() {
        let terminal = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        #expect(LayoutPalette.dismissesFromTerminal(53, modifiers: [], responder: terminal))
        #expect(!LayoutPalette.dismissesFromTerminal(53, modifiers: .option, responder: terminal))
        #expect(!LayoutPalette.dismissesFromTerminal(36, modifiers: [], responder: terminal))
        #expect(!LayoutPalette.dismissesFromTerminal(53, modifiers: [], responder: NSTextView()))
        terminal.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!LayoutPalette.dismissesFromTerminal(53, modifiers: [], responder: terminal))
    }

    @Test func placementAndMenusRetainTheirDistinctActions() throws {
        let chrome = try repairSource("Views/TopChrome.swift")
        let terminal = try repairSource("Views/TerminalPage.swift")

        #expect(chrome.contains("terminalTabs.environment(\\.terminalTabBarInToolbar, true)"))
        #expect(terminal.contains("var tabsInToolbar = false"), "Standalone terminal pages own their tab row by default")
        #expect(terminal.contains("if !tabsInToolbar && layout.mode != .focus"), "A title-bar tab row must suppress the in-page row")
        #expect(chrome.contains("ModuleNavigationInput.afterMenuTracking { navigation.open(module) }"))
        #expect(chrome.contains("selected.fileBrowser.open(selected)"))
        #expect(chrome.contains("accessibilityIdentifier(\"open-independent-files\")"))
        #expect(terminal.contains("layout.set(.files, shown: !open)"))
        #expect(terminal.contains("accessibilityIdentifier(\"toggle-terminal-files\")"))
        let commands = try repairSource("Views/ConsoleCommands.swift")
        #expect(terminal.contains("panel.toggle()"))
        #expect(commands.contains("filePanel?.toggle()"))
        #expect(commands.contains(".keyboardShortcut(\"f\", modifiers: [.command, .shift])"))
        #expect(terminal.contains("workspace.terminal?.openCommandPanel(.blocks)"))
        #expect(terminal.contains("workspace.terminal?.openCommandPanel(.history)"))
    }
}
