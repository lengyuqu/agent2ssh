import Foundation
import Observation

/// Only the active pane in the displayed tab receives user input.
@MainActor @Observable
final class TerminalTabs {
    private(set) var tabs: [TerminalTab] = []
    private(set) var currentTab: TerminalTab?
    private var recentTabs: [UUID] = []
    private var recentPanes: [UUID] = []
    @ObservationIgnored private weak var quickPane: TerminalSession?
    var viewport = CGSize(width: 445, height: 215)
    var current: TerminalSession? { currentTab?.active }
    var sessions: [TerminalSession] { tabs.flatMap(\.sessions) }
    var live: [TerminalSession] { sessions.filter { !$0.isClosed } }
    var displayed = true {
        didSet {
            if oldValue != displayed { current?.visible = displayed }
        }
    }

    func existing(for profile: Host, matching: @escaping (TerminalSession) -> Bool = { _ in true }) -> TerminalSession? {
        let candidates = live
        return recentPanes.lazy.compactMap { id in
            candidates.first { $0.id == id && $0.matches(profile) && matching($0) }
        }.first
    }

    @discardableResult
    func insert(_ profile: Host, reopening old: TerminalSession? = nil,
                directoryRoute: String? = nil) -> TerminalSession {
        if let old, old.isClosed, old.matches(profile), let tab = containing(old) {
            let resume = directoryRoute != nil && old.recoveryRouteDigest == directoryRoute
                && old.files.directoryRun.map { $0.remaining > 0 } == true
            let pane = TerminalSession(profile: profile, number: old.number, files: resume ? old.files : nil)
            recentPanes.removeAll { $0 == old.id }
            tab.replace(old, with: .pane(pane))
            tab.reveal(pane, replacing: old)
            activate(pane, in: tab)
            return pane
        }
        let pane = makePane(for: profile)
        appendTab(for: pane)
        return pane
    }

    func openLocal(environmentID: String? = nil, reopening old: TerminalSession? = nil,
                   split direction: TerminalSplitDirection? = nil) -> TerminalSession? {
        if let old {
            guard let id = old.localEnvironmentID, environmentID == nil || environmentID == id,
                  old.isClosed, let tab = containing(old) else { return nil }
            let pane = TerminalSession(target: old.target, number: old.number)
            recentPanes.removeAll { $0 == old.id }
            tab.replace(old, with: .pane(pane))
            tab.reveal(pane, replacing: old)
            activate(pane, in: tab)
            return pane
        }
        let inheritedID = direction == nil ? nil : current?.localEnvironmentID
        let id = environmentID ?? inheritedID ?? "local"
        guard LocalEnvironment.isTerminalID(id) else { return nil }
        let pane = TerminalSession(target: .localShell(id), number: nextNumber(for: id))
        if let direction {
            guard let tab = currentTab, canSplit(direction) else { return nil }
            tab.replace(tab.active, with: .split(TerminalSplit(direction, .pane(tab.active), .pane(pane))))
            activate(pane, in: tab)
        } else {
            appendTab(for: pane)
        }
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

    func makeQuickTerminal(for profile: Host) -> TerminalSession {
        let pane = makePane(for: profile)
        quickPane = pane
        return pane
    }

    private func makePane(for profile: Host) -> TerminalSession {
        TerminalSession(profile: profile, number: nextNumber(for: profile.name))
    }

    private func nextNumber(for name: String) -> Int {
        let tabNumbers = tabs.filter { $0.originHost == name }.map(\.originNumber)
        let paneNumbers = sessions.filter { $0.host == name }.map(\.number)
        let quickNumbers = quickPane.flatMap { $0.host == name ? [$0.number] : nil } ?? []
        return ((tabNumbers + paneNumbers + quickNumbers).max() ?? 0) + 1
    }

    private func appendTab(for pane: TerminalSession) {
        let tab = TerminalTab(pane)
        tabs.append(tab)
        activate(pane, in: tab)
    }

    /// The caller has already released the old host view. Only the layout
    /// changes here. The session keeps its renderer and daemon attachment.
    func adoptQuickTerminal(_ session: TerminalSession) {
        precondition(quickPane === session && containing(session) == nil)
        quickPane = nil
        appendTab(for: session)
    }

    func containing(_ session: TerminalSession) -> TerminalTab? {
        tabs.first { $0.sessions.contains { $0 === session } }
    }

    func activate(_ session: TerminalSession) {
        guard let tab = containing(session) else { return }
        tab.reveal(session)
        activate(session, in: tab)
    }

    func select(_ tab: TerminalTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        activate(tab.active, in: tab)
    }

    /// Place the source at the target's original index, preserving both tabs and their panes.
    @discardableResult
    func move(_ source: UUID, onto target: UUID) -> Bool {
        guard displayed, source != target,
              let from = tabs.firstIndex(where: { $0.id == source }),
              let to = tabs.firstIndex(where: { $0.id == target }) else { return false }
        var reordered = tabs
        let tab = reordered.remove(at: from)
        reordered.insert(tab, at: to)
        tabs = reordered
        return true
    }

    func moveTarget(for source: UUID, by direction: TerminalTabMoveDirection) -> UUID? {
        guard let index = tabs.firstIndex(where: { $0.id == source }) else { return nil }
        let target = index + direction.rawValue
        return tabs.indices.contains(target) ? tabs[target].id : nil
    }

    /// The callback from an AppKit terminal must never switch tabs or pages.
    func focusFromView(_ session: TerminalSession) -> Bool {
        guard displayed, let tab = currentTab, tab.visibleSessions.contains(where: { $0 === session }) else {
            return false
        }
        activate(session, in: tab, focus: false)
        return true
    }

    func selectLayout(_ preset: TerminalLayoutPreset?, in tab: TerminalTab) {
        guard displayed, currentTab === tab, tab.preset != preset,
              preset.map({ tab.fits($0, in: viewport) }) ?? true else { return }
        tab.apply(preset)
    }

    /// Each session has a single owner and a single terminal view. Moving a
    /// session between tabs transfers ownership without closing that view.
    @discardableResult
    func assign(_ session: TerminalSession?, to slot: Int, in tab: TerminalTab) -> Bool {
        guard displayed, currentTab === tab, tab.slots.indices.contains(slot) else { return false }
        if let session {
            guard let source = containing(session) else { return false }
            if source !== tab {
                detach(session, from: source)
                tab.adopt(session)
            }
            tab.assign(session, to: slot)
            activate(session, in: tab)
        } else {
            guard let previous = tab.slots[slot], tab.visibleSessions.count > 1 else { return false }
            tab.assign(nil, to: slot)
            if current === previous, let next = tab.visibleSessions.first {
                activate(next, in: tab)
            }
        }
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
        let panes = tab.visibleSessions
        guard let index = panes.firstIndex(where: { $0 === tab.active }) else { return nil }
        return panes[(index + panes.count + offset % panes.count) % panes.count]
    }

    func remove(_ session: TerminalSession) {
        guard let tab = containing(session) else { return }
        session.close()
        recentPanes.removeAll { $0 == session.id }
        detach(session, from: tab)
    }

    private func detach(_ session: TerminalSession, from tab: TerminalTab) {
        guard let layout = tab.layout.removing(session) else {
            removeEmptyTab(tab)
            return
        }
        tab.layout = layout
        tab.clear(session)
        guard tab.active === session else { return }
        let remaining = tab.visibleSessions.isEmpty ? tab.sessions : tab.visibleSessions
        guard let next = recentPanes.lazy.compactMap({ id in remaining.first { $0.id == id } }).first
                ?? remaining.first else { return }
        tab.reveal(next)
        if tab === currentTab { activate(next, in: tab) }
        else { tab.active = next }
    }

    func remove(_ tab: TerminalTab) {
        guard tabs.contains(where: { $0 === tab }) else { return }
        let ids = Set(tab.sessions.map(\.id))
        for pane in tab.sessions { pane.close() }
        recentPanes.removeAll { ids.contains($0) }
        removeEmptyTab(tab)
    }

    private func removeEmptyTab(_ tab: TerminalTab) {
        let removedIndex = tabs.firstIndex { $0 === tab }
        recentTabs.removeAll { $0 == tab.id }
        tabs.removeAll { $0 === tab }
        guard currentTab === tab else { return }
        currentTab = nil
        if let previous = tabs.first(where: { $0.id == recentTabs.first }) {
            select(previous)
        } else if !tabs.isEmpty {
            // recentTabs only lists tabs activated this run (a restore selects
            // just the active tab), so history can be empty while tabs remain.
            // Fall back to the neighbour at the removed slot's position rather
            // than leaving currentTab nil while tabs are still open.
            let neighborIndex = min(max(removedIndex ?? 0, 0), tabs.count - 1)
            select(tabs[neighborIndex])
        }
    }

    func endAll() {
        for session in sessions { session.close() }
    }
}

enum TerminalTabMoveDirection: Int, CaseIterable {
    case left = -1
    case right = 1
}

/// Each rendered tab strip owns its drag state. The pointer gesture carries a
/// nonce, so another strip cannot apply the drop, even over the same workspace.
@MainActor
final class TerminalTabDrag {
    private var pending: (nonce: Data, source: UUID, instance: UUID)?

    func begin(_ source: UUID, instance: UUID) -> Data {
        let nonce = Data(UUID().uuidString.utf8)
        pending = (nonce, source, instance)
        return nonce
    }

    func cancel() {
        pending = nil
    }

    @discardableResult
    func drop(_ nonce: Data, onto target: UUID, tabs: TerminalTabs, instance: UUID, presented: Bool) -> Bool {
        guard let pending, pending.nonce == nonce else { return false }
        cancel()
        guard presented, pending.instance == instance else { return false }
        return tabs.move(pending.source, onto: target)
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
    var stripTitle: String { nickname.isEmpty ? active.displayHost : "\(active.displayHost) · \(nickname)" }
    var layout: TerminalLayout
    var active: TerminalSession
    var sessions: [TerminalSession] { layout.sessions }
    private(set) var preset: TerminalLayoutPreset?
    private(set) var slots: [TerminalSession?] = []
    private var presetLayouts: [TerminalLayoutPreset: TerminalLayout] = [:]
    var displayLayout: TerminalLayout { preset.flatMap { presetLayouts[$0] } ?? layout }
    var visibleSessions: [TerminalSession] { preset == nil ? sessions : slots.compactMap { $0 } }
    var hiddenSessions: [TerminalSession] {
        guard preset != nil else { return [] }
        return sessions.filter { session in !slots.contains { $0 === session } }
    }
    var displayedPaneCount: Int { preset?.capacity ?? sessions.count }
    var hasMultipleSlots: Bool { displayedPaneCount > 1 }
    var hasUnreadOutput: Bool { sessions.contains(where: \.hasNewOutput) }

    init(_ session: TerminalSession, originHost: String? = nil, originNumber: Int? = nil) {
        self.originHost = originHost ?? session.host
        self.originNumber = originNumber ?? session.number
        active = session
        layout = .pane(session)
    }

    func canSplit(_ direction: TerminalSplitDirection, in viewport: CGSize) -> Bool {
        guard preset == nil else { return false }
        let required = layout.minimumSize(splitting: active, direction: direction)
        return required.width <= viewport.width && required.height <= viewport.height
    }

    func fits(_ preset: TerminalLayoutPreset, in viewport: CGSize) -> Bool {
        let required = (presetLayouts[preset] ?? preset.makeLayout()).minimumSize()
        return required.width <= viewport.width && required.height <= viewport.height
    }

    func apply(_ next: TerminalLayoutPreset?) {
        guard let next else {
            preset = nil
            slots = []
            return
        }
        let candidates = visibleSessions + hiddenSessions
        var visible = Array(candidates.prefix(next.capacity))
        if !visible.contains(where: { $0 === active }), !visible.isEmpty {
            visible[visible.count - 1] = active
        }
        if presetLayouts[next] == nil { presetLayouts[next] = next.makeLayout() }
        slots = visible.map(Optional.some)
            + Array(repeating: nil, count: next.capacity - visible.count)
        preset = next
    }

    func reveal(_ session: TerminalSession, replacing old: TerminalSession? = nil) {
        guard preset != nil, !slots.contains(where: { $0 === session }) else { return }
        let replaced = old.flatMap { old in slots.firstIndex { $0 === old } }
        let index = replaced ?? slots.firstIndex { $0 == nil } ?? slots.firstIndex { $0 === active }
        if let index { assign(session, to: index) }
    }

    func assign(_ session: TerminalSession?, to index: Int) {
        let previous = slots[index]
        if let session, let source = slots.firstIndex(where: { $0 === session }), source != index {
            slots[source] = previous
        }
        slots[index] = session
    }

    func clear(_ session: TerminalSession) {
        if let index = slots.firstIndex(where: { $0 === session }) { slots[index] = nil }
    }

    func adopt(_ session: TerminalSession) {
        replace(active, with: .split(TerminalSplit(.right, .pane(active), .pane(session))))
    }

    func replace(_ session: TerminalSession, with replacement: TerminalLayout) {
        layout = layout.replacing(session, with: replacement)
    }
}

extension TerminalTabs {
    func workDraft() -> TerminalWorkDraft? {
        guard let index = tabs.firstIndex(where: { $0 === currentTab }) else { return nil }
        return TerminalWorkDraft(tabs: tabs.map(\.workDraft), active: index)
    }

    @discardableResult
    func restoreWorkDraft(_ draft: TerminalWorkDraft) -> Bool {
        guard tabs.isEmpty, (try? draft.validate()) != nil else { return false }
        tabs = draft.tabs.map { TerminalTab(workDraft: $0) }
        for tab in tabs { tab.sessions.forEach { $0.visible = false } }
        activate(tabs[draft.active].active, in: tabs[draft.active], focus: false)
        return true
    }

    func replaceRecoveredPane(_ old: TerminalSession, with profile: Host) -> TerminalSession? {
        guard old.recoveryIntent != nil, old.sshHost == profile.name, let tab = containing(old) else { return nil }
        let pane = TerminalSession(profile: profile, number: old.number)
        recentPanes.removeAll { $0 == old.id }
        tab.replace(old, with: .pane(pane))
        tab.reveal(pane, replacing: old)
        activate(pane, in: tab)
        return pane
    }
}

extension TerminalTab {
    var workDraft: TerminalWorkDraft.Tab {
        let panes = sessions
        return .init(nickname: nickname, originHost: originHost, originNumber: originNumber,
                     panes: panes.map { .init(host: $0.host, number: $0.number, route: $0.recoveryRouteDigest, remoteInstance: $0.recoveryRemoteInstance,
                                          localShell: $0.isLocalShell ? true : nil) },
                     tree: layout.workTree(panes: panes), active: panes.firstIndex { $0 === active } ?? 0,
                     preset: preset?.rawValue,
                     slots: slots.map { pane in panes.firstIndex { $0 === pane } },
                     presetRatios: Dictionary(uniqueKeysWithValues: presetLayouts.map { ($0.rawValue, $1.workRatios) }))
    }

    convenience init(workDraft draft: TerminalWorkDraft.Tab) {
        let panes = draft.panes.map { TerminalSession(recovery: $0) }
        self.init(panes[draft.active], originHost: draft.originHost, originNumber: draft.originNumber)
        nickname = draft.nickname
        layout = Self.restoreTree(draft.tree, panes: panes)
        preset = draft.preset.flatMap(TerminalLayoutPreset.init(rawValue:))
        slots = draft.slots.map { $0.map { panes[$0] } }
        for style in TerminalLayoutPreset.allCases {
            guard let values = draft.presetRatios[style.rawValue] else { continue }
            let tree = style.makeLayout()
            for (split, fraction) in zip(tree.workSplits, values) { split.fraction = fraction }
            presetLayouts[style] = tree
        }
        if let preset, presetLayouts[preset] == nil { presetLayouts[preset] = preset.makeLayout() }
    }

    private static func restoreTree(_ tree: TerminalWorkDraft.Tree, panes: [TerminalSession]) -> TerminalLayout {
        switch tree {
        case .pane(let index): return .pane(panes[index])
        case .split(let right, let fraction, let first, let second):
            let split = TerminalSplit(right ? .right : .below, restoreTree(first, panes: panes),
                                      restoreTree(second, panes: panes))
            split.fraction = fraction
            return .split(split)
        }
    }
}

private extension TerminalLayout {
    var workSplits: [TerminalSplit] {
        switch self {
        case .split(let split): [split] + split.first.workSplits + split.second.workSplits
        case .pane, .slot: []
        }
    }

    var workRatios: [Double] { workSplits.map { $0.fraction } }

    func workTree(panes: [TerminalSession]) -> TerminalWorkDraft.Tree {
        switch self {
        case .pane(let pane): .pane(panes.firstIndex { $0 === pane } ?? 0)
        case .split(let split):
            .split(right: split.direction == .right, fraction: split.fraction,
                   first: split.first.workTree(panes: panes), second: split.second.workTree(panes: panes))
        case .slot: .pane(-1)
        }
    }
}
