import Foundation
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

    @Test func compositionAndEveryModalSurfaceSuppressNavigation() {
        #expect(ModuleNavigationInput.allowsNavigation(hasModal: false, hasSheet: false,
                                                      hasPopover: false, isComposing: false))
        #expect(!ModuleNavigationInput.allowsNavigation(hasModal: true, hasSheet: false,
                                                       hasPopover: false, isComposing: false))
        #expect(!ModuleNavigationInput.allowsNavigation(hasModal: false, hasSheet: true,
                                                       hasPopover: false, isComposing: false))
        #expect(!ModuleNavigationInput.allowsNavigation(hasModal: false, hasSheet: false,
                                                       hasPopover: true, isComposing: false))
        #expect(!ModuleNavigationInput.allowsNavigation(hasModal: false, hasSheet: false,
                                                       hasPopover: false, isComposing: true))
    }
}
