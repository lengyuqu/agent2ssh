import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1501TerminalTabReorderTests {
    private let profile = Host(name: "poc", host: "192.0.2.1")

    @Test func moveUsesOriginalTargetSlotAndKeepsSelectionAndMRU() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(profile)
        let second = tabs.insert(profile)
        let third = tabs.insert(profile)
        let a = try #require(tabs.containing(first))
        let b = try #require(tabs.containing(second))
        let c = try #require(tabs.containing(third))
        tabs.select(a)

        #expect(tabs.move(a.id, onto: c.id))
        #expect(tabs.tabs.map(\.id) == [b.id, c.id, a.id])
        #expect(tabs.currentTab === a && first.visible && !second.visible && !third.visible)
        #expect(tabs.existing(for: profile) === first)
        #expect(tabs.neighbor(-1) === c)
        #expect(tabs.workDraft()?.active == 2)
        #expect(tabs.move(a.id, onto: b.id))
        #expect(tabs.tabs.map(\.id) == [a.id, b.id, c.id])
        #expect(tabs.moveTarget(for: a.id, by: .left) == nil)
        #expect(tabs.moveTarget(for: c.id, by: .right) == nil)
        #expect(tabs.moveTarget(for: c.id, by: .left) == b.id)
        #expect(tabs.moveTarget(for: a.id, by: .right) == b.id)
        #expect(!tabs.move(a.id, onto: a.id))
        #expect(!tabs.move(a.id, onto: UUID()))
        #expect(!tabs.move(UUID(), onto: c.id))

        tabs.remove(a)
        #expect(tabs.currentTab === c && third.visible)
        #expect(tabs.existing(for: profile) === third)
    }

    @Test func onlyTheOriginStripAndLiveInstanceCanConsumeADrag() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(profile)
        let second = tabs.insert(profile)
        let a = try #require(tabs.containing(first)).id
        let b = try #require(tabs.containing(second)).id
        let instance = UUID()
        let drag = TerminalTabDrag()
        let anotherStrip = TerminalTabDrag()
        let firstNonce = drag.begin(a, instance: instance)
        #expect(!anotherStrip.drop(firstNonce, onto: b, tabs: tabs, instance: instance, presented: true))
        #expect(!drag.drop(firstNonce, onto: b, tabs: tabs, instance: UUID(), presented: true))

        let switched = drag.begin(a, instance: instance)
        #expect(!drag.drop(switched, onto: b, tabs: tabs, instance: instance, presented: false))
        let departed = drag.begin(a, instance: instance)
        drag.cancel()
        #expect(!drag.drop(departed, onto: b, tabs: tabs, instance: instance, presented: true))
        let superseded = drag.begin(a, instance: instance)
        let latest = drag.begin(a, instance: instance)
        #expect(!drag.drop(superseded, onto: b, tabs: tabs, instance: instance, presented: true))
        #expect(tabs.tabs.map(\.id) == [a, b])
        #expect(drag.drop(latest, onto: b, tabs: tabs, instance: instance, presented: true))
        #expect(!drag.drop(latest, onto: b, tabs: tabs, instance: instance, presented: true))
        #expect(tabs.tabs.map(\.id) == [b, a])
        #expect(tabs.current === second)
    }

    @Test func closedTabsAndHiddenPagesInvalidateDrops() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(profile)
        let second = tabs.insert(profile)
        let third = tabs.insert(profile)
        let a = try #require(tabs.containing(first)).id
        let b = try #require(tabs.containing(second)).id
        let c = try #require(tabs.containing(third)).id
        let instance = UUID()
        let drag = TerminalTabDrag()

        let missingTarget = drag.begin(a, instance: instance)
        tabs.remove(second)
        #expect(!drag.drop(missingTarget, onto: b, tabs: tabs, instance: instance, presented: true))
        let hidden = drag.begin(a, instance: instance)
        tabs.displayed = false
        #expect(!drag.drop(hidden, onto: c, tabs: tabs, instance: instance, presented: true))
        tabs.displayed = true
        let missingSource = drag.begin(a, instance: instance)
        tabs.remove(first)
        #expect(!drag.drop(missingSource, onto: c, tabs: tabs, instance: instance, presented: true))
        #expect(tabs.tabs.map(\.id) == [c])
        #expect(tabs.current === third && third.visible)
    }

    @Test func movingSplitTabsRetainsTheirPanesLayoutsAndDrawerModel() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(profile)
        let freePane = try #require(tabs.split(profile, direction: .right))
        let free = try #require(tabs.containing(first))
        free.nickname = "logs"
        guard case .split(let freeSplit) = free.layout else {
            Issue.record("Expected a free split")
            return
        }
        freeSplit.fraction = 0.42

        let second = tabs.insert(profile)
        let fixedPane = try #require(tabs.split(profile, direction: .below))
        let fixed = try #require(tabs.containing(second))
        tabs.selectLayout(.sideBySide, in: fixed)
        guard case .split(let fixedSplit) = fixed.displayLayout else {
            Issue.record("Expected a fixed split")
            return
        }
        fixedSplit.fraction = 0.57
        let freeDraft = free.workDraft
        let fixedDraft = fixed.workDraft
        let drawer = fixedPane.files
        let renderers = tabs.sessions.map { ObjectIdentifier($0.view) }

        #expect(tabs.move(free.id, onto: fixed.id))
        #expect(tabs.tabs.map(\.id) == [fixed.id, free.id])
        #expect(tabs.move(fixed.id, onto: free.id))
        #expect(tabs.tabs[0] === free && tabs.tabs[1] === fixed)
        #expect(tabs.sessions.map { ObjectIdentifier($0.view) } == renderers)
        #expect(free.workDraft == freeDraft && fixed.workDraft == fixedDraft)
        #expect(free.active === freePane && fixed.active === fixedPane)
        #expect(free.sessions.first === first && fixed.sessions.first === second)
        #expect(tabs.current === fixedPane && fixedPane.visible && !freePane.visible)
        #expect(tabs.current?.files === drawer)
        #expect(tabs.sessions.allSatisfy { !$0.isClosed })
    }
}
