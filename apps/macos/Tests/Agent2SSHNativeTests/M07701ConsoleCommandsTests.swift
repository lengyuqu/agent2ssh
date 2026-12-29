import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07701ConsoleCommandsTests {
    private let host = Host(name: "edge", host: "192.0.2.1")

    @Test func emptyAndLongTabLists() throws {
        let tabs = TerminalTabs()
        let empty = ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true)
        #expect(empty.entries.isEmpty)
        #expect(empty.paneCount == 0)

        for _ in 0..<11 { tabs.insert(host) }
        let menu = ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true)
        #expect(menu.entries.count == 11)
        #expect(menu.entries.filter { $0.shortcut != nil }.count == 9)
        #expect(menu.entries[0].shortcut?.key == "1")
        #expect(menu.entries[8].shortcut?.key == "9")
        #expect(menu.entries[9].shortcut == nil)
        #expect(menu.entries.filter(\.isSelected).map(\.id) == [tabs.tabs[10].id])
    }

    @Test func equalTitlesAndReorderRetainIdentityAndUpdateShortcutSlots() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(host)
        let second = tabs.insert(host)
        let left = try #require(tabs.containing(first))
        let right = try #require(tabs.containing(second))
        left.nickname = "2"
        let initial = ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true)
        #expect(initial.entries[0].title == left.title)
        #expect(initial.entries[0].title == initial.entries[1].title)
        #expect(initial.entries[1].isSelected)

        #expect(tabs.move(left.id, onto: right.id))
        let reordered = ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true)
        #expect(reordered.entries[0].id == right.id)
        #expect(reordered.entries[0].isSelected)
        #expect(reordered.entries[0].shortcut?.key == "1")
        let retained = try #require(ConsoleTabMenu.currentIndex(of: initial.entries[0].id, in: tabs))
        tabs.select(tabs.tabs[retained])
        #expect(tabs.currentTab === left)
        #expect(ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true).entries[1].isSelected)

        tabs.remove(left)
        #expect(ConsoleTabMenu.currentIndex(of: initial.entries[0].id, in: tabs) == nil)
        #expect(tabs.currentTab === right)
    }

    @Test func countsPanesInTheDisplayedTabOnly() throws {
        let tabs = TerminalTabs()
        tabs.viewport = CGSize(width: 1200, height: 800)
        let first = tabs.insert(host)
        let splitTab = try #require(tabs.containing(first))
        _ = try #require(tabs.split(host, direction: .right))
        let split = ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true)
        #expect(split.entries.count == 1)
        #expect(split.entries.first?.id == splitTab.id)
        #expect(split.paneCount == 2)
        #expect(ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: false).paneCount == 0)

        tabs.insert(host)
        #expect(ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true).paneCount == 1)
        tabs.displayed = false
        #expect(ConsoleTabMenu(tabs: tabs, terminalPageDisplayed: true).paneCount == 0)
    }

    @Test func auxiliaryWindowCannotUseMainWindowCommands() {
        _ = NSApplication.shared
        let main = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        let auxiliary = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)

        #expect(ConsoleMenuWindowFocus.ownsCommands(window: main, keyWindow: main))
        #expect(!ConsoleMenuWindowFocus.ownsCommands(window: main, keyWindow: auxiliary))
        #expect(!ConsoleMenuWindowFocus.ownsCommands(window: main, keyWindow: nil))
        #expect(!ConsoleMenuWindowFocus.ownsCommands(window: nil, keyWindow: auxiliary))
        #expect(!ConsoleMenuWindowFocus.ownsCommands(window: nil, keyWindow: nil))
    }
}
