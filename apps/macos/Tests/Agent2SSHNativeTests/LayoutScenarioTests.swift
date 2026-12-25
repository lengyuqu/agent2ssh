import Foundation
import Testing
@testable import Agent2SSHNative

/// U13 / U14 / U17 / U18 as state assertions. Each one pins a rule that is easy
/// to break while refactoring the chrome.
@MainActor @Test func u13EachRegionFoldsAloneAndOnlyItsOwnPreferenceMoves() {
    let prefs = testLayoutPreferences()
    for region in LayoutRegion.collapsibleCases {
        let before = LayoutRegion.allCases.map { prefs.shown($0) }
        prefs.toggle(region)
        let after = LayoutRegion.allCases.map { prefs.shown($0) }
        for (index, other) in LayoutRegion.allCases.enumerated() where other != region {
            #expect(before[index] == after[index], "收放 \(region.rawValue) 改动了 \(other.rawValue)")
        }
        prefs.toggle(region)
    }
}

@MainActor @Test func u13TheTabRowStaysAlwaysVisibleAndMountsNewTerminalMenu() throws {
    let prefs = testLayoutPreferences()
    prefs.set(.tabs, shown: false)
    prefs.set(.tools, shown: false)
    #expect(prefs.shown(.tabs), "标签栏应常驻不可折叠")
    #expect(prefs.shown(.tools), "终端工具栏应常驻不可折叠")

    let page = try repairSource("Views/TerminalPage.swift")
    #expect(page.contains("newTerminalMenu"), "标签栏右侧缺少常驻新建终端菜单")
    #expect(page.contains("accessibilityIdentifier(\"new-terminal-tab\")"))
    #expect(page.contains("accessibilityIdentifier(\"new-terminal-current-host\")"))
    #expect(page.contains("new-terminal-host-"))
    #expect(!page.contains("RegionFoldButton(region: .tabs"))
    #expect(!page.contains("RegionFoldButton(region: .tools"))
}

@MainActor @Test func noNonCollapsibleRegionRendersAFoldButtonInSources() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()      // Agent2SSHNativeTests
        .deletingLastPathComponent()      // Tests
        .deletingLastPathComponent()      // apps/macos
        .appending(path: "Sources/Agent2SSHNative", directoryHint: .isDirectory)
    let forbidden = LayoutRegion.allCases.filter { !$0.isCollapsible }.map { "RegionFoldButton(region: .\($0.rawValue)" }
    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    while let url = enumerator?.nextObject() as? URL {
        guard url.pathExtension == "swift" else { continue }
        let content = try String(contentsOf: url, encoding: .utf8)
        for pattern in forbidden {
            #expect(!content.contains(pattern), "\(url.lastPathComponent) 不应挂载 \(pattern)")
        }
    }
}

@MainActor @Test func u13FoldingTheFilePanelKeepsBothSideToolbarsRemembered() {
    let prefs = testLayoutPreferences()
    prefs.set(.files, shown: false)
    #expect(!prefs.visible(.local) && !prefs.visible(.remote))
    prefs.set(.files, shown: true)
    #expect(prefs.visible(.local) && prefs.visible(.remote))
}

@MainActor @Test func u14EnteringAndLeavingFocusKeepsThreeIndependentCustomisations() {
    let prefs = testLayoutPreferences()
    // standard hides headers, compact hides queue, focus pins files.
    prefs.set(.headers, shown: false)
    prefs.select(.compact)
    prefs.set(.queue, shown: false)
    prefs.select(.focus)
    prefs.set(.files, shown: true)
    #expect(prefs.shown(.files))
    #expect(!prefs.shown(.side) && !prefs.shown(.headers) && !prefs.shown(.queue) && !prefs.shown(.review))
    #expect(prefs.shown(.tabs) && prefs.shown(.tools) && prefs.shown(.nav) && prefs.shown(.foot))
    prefs.leaveFocus()
    #expect(prefs.mode == .compact)
    #expect(prefs.shown(.queue) == false)
    prefs.select(.standard)
    #expect(prefs.shown(.headers) == false)
    // Focus's own customisation survived the round trip.
    prefs.select(.focus)
    #expect(prefs.shown(.files))
}

@MainActor @Test func u17ANarrowWindowNeverOverwritesThePreference() {
    let prefs = testLayoutPreferences()
    prefs.set(.side, shown: true)
    prefs.setWidth(288)
    // A narrow window is a rendering decision; nothing here writes.
    #expect(prefs.shown(.side))
    #expect(prefs.profile.width == 288)
    // An explicit toggle is what commits.
    prefs.set(.side, shown: false)
    #expect(prefs.profile.width == 288, "显式收放不应改动宽度")
}

@MainActor @Test func u18EveryRegionCanBeRestoredAfterAFullFold() {
    let prefs = testLayoutPreferences()
    for region in LayoutRegion.allCases { prefs.set(region, shown: false) }
    #expect(LayoutRegion.collapsibleCases.allSatisfy { !prefs.shown($0) })
    #expect(LayoutRegion.allCases.filter { !$0.isCollapsible }.allSatisfy { prefs.shown($0) })
    // The layout palette can always restore every collapsible region.
    prefs.set(.side, shown: true)
    #expect(prefs.visible(.side))
    prefs.set(.files, shown: true)
    prefs.set(.queue, shown: true)
    #expect(prefs.visible(.queue))
    // And a full restore brings the mode back to its documented default.
    prefs.restoreDefaults()
    #expect(prefs.shown(.nav) && prefs.shown(.files) && !prefs.shown(.review))
}

@MainActor @Test func theModeShortcutsMatchTheDocumentedKeys() {
    #expect(LayoutMode.standard.shortcut == "⌥⌘1")
    #expect(LayoutMode.compact.shortcut == "⌥⌘2")
    #expect(LayoutMode.focus.shortcut == "⌥⌘3")
}

@MainActor @Test func regionTitlesCoverAllSeventeenWithDistinctNames() {
    let titles = LayoutRegion.allCases.map(\.title)
    #expect(titles.count == 17)
    #expect(Set(titles).count == 17, "区域名称必须唯一，读屏标签不能重复")
    // Every collapsible group in the palette is populated.
    for group in LayoutRegion.collapsibleGroups {
        #expect(LayoutRegion.collapsibleCases.contains { $0.group == group }, "分组 \(group) 为空")
    }
}

/// MF02 at the width ladder the card names: 950 / 1100 / 1240 / 1250 / 1260.
/// The terminal must keep a readable width at every one of them, and the
/// approval panel must not sit in the grid beside a docked sidebar below 1250.
@MainActor @Test func mf02TheWidthLadderKeepsTheTerminalReadable() {
    // Widths from the card, plus the app's own 1440 reference.
    for width in [950.0, 1_100.0, 1_240.0, 1_250.0, 1_260.0, 1_440.0] {
        let policy = LayoutWindowPolicy(width: width)
        let sidebar = policy.sidebarVisible(preference: true)
        let docked = policy.approvalDocked(preference: true, sidebarDocked: sidebar)
        let overlay = policy.approvalOverlay(preference: true, sidebarDocked: sidebar)
        // A docked sidebar and a docked approval column are never both present
        // below the documented threshold.
        if sidebar && width < LayoutWindowPolicy.approvalDockWithSidebar {
            #expect(!docked, "宽 \(width) 时侧栏与审批同时停靠")
            #expect(overlay, "宽 \(width) 时审批应改为覆盖层")
        }
        // Only one of the two approval presentations is ever chosen.
        #expect(!(docked && overlay))
    }
}

@MainActor @Test func macFix02QueueRegionIsIndependentOfFilesPanel() throws {
    let prefs = testLayoutPreferences()
    #expect(LayoutRegion.queue.parent == nil)
    prefs.set(.files, shown: false)
    prefs.set(.queue, shown: true)
    #expect(prefs.visible(.queue), "文件面板收起时，传输进度条偏好仍独立可见")
    #expect(prefs.blockedByParent(.queue) == nil)
    let page = try repairSource("Views/TerminalPage.swift")
    #expect(page.contains("standalone-queue-bar"), "TerminalPage 缺少独立紧凑传输进度条")
}

@MainActor @Test func macFix05SearchTemporarilyExpandsFoldedGroupsWithoutMutatingPreference() throws {
    let prefs = testLayoutPreferences()
    prefs.setFoldedGroups(["prod"])
    #expect(!HostDirectory.isSectionExpanded(sectionId: "prod", query: "", foldedGroups: prefs.profile.foldedGroups))
    #expect(HostDirectory.isSectionExpanded(sectionId: "prod", query: "api", foldedGroups: prefs.profile.foldedGroups))
    #expect(prefs.profile.foldedGroups == ["prod"], "搜索展开不得改写持久化折叠偏好")
    #expect(!HostDirectory.isSectionExpanded(sectionId: "prod", query: "", foldedGroups: prefs.profile.foldedGroups))

    let page = try repairSource("Views/TerminalPage.swift")
    #expect(page.contains("switch state {"))
    #expect(page.contains("case .waitingService"))
    #expect(page.contains("case .loading:"))
    #expect(page.contains("case .failed"))
    #expect(page.contains("case .empty:"))
    #expect(page.contains("case .hosts:"))
}
