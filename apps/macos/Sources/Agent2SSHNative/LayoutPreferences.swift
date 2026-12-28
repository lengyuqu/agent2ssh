import Foundation
import Observation

/// Every chrome region the user can fold independently. The order is the
/// order the layout palette lists them in, grouped by the area it belongs to.
enum LayoutRegion: String, CaseIterable, Identifiable, Sendable {
    case nav, foot
    case side, hosts
    case tabs, tools, headers
    case files, filebar, local, remote, queue
    case review, gate, activity, audit, creds

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nav: L("顶部导航")
        case .foot: L("底部状态栏")
        case .side: L("主机侧栏")
        case .hosts: L("主机工具栏")
        case .tabs: L("标签栏")
        case .tools: L("终端工具栏")
        case .headers: L("分屏标题栏")
        case .files: L("文件面板")
        case .filebar: L("文件总工具栏")
        case .local: L("本机工具栏")
        case .remote: L("远端工具栏")
        case .queue: L("传输进度条")
        case .review: L("审批侧栏")
        case .gate: L("审批工具栏")
        case .activity: L("活动工具栏")
        case .audit: L("审计筛选栏")
        case .creds: L("凭据工具栏")
        }
    }

    /// A child region can only appear while its parent panel is open. The
    /// child keeps its own preference either way: collapsing the parent must
    /// never rewrite what the child remembers.
    var parent: LayoutRegion? {
        switch self {
        case .hosts: .side
        case .filebar, .local, .remote: .files
        case .gate: .review
        default: nil
        }
    }

    /// Shown in the palette as a hint when the parent is collapsed.
    var parentTitle: String? { parent?.title }

    /// Nested inside another region in the palette's own wording.
    var group: String {
        switch self {
        case .nav, .foot: L("窗口")
        case .side, .hosts: L("主机")
        case .tabs, .tools, .headers: L("终端")
        case .files, .filebar, .local, .remote, .queue: L("文件")
        case .review, .gate, .activity, .audit, .creds: L("审阅与管理")
        }
    }

    /// Only large panels/bars stay collapsible; toolbars, navigation, tabs,
    /// footer and filter strips stay always visible so core actions are never hidden.
    var isCollapsible: Bool {
        switch self {
        case .side, .headers, .files, .queue, .review: true
        case .nav, .foot, .hosts, .tabs, .tools, .filebar, .local, .remote,
             .gate, .activity, .audit, .creds: false
        }
    }

    static var collapsibleCases: [LayoutRegion] { allCases.filter(\.isCollapsible) }

    static var collapsibleGroups: [String] {
        groups.filter { group in collapsibleCases.contains { $0.group == group } }
    }

    static var groups: [String] { [L("窗口"), L("主机"), L("终端"), L("文件"), L("审阅与管理")] }
}

enum LayoutMode: String, CaseIterable, Identifiable, Sendable {
    case standard, compact, focus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: L("标准")
        case .compact: L("紧凑")
        case .focus: L("专注")
        }
    }

    var icon: String {
        switch self {
        case .standard: "rectangle.3.group"
        case .compact: "rectangle.compress.vertical"
        case .focus: "arrow.up.left.and.arrow.down.right"
        }
    }

    var hint: String {
        switch self {
        case .standard: L("全称与图标，完整行高，适合找主机与核对")
        case .compact: L("图标优先，行高变矮，适合小屏与多窗格")
        case .focus: L("收起侧栏与辅助面板，专注终端操作")
        }
    }

    /// ⌥⌘1 / 2 / 3
    var shortcut: String { "⌥⌘\(Self.allCases.firstIndex(of: self).map { $0 + 1 } ?? 1)" }
}

/// One mode's remembered layout. Everything here is a user intention, never
/// a rendering result: nothing in the view layer may write back a visibility
/// that was merely computed for the current window width.
struct LayoutProfile: Equatable, Sendable {
    var shown: [LayoutRegion: Bool]
    /// Sidebar width in points, clamped to `LayoutLimits.sidebarWidth`.
    var width: Double
    /// File drawer height as a share of the main area, clamped to
    /// `LayoutLimits.fileHeight`.
    var height: Double
    /// Collapsed host group ids. Group identity is the daemon's stable id,
    /// never the display name.
    var foldedGroups: Set<String>
    var edgePreview: Bool

    static func defaults(for mode: LayoutMode) -> LayoutProfile {
        var shown = [LayoutRegion: Bool]()
        for region in LayoutRegion.allCases {
            if !region.isCollapsible {
                shown[region] = true
                continue
            }
            switch mode {
            case .standard, .compact: shown[region] = region != .review
            case .focus: shown[region] = false
            }
        }
        return LayoutProfile(
            shown: shown,
            width: mode == .compact ? 210 : 246,
            height: mode == .compact ? 0.36 : 0.43,
            foldedGroups: [],
            edgePreview: true
        )
    }

    func shown(_ region: LayoutRegion) -> Bool {
        region.isCollapsible ? (shown[region] ?? false) : true
    }
}

enum LayoutLimits {
    static let sidebarWidth: ClosedRange<Double> = 200...320
    static let fileHeight: ClosedRange<Double> = 0.26...0.60

    static func clampWidth(_ value: Double) -> Double {
        guard value.isFinite else { return LayoutProfile.defaults(for: .standard).width }
        return min(sidebarWidth.upperBound, max(sidebarWidth.lowerBound, value))
    }

    static func clampHeight(_ value: Double) -> Double {
        guard value.isFinite else { return LayoutProfile.defaults(for: .standard).height }
        return min(fileHeight.upperBound, max(fileHeight.lowerBound, value))
    }
}

/// The sidebar's live resize arithmetic, kept out of the view so the drag path
/// itself is testable. `translation` is the pointer's horizontal movement since
/// the drag began, so dragging right widens the sidebar.
enum SidebarResize {
    static func width(base: Double, translation: Double) -> Double {
        LayoutLimits.clampWidth(base + translation)
    }
}

/// Which file columns fit the file area at its current width. The thresholds
/// are the ones in the interaction spec (type ≤ 960, modification time ≤ 760,
/// size < 550), applied to the width the file panel actually has — a narrower
/// window hides a column instead of clipping it.
struct FileColumnBudget: Equatable, Sendable {
    let width: Double

    var showsType: Bool { width > 960 }
    var showsModified: Bool { width > 760 }
    var showsSize: Bool { width >= 550 }
}

/// How the window width changes what is docked, as opposed to what the user
/// asked for. This is the one place the spec's two width rules live, so a view
/// never re-derives them: the sidebar folds for display once the main area
/// would drop below roughly 600 pt, and the approval panel stops docking while
/// the sidebar is open below 1250 pt (or below 990 pt with the sidebar folded)
/// and becomes an overlay instead.
///
/// A width-driven fold is never written back: `LayoutProfile` keeps the user's
/// intention, this type only says how it is rendered at the current width.
struct LayoutWindowPolicy: Equatable, Sendable {
    /// Below this the sidebar is folded for display.
    static let sidebarFoldWidth: Double = 1_010
    /// With the sidebar docked, the approval panel stops docking below this.
    static let approvalDockWithSidebar: Double = 1_250
    /// With the sidebar folded, the approval panel stops docking below this.
    static let approvalDockAlone: Double = 990

    let width: Double

    func sidebarVisible(preference: Bool) -> Bool {
        preference && !narrow
    }

    /// A module shortcut can temporarily reveal a hidden sidebar without
    /// changing the user's pinned layout. A wide window uses the dock instead.
    func sidebarOverlay(preference: Bool, requested: Bool, navigating: Bool) -> Bool {
        narrow && ((preference && requested) || navigating)
    }

    func canDockApproval(sidebarDocked: Bool) -> Bool {
        if width < Self.approvalDockAlone { return false }
        if sidebarDocked && width < Self.approvalDockWithSidebar { return false }
        return true
    }

    /// The approval panel takes a grid column only when there is room for it.
    func approvalDocked(preference: Bool, sidebarDocked: Bool) -> Bool {
        preference && canDockApproval(sidebarDocked: sidebarDocked)
    }

    /// The overlay is only ever opened by the user. A new request updates the
    /// count and never covers the terminal on its own.
    func approvalOverlay(preference: Bool, sidebarDocked: Bool) -> Bool {
        preference && !approvalDocked(preference: preference, sidebarDocked: sidebarDocked)
    }

    /// True while the window is too narrow for a docked sidebar.
    var narrow: Bool { width < Self.sidebarFoldWidth }
}

/// Overlay / auto-open state for the sidebar and approval panels, isolated
/// from the view so every narrow-window transition and mutual-exclusion rule
/// is directly unit-testable.
@MainActor
struct ChromeOverlayState: Equatable, Sendable {
    var autoOpened = false
    var sidebarOverlayRequested = false
    var overlayDismissed = false
    var approvalOverlayForced = false

    mutating func handleNewApprovals(canDockApproval: Bool, approvalDocked: Bool) {
        guard canDockApproval, !approvalDocked else { return }
        autoOpened = true
    }

    mutating func toggleApprovals(layout: LayoutPreferences, canDockApproval: Bool,
                                  approvalOverlayShown: Bool, approvalDocked: Bool) {
        let wasAutoOpened = autoOpened
        autoOpened = false
        if canDockApproval {
            overlayDismissed = false
            approvalOverlayForced = false
            if wasAutoOpened && !layout.shown(.review) {
                return
            }
            layout.toggle(.review)
            return
        }
        if approvalOverlayShown {
            approvalOverlayForced = false
            overlayDismissed = false
            layout.set(.review, shown: false)
        } else {
            overlayDismissed = false
            sidebarOverlayRequested = false
            layout.set(.review, shown: true)
        }
    }

    mutating func dismissApprovalOverlay() {
        autoOpened = false
        approvalOverlayForced = false
        overlayDismissed = true
    }

    mutating func handleDockThresholdChange(canDockApproval: Bool) {
        overlayDismissed = false
        if !canDockApproval {
            autoOpened = false
        }
    }

    mutating func revealSidebarForNavigation(layout: LayoutPreferences, narrow: Bool) {
        if !layout.shown(.side) { layout.set(.side, shown: true) }
        sidebarOverlayRequested = narrow
        if narrow {
            autoOpened = false
            approvalOverlayForced = false
            if layout.visible(.review) {
                overlayDismissed = true
            }
        }
    }

    mutating func revealApprovalsOverlayForNavigation(layout: LayoutPreferences,
                                                      canDockApproval: Bool,
                                                      forceOverlay: Bool) {
        sidebarOverlayRequested = false
        overlayDismissed = false
        if canDockApproval {
            approvalOverlayForced = false
            layout.set(.review, shown: true)
        } else if forceOverlay {
            approvalOverlayForced = true
            autoOpened = false
        } else {
            layout.set(.review, shown: true)
        }
    }
}

/// Why the preferences could not be read or written. Both cases keep the
/// in-memory layout working and surface one honest line in the palette.
enum LayoutPersistenceState: Equatable, Sendable {
    case saved
    case sessionOnly
    case recovered
}

/// Reads and writes the per-user layout document.
@MainActor
protocol LayoutStorage: AnyObject {
    func read() -> Data?
    /// Throws when the store is read-only or full; the caller then keeps the
    /// in-memory value and reports `sessionOnly`.
    func write(_ data: Data) throws
}

/// `UserDefaults` in the app's own domain. Tests inject a suite name so they
/// never touch the real preferences.
@MainActor
final class UserDefaultsLayoutStorage: LayoutStorage {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, key: String = "layout") {
        self.defaults = defaults
        self.key = key
    }

    func read() -> Data? { defaults.data(forKey: key) }

    func write(_ data: Data) throws {
        defaults.set(data, forKey: key)
        guard defaults.data(forKey: key) == data else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: L("无法写入布局偏好。")])
        }
    }
}

/// The whole persisted document: a version, the selected mode, the mode to
/// return to when leaving focus, and one profile per mode.
struct LayoutDocument: Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    var mode: LayoutMode
    var back: LayoutMode
    var profiles: [LayoutMode: LayoutProfile]

    static var fresh: LayoutDocument {
        LayoutDocument(version: currentVersion, mode: .standard, back: .standard,
                       profiles: Dictionary(uniqueKeysWithValues: LayoutMode.allCases.map { ($0, .defaults(for: $0)) }))
    }
}

/// A dictionary keyed by an enum encodes as a flat `[key, value, …]` array by
/// default, which makes the stored document unreadable to a human and fragile
/// to hand-edit. The document is written with plain string keys instead.
extension LayoutDocument: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, mode, back, profiles
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        mode = try container.decodeIfPresent(LayoutMode.self, forKey: .mode) ?? .standard
        back = try container.decodeIfPresent(LayoutMode.self, forKey: .back) ?? .standard
        let raw = try container.decodeIfPresent([String: LayoutProfile].self, forKey: .profiles) ?? [:]
        profiles = [:]
        for (key, value) in raw {
            guard let mode = LayoutMode(rawValue: key) else { continue }
            profiles[mode] = value
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(mode, forKey: .mode)
        try container.encode(back, forKey: .back)
        var raw = [String: LayoutProfile]()
        for (mode, profile) in profiles { raw[mode.rawValue] = profile }
        try container.encode(raw, forKey: .profiles)
    }
}

/// Codable conformance kept explicit so an unknown mode or region id in a
/// newer or corrupted document is dropped instead of failing the whole read.
extension LayoutMode: Codable {}
extension LayoutRegion: Codable {}

extension LayoutProfile: Codable {
    private enum CodingKeys: String, CodingKey {
        case shown, width, height, foldedGroups, edgePreview
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decodeIfPresent([String: Bool].self, forKey: .shown) ?? [:]
        var shown = [LayoutRegion: Bool]()
        for (key, value) in raw {
            guard let region = LayoutRegion(rawValue: key) else { continue }
            shown[region] = value
        }
        self.shown = shown
        width = try container.decodeIfPresent(Double.self, forKey: .width) ?? 246
        height = try container.decodeIfPresent(Double.self, forKey: .height) ?? 0.43
        foldedGroups = Set(try container.decodeIfPresent([String].self, forKey: .foldedGroups) ?? [])
        edgePreview = try container.decodeIfPresent(Bool.self, forKey: .edgePreview) ?? true
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var raw = [String: Bool]()
        for (region, value) in shown { raw[region.rawValue] = value }
        try container.encode(raw, forKey: .shown)
        try container.encode(width, forKey: .width)
        try container.encode(height, forKey: .height)
        try container.encode(foldedGroups.sorted(), forKey: .foldedGroups)
        try container.encode(edgePreview, forKey: .edgePreview)
    }
}

/// The layout half of the workspace state: which mode is selected, which mode
/// to return to, and one profile per mode. Deliberately free of any business
/// content — no host addresses, paths, credentials, sessions, approvals or
/// transfers are ever written here.
@MainActor @Observable
final class LayoutPreferences {
    private(set) var mode: LayoutMode
    private(set) var back: LayoutMode
    private(set) var profiles: [LayoutMode: LayoutProfile]
    private(set) var state: LayoutPersistenceState = .saved
    /// Per-pane header overrides for the current mode's lifetime. A pane id is
    /// dropped when the pane is destroyed and when the global default changes.
    private(set) var paneHeaders: [LayoutMode: [UUID: Bool]] = [:]

    @ObservationIgnored private let storage: any LayoutStorage
    @ObservationIgnored private var loading = false

    var profile: LayoutProfile { profiles[mode] ?? .defaults(for: mode) }

    init(storage: any LayoutStorage) {
        self.storage = storage
        let loaded = Self.load(from: storage)
        mode = loaded.document.mode
        back = loaded.document.back
        profiles = loaded.document.profiles
        state = loaded.state
    }

    convenience init(defaults: UserDefaults) {
        self.init(storage: UserDefaultsLayoutStorage(defaults: defaults))
    }

    /// The app-wide instance. Kept separate from `Workspace` so the window can
    /// read it before the first layout pass.
    static let shared: LayoutPreferences = {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [:])
        return LayoutPreferences(defaults: defaults)
    }()

    // MARK: Reading

    func shown(_ region: LayoutRegion) -> Bool { profile.shown(region) }

    /// Whether the region should be rendered at all: its own preference plus
    /// every ancestor's. Reading this never changes a stored preference.
    func visible(_ region: LayoutRegion) -> Bool {
        var current: LayoutRegion? = region
        while let region = current {
            guard shown(region) else { return false }
            current = region.parent
        }
        return true
    }

    /// A region that is only hidden because its parent is folded. The palette
    /// shows this so a switch never looks broken.
    func blockedByParent(_ region: LayoutRegion) -> LayoutRegion? {
        guard shown(region) else { return nil }
        var current = region.parent
        while let region = current {
            if !shown(region) { return region }
            current = region.parent
        }
        return nil
    }

    func headerShown(for pane: UUID) -> Bool {
        paneHeaders[mode]?[pane] ?? shown(.headers)
    }

    // MARK: Writing

    func select(_ next: LayoutMode) {
        guard next != mode else { return }
        // Only entering focus records a source. Leaving focus is what consumes
        // it, so a standard ⇄ compact switch never rewrites the return path.
        if next == .focus, mode != .focus { back = mode }
        mode = next
        save()
    }

    /// The focus shortcut enters the mode or restores the profile it came from.
    func toggleFocus() {
        if mode == .focus { leaveFocus() }
        else { select(.focus) }
    }

    /// Leaves focus for the mode the user came from. A cold start that never
    /// recorded a source falls back to standard.
    func leaveFocus() {
        guard mode == .focus else { return }
        mode = back == .focus ? .standard : back
        save()
    }

    func set(_ region: LayoutRegion, shown value: Bool) {
        guard region.isCollapsible else { return }
        var profile = self.profile
        guard profile.shown(region) != value else { return }
        profile.shown[region] = value
        profiles[mode] = profile
        // Changing the global header default clears every per-pane exception,
        // which is what makes the switch observable on panes that overrode it.
        if region == .headers { paneHeaders[mode] = [:] }
        save()
    }

    func toggle(_ region: LayoutRegion) { set(region, shown: !shown(region)) }

    func setPaneHeader(_ pane: UUID, shown value: Bool) {
        var overrides = paneHeaders[mode] ?? [:]
        guard value != shown(.headers) else {
            overrides.removeValue(forKey: pane)
            paneHeaders[mode] = overrides.isEmpty ? nil : overrides
            return
        }
        overrides[pane] = value
        paneHeaders[mode] = overrides
    }

    func forgetPane(_ pane: UUID) {
        guard var overrides = paneHeaders[mode], overrides.removeValue(forKey: pane) != nil else { return }
        paneHeaders[mode] = overrides.isEmpty ? nil : overrides
    }

    /// Drops every pane id that no longer exists. A closed pane's exception is
    /// meant to die with the pane, and the dictionaries are kept per mode, so
    /// all modes are pruned — a pane closed while in standard mode must not
    /// leave a stale entry behind for compact.
    func prunePaneHeaders(keeping ids: Set<UUID>) {
        for mode in LayoutMode.allCases {
            guard let overrides = paneHeaders[mode] else { continue }
            let kept = overrides.filter { ids.contains($0.key) }
            guard kept.count != overrides.count else { continue }
            paneHeaders[mode] = kept.isEmpty ? nil : kept
        }
    }

    /// Width and height are committed on drop, not per drag frame, so a
    /// transient squeeze during a live resize never reaches the store.
    func setWidth(_ value: Double) {
        var profile = self.profile
        let clamped = LayoutLimits.clampWidth(value)
        guard profile.width != clamped else { return }
        profile.width = clamped
        profiles[mode] = profile
        save()
    }

    func setHeight(_ value: Double) {
        var profile = self.profile
        let clamped = LayoutLimits.clampHeight(value)
        guard profile.height != clamped else { return }
        profile.height = clamped
        profiles[mode] = profile
        save()
    }

    func setFoldedGroups(_ groups: Set<String>) {
        var profile = self.profile
        guard profile.foldedGroups != groups else { return }
        profile.foldedGroups = groups
        profiles[mode] = profile
        save()
    }

    func toggleGroup(_ id: String) {
        var folded = profile.foldedGroups
        if folded.contains(id) { folded.remove(id) } else { folded.insert(id) }
        setFoldedGroups(folded)
    }

    func setEdgePreview(_ enabled: Bool) {
        var profile = self.profile
        guard profile.edgePreview != enabled else { return }
        profile.edgePreview = enabled
        profiles[mode] = profile
        save()
    }

    /// Restores only the current mode. Other modes, live sessions, transfers
    /// and page state are untouched.
    func restoreDefaults() {
        profiles[mode] = .defaults(for: mode)
        paneHeaders[mode] = nil
        save()
    }

    // MARK: Persistence

    private static func load(from storage: any LayoutStorage) -> (document: LayoutDocument, state: LayoutPersistenceState) {
        guard let data = storage.read() else { return (.fresh, .saved) }
        guard var document = try? JSONDecoder().decode(LayoutDocument.self, from: data) else {
            return (.fresh, .recovered)
        }
        // An older document with the same shape is migrated in place; a newer
        // one is left alone rather than guessed at.
        if document.version > LayoutDocument.currentVersion { return (.fresh, .recovered) }
        document.version = LayoutDocument.currentVersion
        for mode in LayoutMode.allCases {
            let fallback = LayoutProfile.defaults(for: mode)
            guard var profile = document.profiles[mode] else {
                document.profiles[mode] = fallback
                continue
            }
            for region in LayoutRegion.allCases {
                if !region.isCollapsible {
                    profile.shown[region] = true
                } else if profile.shown[region] == nil {
                    profile.shown[region] = fallback.shown(region)
                }
            }
            profile.width = LayoutLimits.clampWidth(profile.width)
            profile.height = LayoutLimits.clampHeight(profile.height)
            document.profiles[mode] = profile
        }
        if !LayoutMode.allCases.contains(document.back) { document.back = .standard }
        return (document, .saved)
    }

    private func save() {
        guard !loading else { return }
        let document = LayoutDocument(version: LayoutDocument.currentVersion, mode: mode, back: back, profiles: profiles)
        do {
            let data = try JSONEncoder().encode(document)
            try storage.write(data)
            state = .saved
        } catch {
            // Keep the in-memory layout and say so, instead of silently
            // pretending the choice will survive a relaunch.
            state = .sessionOnly
        }
    }
}
