import Foundation
import Observation

/// Only the active pane in the displayed tab receives user input.
@MainActor @Observable
final class TerminalTabs {
    private(set) var tabs: [TerminalTab] = []
    private(set) var currentTab: TerminalTab?
    private var recentTabs: [UUID] = []
    private var recentPanes: [UUID] = []
    var viewport = CGSize(width: 445, height: 215)
    var current: TerminalSession? { currentTab?.active }
    var sessions: [TerminalSession] { tabs.flatMap(\.sessions) }
    var live: [TerminalSession] { sessions.filter { !$0.isClosed } }
    var displayed = true {
        didSet {
            if oldValue != displayed { current?.visible = displayed }
        }
    }

    func existing(for profile: Host) -> TerminalSession? {
        let candidates = live
        return recentPanes.lazy.compactMap { id in
            candidates.first { $0.id == id && $0.matches(profile) }
        }.first
    }

    @discardableResult
    func insert(_ profile: Host, reopening old: TerminalSession? = nil) -> TerminalSession {
        if let old, old.isClosed, old.matches(profile), let tab = containing(old) {
            let pane = TerminalSession(profile: profile, number: old.number)
            recentPanes.removeAll { $0 == old.id }
            tab.replace(old, with: .pane(pane))
            activate(pane, in: tab)
            return pane
        }
        let pane = makePane(for: profile)
        let tab = TerminalTab(pane)
        tabs.append(tab)
        activate(pane, in: tab)
        return pane
    }

    func canSplit(_ direction: TerminalSplitDirection) -> Bool {
        currentTab?.canSplit(direction, in: viewport) == true
    }

    func split(_ profile: Host, direction: TerminalSplitDirection) -> TerminalSession? {
        guard let tab = currentTab, canSplit(direction) else { return nil }
        let source = tab.active
        let pane = makePane(for: profile)
        tab.replace(source, with: .split(TerminalSplit(direction, .pane(source), .pane(pane))))
        activate(pane, in: tab)
        return pane
    }

    private func makePane(for profile: Host) -> TerminalSession {
        let tabNumbers = tabs.filter { $0.originHost == profile.name }.map(\.originNumber)
        let paneNumbers = sessions.filter { $0.host == profile.name }.map(\.number)
        return TerminalSession(profile: profile, number: ((tabNumbers + paneNumbers).max() ?? 0) + 1)
    }

    func containing(_ session: TerminalSession) -> TerminalTab? {
        tabs.first { $0.sessions.contains { $0 === session } }
    }

    func activate(_ session: TerminalSession) {
        guard let tab = containing(session) else { return }
        activate(session, in: tab)
    }

    func select(_ tab: TerminalTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        activate(tab.active, in: tab)
    }

    /// The callback from an AppKit terminal must never switch tabs or pages.
    func focusFromView(_ session: TerminalSession) -> Bool {
        guard displayed, let tab = currentTab, tab.sessions.contains(where: { $0 === session }) else { return false }
        activate(session, in: tab, focus: false)
        return true
    }

    private func activate(_ session: TerminalSession, in tab: TerminalTab, focus: Bool = true) {
        if current !== session {
            current?.visible = false
            currentTab = tab
            tab.active = session
            recentTabs.removeAll { $0 == tab.id }
            recentTabs.insert(tab.id, at: 0)
            recentPanes.removeAll { $0 == session.id }
            recentPanes.insert(session.id, at: 0)
        }
        session.visible = displayed
        if focus { session.focus() }
    }

    func neighbor(_ offset: Int) -> TerminalTab? {
        guard let index = tabs.firstIndex(where: { $0 === currentTab }) else { return nil }
        return tabs[(index + tabs.count + offset % tabs.count) % tabs.count]
    }

    func paneNeighbor(_ offset: Int) -> TerminalSession? {
        guard let tab = currentTab else { return nil }
        let panes = tab.sessions
        guard let index = panes.firstIndex(where: { $0 === tab.active }) else { return nil }
        return panes[(index + panes.count + offset % panes.count) % panes.count]
    }

    func remove(_ session: TerminalSession) {
        guard let tab = containing(session) else { return }
        guard let layout = tab.layout.removing(session) else { remove(tab); return }
        session.close()
        recentPanes.removeAll { $0 == session.id }
        tab.layout = layout
        if tab.active === session {
            let remaining = tab.sessions
            let next = recentPanes.lazy.compactMap { id in remaining.first { $0.id == id } }.first ?? remaining[0]
            if tab === currentTab { activate(next, in: tab) }
            else { tab.active = next }
        }
    }

    func remove(_ tab: TerminalTab) {
        guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
        let ids = Set(tab.sessions.map(\.id))
        for pane in tab.sessions { pane.close() }
        recentPanes.removeAll { ids.contains($0) }
        recentTabs.removeAll { $0 == tab.id }
        tabs.remove(at: index)
        guard currentTab === tab else { return }
        currentTab = nil
        if let previous = tabs.first(where: { $0.id == recentTabs.first }) { select(previous) }
    }

    func endAll() {
        for session in sessions { session.close() }
    }
}

@MainActor @Observable
final class TerminalTab: Identifiable {
    let id = UUID()
    let originHost: String
    let originNumber: Int
    var address: String { active.address }
    var defaultTitle: String { active.title }
    var nickname = ""
    var title: String { nickname.isEmpty ? defaultTitle : "\(defaultTitle) · \(nickname)" }
    var layout: TerminalLayout
    var active: TerminalSession
    var sessions: [TerminalSession] { layout.sessions }

    init(_ session: TerminalSession) {
        originHost = session.host
        originNumber = session.number
        active = session
        layout = .pane(session)
    }

    func canSplit(_ direction: TerminalSplitDirection, in viewport: CGSize) -> Bool {
        let required = layout.minimumSize(splitting: active, direction: direction)
        return required.width <= viewport.width && required.height <= viewport.height
    }

    func replace(_ session: TerminalSession, with replacement: TerminalLayout) {
        layout = layout.replacing(session, with: replacement)
    }
}
