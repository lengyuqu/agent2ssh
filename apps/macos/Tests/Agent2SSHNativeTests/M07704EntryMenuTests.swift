import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07704EntryMenuTests {
    @Test func delegateExposesDockMenuAndBothMenusShareSelectors() throws {
        let lifecycle = AppLifecycle()
        let delegate: any NSApplicationDelegate = lifecycle
        let dock = try #require(delegate.applicationDockMenu?(NSApplication.shared) ?? nil)
        let status = NSMenu()
        lifecycle.populateLifecycleMenu(status, includesQuit: true)
        let dockEntries = dock.items.filter { $0.action != nil }
        let statusEntries = status.items.filter { $0.action != nil }
        #expect(dockEntries.map(\.title) == [L("显示主窗口"), L("全局命令面板…"), L("前往待审批"), L("设置")])
        #expect(statusEntries.map(\.title) == dockEntries.map(\.title) + [L("退出 Agent2SSH")])
        #expect(statusEntries.prefix(4).map(\.action) == dockEntries.map(\.action))
        #expect(statusEntries.allSatisfy { item in
            guard let action = item.action else { return false }
            return item.target === lifecycle && lifecycle.responds(to: action)
        })
        #expect(dock.items.first?.isEnabled == false)
        #expect(dockEntries.allSatisfy { !$0.isEnabled })
        #expect(statusEntries.last?.isEnabled == true)
    }

    @Test func currentRegisteredServiceOwnsStatusAndApprovalAvailability() throws {
        let lifecycle = AppLifecycle()
        let window = makeWindow()
        defer { window.close() }
        lifecycle.registerMainWindow(window)
        lifecycle.workspace.seedForTest(approvals: [approval("local-1"), approval("local-2")])
        let remote = Workspace()
        remote.seedForTest(approvals: [approval("remote-1")], capabilities: ["remote.workflow.non_file"])
        remote.seedRegisteredPresentationForTest(alias: "build-service", workflow: lifecycle.workspace.remoteWorkflow,
                                                 settingsAllowed: false, trustedTransport: false)

        let dock = try #require(lifecycle.applicationDockMenu(NSApplication.shared))
        let header = try #require(dock.items.first?.title)
        #expect(header.contains("build-service"))
        #expect(!header.contains(L("本机服务")))
        #expect(!header.contains("fixture-host"))
        #expect(!header.contains("fixture-command"))
        #expect(lifecycle.lifecycleServiceStatus.pending == 1)
        #expect(lifecycle.lifecycleServiceStatus.online) // Health works even if the event stream is offline.
        #expect(entry(L("前往待审批"), in: dock)?.isEnabled == true)
        #expect(entry(L("全局命令面板…"), in: dock)?.isEnabled == false)
        #expect(entry(L("设置"), in: dock)?.isEnabled == false)
        #expect(lifecycle.workspace.remoteWorkflow.active === remote)

        remote.markRemoteOffline(preserveTerminals: true)
        lifecycle.populateLifecycleMenu(dock, includesQuit: false)
        #expect(dock.items.first?.title.contains("build-service") == true)
        #expect(!lifecycle.lifecycleServiceStatus.online)
        #expect(lifecycle.lifecycleServiceStatus.pending == 0)
        #expect(entry(L("前往待审批"), in: dock)?.isEnabled == false)
        #expect(lifecycle.workspace.approvals.count == 2)
    }

    @Test func paletteSelectorUsesRegisteredMainWindowAndRejectsStaleService() throws {
        let lifecycle = AppLifecycle()
        let window = makeWindow()
        defer { window.close() }
        lifecycle.registerMainWindow(window)
        var destinations: [NSWindow] = []
        lifecycle.presentCommandPalette = { destinations.append($0) }
        let dock = try #require(lifecycle.applicationDockMenu(NSApplication.shared))
        let old = try #require(entry(L("全局命令面板…"), in: dock))
        #expect(old.isEnabled)
        try dispatch(old)
        #expect(destinations.count == 1 && destinations.first === window)

        let remote = Workspace()
        remote.seedRegisteredPresentationForTest(alias: "build-service", workflow: lifecycle.workspace.remoteWorkflow,
                                                 settingsAllowed: false, trustedTransport: false)
        try dispatch(old)
        #expect(destinations.count == 1)
        let current = try #require(lifecycle.applicationDockMenu(NSApplication.shared))
        try dispatch(try #require(entry(L("全局命令面板…"), in: current)))
        #expect(destinations.count == 2 && destinations.last === window)
        #expect(lifecycle.workspace.remoteWorkflow.active === remote)
    }

    @Test func attachedSheetTakesPrecedenceEvenForAlreadyCreatedEntries() throws {
        let lifecycle = AppLifecycle()
        let main = makeWindow()
        let sheet = makeWindow()
        defer { main.close(); sheet.close() }
        lifecycle.registerMainWindow(main)
        var opened = false
        lifecycle.presentCommandPalette = { _ in opened = true }
        lifecycle.openSettings = { opened = true }
        let dock = try #require(lifecycle.applicationDockMenu(NSApplication.shared))
        let settings = try #require(entry(L("设置"), in: dock))
        let palette = try #require(entry(L("全局命令面板…"), in: dock))
        #expect(settings.isEnabled && palette.isEnabled)

        main.testSheet = sheet
        let blocked = try #require(lifecycle.applicationDockMenu(NSApplication.shared))
        #expect(entry(L("显示主窗口"), in: blocked)?.isEnabled == true)
        #expect(entry(L("全局命令面板…"), in: blocked)?.isEnabled == false)
        #expect(entry(L("前往待审批"), in: blocked)?.isEnabled == false)
        #expect(entry(L("设置"), in: blocked)?.isEnabled == false)
        try dispatch(settings)
        try dispatch(palette)
        #expect(!opened)
    }

    @Test func approvalNavigationHasADestinationBeforeAppKitAssignsAKeyWindow() {
        let destination = makeWindow()
        let sheet = makeWindow()
        defer { destination.close(); sheet.close() }
        let request = ModuleNavigationRequest(module: .approvals, scope: ModuleNavigationScope(Workspace()),
                                              destination: destination)
        #expect(ModuleNavigationInput.blocker(source: nil, destination: request.destination) == nil)
        destination.testSheet = sheet
        #expect(ModuleNavigationInput.blocker(source: nil, destination: request.destination) == .sheet)
        #expect(ModuleNavigationInput.blocker(source: nil) == .windowUnavailable)
    }

    private func entry(_ title: String, in menu: NSMenu) -> NSMenuItem? {
        menu.items.first { $0.title == title }
    }

    private func dispatch(_ item: NSMenuItem) throws {
        let action = try #require(item.action)
        #expect(NSApplication.shared.sendAction(action, to: item.target, from: item))
    }

    private func approval(_ id: String) -> Approval {
        Approval(id: id, host: "fixture-host", command: "fixture-command", riskLevel: "low",
                 requestedAt: APITime.string(.now), ttlSecs: 300, status: "pending",
                 context: nil, rewrittenCommand: nil, revokedAt: nil)
    }

    private func makeWindow() -> MenuTestWindow {
        _ = NSApplication.shared
        let window = MenuTestWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 140),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }
}

@MainActor
private final class MenuTestWindow: NSWindow {
    weak var testSheet: NSWindow?
    override var attachedSheet: NSWindow? { testSheet }
}
