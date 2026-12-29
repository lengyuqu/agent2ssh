import Foundation
import Testing
@testable import Agent2SSHNative

@Suite
struct Mac072SettingsUXTests {
    @Test func settingsSearchFindsSpecificControlsInBothLanguages() {
        let examples: [(String, SettingsSearchTarget)] = [
            ("字号", .fontSize), (" FONT   SIZE ", .fontSize), ("terminal 字号", .fontSize),
            ("主题", .interfaceTheme), ("theme", .interfaceTheme), ("nord", .interfaceTheme),
            ("terminal theme", .terminalPalette), ("终端配色", .terminalPalette),
            ("系统通知", .systemNotifications), ("system notifications", .systemNotifications),
            ("代理", .proxies), ("SSH proxy", .proxies),
            ("WebDAV", .webdav), ("ＷｅｂＤＡＶ", .webdav),
            ("远程服务", .remoteServices), ("remote service", .remoteServices),
            ("KEX", .algorithms), ("命令行", .cli), ("Skills", .skills)
        ]
        for (query, target) in examples {
            let hits = SettingsSearchResult.matches(query, in: SettingsSection.allCases) { _ in [] }
            #expect(hits.first == SettingsSearchResult(section: target.section, target: target),
                    "Incorrect destination for \(query)")
        }
    }

    @Test func pageMatchesFollowAvailabilityAndConcreteHitsTakePrecedence() {
        let sections: [SettingsSection] = [.appearance, .configSync, .notifications]
        func titles(_ section: SettingsSection) -> [String] {
            switch section {
            case .appearance: ["外观", "Appearance"]
            case .notifications: ["通知", "Notifications"]
            default: []
            }
        }
        #expect(SettingsSearchResult.matches("appearance", in: sections, sectionTitles: titles)
                == [SettingsSearchResult(section: .appearance)])
        #expect(SettingsSearchResult.matches("通知", in: sections, sectionTitles: titles)
                .map(\.target) == [.systemNotifications, .webhook])
        #expect(SettingsSearchResult.matches("proxy", in: sections, sectionTitles: titles).isEmpty)
        #expect(SettingsSearchResult.matches("  ", in: sections, sectionTitles: titles).isEmpty)
        #expect(SettingsSearchResult.matches("not a real setting", in: sections, sectionTitles: titles).isEmpty)
    }

    @Test func repeatingASettingsSearchCreatesANewReveal() {
        let first = SettingsLocation(target: .fontSize)
        let second = SettingsLocation(target: .fontSize)
        #expect(first.target == second.target)
        #expect(first != second)
    }

    @Test func clientListSurfacesStaleAndUnconfirmedConfigurations() {
        let clients = [
            client("missing", "Missing"),
            client("unconfigured", "Available", detected: true),
            client("healthy", "Configured", configured: true),
            client("rebind", "Rebind", configured: true, needsRebind: true),
            client("uncertain", "Uncertain")
        ]
        let list = McpClientPresentation(clients: clients, query: " ", uncertain: ["uncertain"])

        #expect(list.visible.map(\.id) == ["rebind", "uncertain", "healthy", "unconfigured"])
        #expect(list.collapsed.map(\.id) == ["missing"])
        #expect(list.visible.map(\.state) ==
                [.needsRebind, .notDetected, .configured, .detectedNotConfigured])
        #expect(!list.isSearching)
    }

    @Test func clientSearchCanRevealAnUndetectedClientByNameOrID() {
        let clients = [
            client("workbuddy", "WorkBuddy"),
            client("codex-cli", "Codex CLI", detected: true),
            client("claude-desktop", "Claude Desktop"),
            client("vscode", "VS Code")
        ]
        let byID = McpClientPresentation(clients: clients, query: " CLAUDE-DESKTOP ", uncertain: [])
        #expect(byID.visible.map(\.id) == ["claude-desktop"])
        #expect(byID.collapsed.isEmpty)
        #expect(byID.isSearching)

        let byName = McpClientPresentation(clients: clients, query: "desktop cla", uncertain: [])
        #expect(byName.visible.map(\.id) == ["claude-desktop"])
        let empty = McpClientPresentation(clients: clients, query: "absent", uncertain: [])
        #expect(empty.visible.isEmpty && empty.collapsed.isEmpty)
    }

    private func client(_ id: String, _ name: String, detected: Bool = false,
                        configured: Bool = false, needsRebind: Bool = false) -> McpClient {
        McpClient(id: id, name: name, detected: detected, configured: configured,
                  needsRebind: needsRebind, configPath: "/fixture/\(id)", backupPath: nil)
    }
}
