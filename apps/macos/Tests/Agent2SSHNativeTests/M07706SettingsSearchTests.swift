import AppKit
import Testing
@testable import Agent2SSHNative

@Suite
struct M07706SettingsSearchTests {
    @Test func arrowKeysSelectAndReturnUsesTheSelectedAnchor() {
        let results = matches("terminal")
        var selection = SettingsSearchSelection()
        selection.reconcile(with: results)
        #expect(selection.selected(in: results)?.target == .fontSize)

        selection.move(1, in: results)
        #expect(selection.selected(in: results)?.target == .terminalFont)
        selection.move(-1, in: results)
        selection.move(-1, in: results)
        #expect(selection.selected(in: results)?.target == .fontSize)

        for _ in results { selection.move(1, in: results) }
        #expect(selection.selected(in: results) == results.last)
    }

    @Test func queryAndCapabilityChangesKeepOnlyCurrentSelections() {
        let results = matches("sync")
        var selection = SettingsSearchSelection()
        selection.reconcile(with: results)
        #expect(selection.selected(in: results)?.target == .webdav)

        let narrowed = matches("WebDAV")
        selection.reconcile(with: narrowed)
        #expect(selection.selected(in: narrowed)?.target == .webdav)

        let unsupported = matches("WebDAV", capabilities: [])
        #expect(selection.selected(in: unsupported) == nil)
        selection.reconcile(with: unsupported)
        #expect(selection.id == nil)
        selection.move(1, in: unsupported)
        #expect(selection.selected(in: unsupported) == nil)

        for (query, capability, target) in [
            ("MCP", AgentCapability.mcp, SettingsSearchTarget.mcp),
            ("CLI", .cliPath, .cli), ("Skills", .skills, .skills)
        ] {
            #expect(matches(query, capabilities: [capability]).first?.target == target)
            #expect(!matches(query, capabilities: []).contains { $0.target == target })
        }
    }

    @Test func aMouseResultOverridesTheHighlightAndAStaleClickCannotRedirect() {
        let results = matches("SSH")
        var selection = SettingsSearchSelection()
        selection.reconcile(with: results)
        #expect(selection.selected(in: results)?.target == .proxies)
        let advanced = selection.selected(in: results, requestedID: SettingsSearchTarget.algorithms.rawValue)
        #expect(advanced == SettingsSearchResult(section: .connection, target: .algorithms))
        #expect(selection.selected(in: matches("代理"), requestedID: advanced?.id) == nil)
    }

    @Test func searchKeysAreScopedToTheSearchFieldAndUnblockedWindow() {
        func action(_ code: UInt16, _ text: String? = nil, _ modifiers: NSEvent.ModifierFlags = [],
                    focused: Bool = true, editor: Bool = false,
                    blocker: ModuleNavigationBlocker? = nil) -> SettingsSearchKey? {
            SettingsSearchKey.action(keyCode: code, characters: text, modifiers: modifiers,
                                     ownsFocus: focused, otherEditor: editor, blocker: blocker)
        }

        #expect(action(3, "f", .command, focused: false) == .focus)
        #expect(action(3, "f", .command, focused: false, editor: true) == nil)
        #expect(action(3, "f", [.command, .shift]) == nil)
        #expect(action(126) == .move(-1))
        #expect(action(125) == .move(1))
        #expect(action(36) == .open)
        #expect(action(76) == .open)
        #expect(action(53) == .escape)
        for code: UInt16 in [126, 125, 36, 76, 53] {
            #expect(action(code, focused: false) == nil)
            #expect(action(code, blocker: .composition) == nil)
        }
        for blocker: ModuleNavigationBlocker in [.composition, .sheet, .modal, .menu, .popover] {
            #expect(action(3, "f", .command, blocker: blocker) == nil)
        }
    }

    private func matches(_ query: String, capabilities: Set<AgentCapability> = Set(AgentCapability.allCases))
        -> [SettingsSearchResult] {
        SettingsSearchResult.matches(query, in: SettingsSection.allCases, targetAvailable: { target in
            guard let capability = target.requiredCapability else { return true }
            return capabilities.contains(capability)
        }) { _ in [] }
    }
}
