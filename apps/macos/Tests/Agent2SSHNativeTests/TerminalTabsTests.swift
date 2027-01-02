import AppKit
import Testing
@testable import Agent2SSHNative

@Test func hostSearchCombinesWordsAcrossFieldsAndPreservesGroupOrder() {
    let hosts = [
        Host(name: "backup", host: "10.0.0.10", group: "dev"),
        Host(name: "db-01", host: "10.0.0.12", user: "alice", tags: ["primary"], group: "prod"),
        Host(name: "db-02", host: "10.0.0.13", group: "prod")
    ]
    let groups = [
        HostGroup(id: "prod", name: "生产", color: "#337755", sortOrder: 0),
        HostGroup(id: "dev", name: "测试", color: "#335577", sortOrder: 1)
    ]
    let all = HostDirectory(hosts: hosts, groups: groups, query: "")
    #expect(all.matches.map(\.name) == ["db-01", "db-02", "backup"])
    #expect(all.move("db-01", by: -1) == "db-01")
    #expect(all.move("db-02", by: 1) == "backup")
    let result = HostDirectory(hosts: hosts, groups: groups, query: " 生产  DB  ALICE primary ")
    #expect(result.target("backup")?.name == "db-01")
    #expect(HostDirectory(hosts: hosts, groups: [], query: "no-match").target("backup") == nil)
    #expect(HostDirectory(hosts: hosts, groups: [], query: "10.0.0.13").target(nil)?.name == "db-02")
}

@MainActor @Test func tabsKeepIndependentIdentityAndReturnToPreviousSelection() {
    let tabs = TerminalTabs()
    let a = Host(name: "a", host: "192.0.2.1")
    let b = Host(name: "b", host: "192.0.2.2")
    let first = tabs.insert(a)
    let second = tabs.insert(a)
    let third = tabs.insert(b)
    #expect(first.id != second.id && first.title != second.title)
    #expect(!first.visible && !second.visible && third.visible)
    #expect(tabs.existing(for: a) === second)
    #expect(tabs.neighbor(1)?.active === first)
    tabs.activate(first)
    #expect(tabs.existing(for: a) === first)
    #expect(tabs.neighbor(-1)?.active === third)
    tabs.displayed = false
    #expect(tabs.live.allSatisfy { !$0.visible })
    tabs.displayed = true
    tabs.remove(second)
    #expect(second.isClosed && tabs.current === first)
    tabs.remove(first)
    #expect(tabs.current === third && third.visible)
    #expect(tabs.existing(for: Host(name: "b", host: "192.0.2.9")) == nil)
    let tab = tabs.currentTab!
    tab.nickname = "日志"
    #expect(tab.title == "b · 日志" && third.host == "b")
    tabs.endAll()
    #expect(third.isClosed && tabs.live.isEmpty)
    let restarted = tabs.insert(b, reopening: third)
    #expect(tabs.sessions.count == 1 && restarted !== third)
    #expect(tabs.currentTab === tab && tab.title == "b · 日志" && restarted.title == third.title)
    tabs.remove(restarted)
    #expect(tabs.current == nil && tabs.sessions.isEmpty)
}

@MainActor @Test func splitFocusHistoryAndReconnectionStayInsideTheirTab() throws {
    let tabs = TerminalTabs()
    let a = Host(name: "a", host: "192.0.2.1")
    let b = Host(name: "b", host: "192.0.2.2")
    let left = tabs.insert(a)
    let tab = try #require(tabs.currentTab)
    tab.nickname = "日志"
    let upper = try #require(tabs.split(a, direction: .right))
    let lower = try #require(tabs.split(b, direction: .below))
    #expect(tabs.tabs.count == 1)
    #expect(tab.sessions.map(\.id) == [left.id, upper.id, lower.id])
    #expect(lower.visible && !left.visible && !upper.visible)
    #expect(tabs.paneNeighbor(1) === left && tabs.paneNeighbor(-1) === upper)
    #expect(!tabs.canSplit(.below))
    tabs.viewport = CGSize(width: 900, height: 600)
    #expect(tabs.canSplit(.below))

    let other = tabs.insert(b)
    #expect(!tabs.focusFromView(lower) && tabs.current === other)
    tabs.select(tab)
    #expect(tabs.current === lower)
    tabs.displayed = false
    #expect(!tabs.focusFromView(left))
    #expect(tabs.sessions.allSatisfy { !$0.visible })
    tabs.displayed = true
    #expect(tabs.focusFromView(upper) && upper.visible && !lower.visible)

    upper.close()
    let replacement = tabs.insert(a, reopening: upper)
    #expect(tab.sessions.map(\.id) == [left.id, replacement.id, lower.id])
    #expect(tabs.current === replacement && replacement.title == upper.title)
    tabs.remove(left)
    tabs.remove(replacement)
    #expect(tabs.current === lower && tab.active.host == "b" && tab.title == "b · 日志")
    #expect(tab.address == b.address && tab.sessions.count == 1)
    #expect(tab.originHost == "a" && tab.originNumber == 1)
    let newA = tabs.insert(a)
    #expect(newA.number == 2)
    tabs.select(tab)
    tabs.remove(tab)
    #expect(lower.isClosed && tabs.current === newA && newA.visible)
}

@MainActor @Test func dividerStopsAtPaneMinimaAndSurvivesClosingAnotherPane() throws {
    let tabs = TerminalTabs()
    let host = Host(name: "a", host: "192.0.2.1")
    let left = tabs.insert(host)
    let middle = try #require(tabs.split(host, direction: .right))
    let upperRight = try #require(tabs.split(host, direction: .right))
    let lowerRight = try #require(tabs.split(host, direction: .below))
    let tab = try #require(tabs.currentTab)
    #expect(!tabs.canSplit(.right))
    let bounds = CGRect(x: 0, y: 0, width: 800, height: 400)
    func place() -> TerminalPlacement {
        var placement = TerminalPlacement()
        tab.layout.place(in: bounds, into: &placement)
        return placement
    }
    let initial = place()
    let vertical = try #require(initial.dividers.first { $0.split.direction == .below })
    vertical.move(to: 500)
    let dragged = place()
    let bottomFrame = try #require(dragged.panes.first { $0.pane === lowerRight }).frame
    #expect(bottomFrame.height == TerminalLayout.paneMinimum.height)
    #expect(bottomFrame.maxY == bounds.maxY)
    let rightSplit = try #require(dragged.dividers.first { $0.id == vertical.id })

    tabs.remove(left)
    let recovered = place()
    #expect(recovered.panes.map(\.id) == [middle.id, upperRight.id, lowerRight.id])
    #expect(recovered.dividers.contains { $0.id == rightSplit.id && $0.position == rightSplit.position })
    #expect(recovered.panes.allSatisfy { bounds.contains($0.frame) })
}

@MainActor @Test func macFix05SplitHeaderHoverNeverResizesPaneOrPTY() throws {
    let source = try repairSource("Views/TerminalSplitView.swift")
    let declaration = try #require(source.range(of: "private var headerShown: Bool {"))
    let condition = source[declaration.upperBound...].prefix(while: { $0 != "}" })
    #expect(condition.contains("grouped") && condition.contains("layout.mode != .focus"))
    #expect(condition.contains("layout.headerShown(for: session.id)"))
    #expect(!condition.contains("hovering"), "悬停不能改变分屏标题及终端高度")
    #expect(source.contains(".overlay(alignment: .topTrailing)"))
    #expect(source.contains("pane-hover-capsule-"))
    #expect(source.contains("close-pane-\\(session.host)-\\(session.number)"))
    #expect(source.contains(".allowsHitTesting(hovering)"))
}

@MainActor @Test func closingTheActiveRestoredTabKeepsASelectedTab() throws {
    let host = Host(name: "a", host: "192.0.2.1")
    let seed = TerminalTabs()
    _ = seed.insert(host)
    _ = seed.insert(host)
    let draft = try #require(seed.workDraft())
    seed.endAll()

    let tabs = TerminalTabs()
    #expect(tabs.restoreWorkDraft(draft))
    let restoredA = try #require(tabs.tabs.first)
    let restoredB = try #require(tabs.tabs.last)
    #expect(tabs.currentTab === restoredB)

    tabs.remove(restoredB)

    #expect(tabs.currentTab === restoredA, "closing the active tab must select the remaining restored tab")
    #expect(tabs.workDraft()?.tabs.count == 1, "recovery draft must still cover the remaining tab")
    tabs.endAll()
}
