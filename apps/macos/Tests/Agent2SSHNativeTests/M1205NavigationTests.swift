import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1205NavigationTests {
    @Test func menuAndPaletteUseTaurisNineModulePositions() throws {
        let expected = [
            "approvals", "dashboard", "terminal", "execute", "hosts",
            "files-sessions", "tunnels", "audit", "activity",
        ]
        #expect(NavigationModule.shortcuts.map(\.id) == expected)
        #expect(NavigationModule.shortcuts.compactMap(\.shortcutHint) == (1...9).map { "⌃⌘\($0)" })
        let workspace = Workspace()
        let items = PaletteModel.commands(for: workspace)
        for module in NavigationModule.shortcuts {
            let item = try #require(items.first { $0.id == "module:\(module.id)" })
            #expect(item.destination == .module(module))
            #expect(item.shortcut == module.shortcutHint)
        }
        #expect(items.first { $0.id == "module:terminal" }?.isEnabled == true)
        #expect(items.first { $0.id == "module:execute" }?.isEnabled == false)
    }

    @Test func relatedModulesMirrorTaurisNavigation() {
        let expected: [NavigationModule: [NavigationModule]] = [
            .hosts: [.execute, .files, .tunnels, .terminal, .audit, .topology],
            .topology: [.hosts, .tunnels], .proxies: [.hosts], .terminal: [.hosts],
            .recordings: [.terminal, .audit], .execute: [.hosts, .audit], .files: [.hosts],
            .tunnels: [.hosts], .activity: [.audit], .keys: [.hosts], .audit: [.hosts, .approvals],
            .approvals: [.execute, .audit], .sync: [.config], .config: [.sync],
            .containers: [.terminal, .hosts], .residentSessions: [.terminal, .containers],
        ]
        for module in NavigationModule.allCases {
            #expect(module.related == expected[module, default: []])
        }
    }

    @Test func sameAliasOnAnotherWorkspaceAndAnEditedJumpRouteCannotRetargetNavigation() {
        let workspace = Workspace()
        let otherService = Workspace()
        let host = Host(name: "fixture", host: "target.invalid", jumpHost: "jump")
        let jump = Host(name: "jump", host: "first-jump.invalid")
        workspace.seedForTest(hosts: [host, jump])
        otherService.seedForTest(hosts: [host, jump])
        let scope = ModuleNavigationScope(workspace, host: "fixture")

        #expect(scope.matches(workspace, module: .files))
        #expect(!scope.matches(otherService, module: .files))
        #expect(!scope.matches(otherService, module: .audit))
        workspace.seedForTest(hosts: [host, Host(name: "jump", host: "different-jump.invalid")])
        #expect(!scope.matches(workspace, module: .files))
        #expect(!scope.matches(workspace, module: .execute))
        #expect(!scope.matches(workspace, module: .hosts))
        #expect(scope.matches(workspace, module: .audit))
    }

    @Test func missingHostIsDistinctFromShowingAServiceWithoutATarget() {
        let workspace = Workspace()
        #expect(!ModuleNavigationScope(workspace, host: "gone").matches(workspace, module: .files))
        #expect(ModuleNavigationScope(workspace).matches(workspace, module: .files))
    }

    @Test func ordinaryVisibleChildDoesNotBlockEitherSide() {
        let main = makeWindow()
        let child = makeWindow()
        defer { main.close(); child.close() }
        main.testChildren = [child]
        child.testParent = main
        // Simulate a system child such as Window Sharing without ordering a
        // test window onto the user's screen. The original guard blocked both.
        #expect(main.childWindows?.contains(where: \.isVisible) == true)
        #expect(child.parent === main)
        #expect(ModuleNavigationInput.blocker(source: main) == nil)
        #expect(ModuleNavigationInput.blocker(source: child, destination: main) == nil)
    }

    @Test func actualModalMenuPopoverAndSheetsStillSuppressNavigation() {
        let main = makeWindow()
        let source = makeWindow()
        let sheet = makeWindow()
        defer { main.close(); source.close(); sheet.close() }
        #expect(ModuleNavigationInput.blocker(source: nil) == .windowUnavailable)
        #expect(ModuleNavigationInput.blocker(source: main, hasModal: true) == .modal)
        #expect(ModuleNavigationInput.blocker(source: main, hasPopover: true) == .popover)
        #expect(ModuleNavigationInput.blocker(source: main, hasMenu: true) == .menu)
        main.testSheet = sheet
        sheet.testSheetParent = main
        #expect(ModuleNavigationInput.blocker(source: main) == .sheet)
        #expect(ModuleNavigationInput.blocker(source: sheet) == .sheet)
        #expect(ModuleNavigationInput.blocker(source: source, destination: main) == .sheet)
    }

    @Test func composingFieldEditorSuppressesNavigationAndPaletteFocusReturnsToItsControl() throws {
        let window = makeWindow()
        defer { window.close() }
        let original = NSTextField(frame: NSRect(x: 0, y: 35, width: 180, height: 24))
        let search = NSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 24))
        window.contentView?.addSubview(original)
        window.contentView?.addSubview(search)
        original.selectText(nil)
        let editor = try #require(original.currentEditor() as? NSTextView)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(ModuleNavigationInput.blocker(source: window) == .composition)
        #expect(ModuleNavigationInput.blocker(source: nil, destination: window) == .composition)
        #expect(window.firstResponder === editor)
        editor.unmarkText()
        #expect(ModuleNavigationInput.blocker(source: window) == nil)

        let focus = CommandPaletteFocusReturn(window: window)
        search.selectText(nil)
        #expect(search.currentEditor() != nil)
        #expect(focus.restore())
        #expect(original.currentEditor() === window.firstResponder)
        #expect(search.currentEditor() == nil)
    }

    private func makeWindow() -> NavigationTestWindow {
        _ = NSApplication.shared
        let window = NavigationTestWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 140),
                                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
}

@MainActor
private final class NavigationTestWindow: NSWindow {
    var testChildren: [NSWindow]?
    weak var testParent: NSWindow?
    weak var testSheet: NSWindow?
    weak var testSheetParent: NSWindow?

    override var isVisible: Bool { true }
    override var childWindows: [NSWindow]? { testChildren }
    override var parent: NSWindow? {
        get { testParent }
        set { testParent = newValue }
    }
    override var attachedSheet: NSWindow? { testSheet }
    override var sheetParent: NSWindow? { testSheetParent }
}
