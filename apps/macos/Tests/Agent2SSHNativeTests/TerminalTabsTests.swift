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
    #expect(tabs.neighbor(1) === first)
    tabs.activate(first)
    #expect(tabs.existing(for: a) === first)
    #expect(tabs.neighbor(-1) === third)
    tabs.displayed = false
    #expect(tabs.live.allSatisfy { !$0.visible })
    tabs.displayed = true
    tabs.remove(second)
    #expect(second.isClosed && tabs.current === first)
    tabs.remove(first)
    #expect(tabs.current === third && third.visible)
    #expect(tabs.existing(for: Host(name: "b", host: "192.0.2.9")) == nil)
    third.nickname = "日志"
    #expect(third.title == "b · 日志" && third.host == "b")
    tabs.endAll()
    #expect(third.isClosed && tabs.live.isEmpty)
    let restarted = tabs.insert(b, reopening: third)
    #expect(tabs.sessions.count == 1 && restarted !== third)
    #expect(restarted.title == third.title)
    tabs.remove(restarted)
    #expect(tabs.current == nil && tabs.sessions.isEmpty)
}
