import AppKit
import SwiftUI

/// Module IDs and ordering match src/nav.ts. Native windows resolve each
/// destination through the routes available on their own workspace.
enum NavigationModule: String, CaseIterable, Identifiable {
    case approvals, dashboard, terminal, execute, hosts
    case files = "files-sessions"
    case tunnels, audit, activity, topology, proxies, recordings, keys, sync, config, containers
    case residentSessions = "resident-sessions"

    var id: String { rawValue }

    static let shortcuts: [Self] = [
        .approvals, .dashboard, .terminal, .execute, .hosts, .files, .tunnels, .audit, .activity,
    ]

    var shortcut: Int? { Self.shortcuts.firstIndex(of: self).map { $0 + 1 } }
    var shortcutHint: String? { shortcut.map { "⌃⌘\($0)" } }

    var title: String {
        switch self {
        case .approvals: L("审批")
        case .dashboard: L("概览")
        case .terminal: L("终端")
        case .execute: L("执行")
        case .hosts: L("主机")
        case .files: L("文件管理")
        case .tunnels: L("隧道")
        case .audit: L("审计")
        case .activity: L("活动")
        case .topology: L("连接拓扑")
        case .proxies: L("代理")
        case .recordings: L("录制")
        case .keys: L("SSH 密钥")
        case .sync: L("同步")
        case .config: L("配置快照")
        case .containers: L("容器")
        case .residentSessions: L("常驻 Shell")
        }
    }

    var icon: String {
        switch self {
        case .approvals: "checkmark.shield"
        case .dashboard: "square.grid.2x2"
        case .terminal: "terminal"
        case .execute: "play.rectangle"
        case .hosts: "server.rack"
        case .files: "folder"
        case .tunnels: "arrow.left.arrow.right"
        case .audit: "doc.text.magnifyingglass"
        case .activity: "list.bullet"
        case .topology: "point.3.connected.trianglepath.dotted"
        case .proxies: "network"
        case .recordings: "record.circle"
        case .keys: "key"
        case .sync: "arrow.triangle.2.circlepath"
        case .config: "camera"
        case .containers: "shippingbox"
        case .residentSessions: "timer"
        }
    }

    var related: [Self] {
        switch self {
        case .hosts: [.execute, .files, .tunnels, .terminal, .audit, .topology]
        case .topology: [.hosts, .tunnels]
        case .proxies, .terminal, .files, .tunnels, .keys: [.hosts]
        case .recordings: [.terminal, .audit]
        case .execute: [.hosts, .audit]
        case .activity: [.audit]
        case .audit: [.hosts, .approvals]
        case .approvals: [.execute, .audit]
        case .sync: [.config]
        case .config: [.sync]
        case .containers: [.terminal, .hosts]
        case .residentSessions: [.terminal, .containers]
        case .dashboard: []
        }
    }

    @MainActor
    func isAvailable(in workspace: Workspace) -> Bool {
        if workspace.remoteServiceName != nil {
            switch self {
            case .terminal, .hosts: return true
            case .proxies, .recordings, .keys, .sync, .config, .containers:
                return RemoteManagementDestination(module: self)?.isAvailable(in: workspace) == true
            case .dashboard, .activity, .topology: return workspace.isPresentedService
            case .files: return workspace.available
            case .execute:
                return workspace.available &&
                    (!workspace.hosts.isEmpty || workspace.supportsShared("remote.workflow.advanced"))
            case .approvals, .tunnels, .audit, .residentSessions:
                return workspace.available && workspace.remoteOperationsSupported
            }
        }
        switch self {
        case .execute: return workspace.available
        case .containers: return workspace.supports(.containersDiscover)
        case .proxies: return SettingsView.isSectionAvailable(.proxies, for: workspace)
        case .keys: return SettingsView.isSectionAvailable(.keys, for: workspace)
        case .recordings, .sync, .config: return workspace.available
        default: return true
        }
    }
}

/// Freeze a visible source before following a link. A stale alias cannot
/// select its replacement, even within the same service.
@MainActor
struct ModuleNavigationScope {
    let workspace: Workspace
    private let instance: UUID
    let host: String?
    private let route: RemoteEditorRoutePayload?
    private let pane: TerminalSession?

    init(_ workspace: Workspace, host: String? = nil, pane: TerminalSession? = nil) {
        self.workspace = workspace
        instance = workspace.instanceToken
        self.pane = pane
        self.host = pane?.sshHost ?? host
        route = self.host.flatMap(workspace.sharedHostRoute).map(RemoteEditorRoutePayload.init)
    }

    func matches(_ current: Workspace, module: NavigationModule) -> Bool {
        guard workspace === current, instance == current.instanceToken else { return false }
        guard [.files, .execute, .hosts].contains(module), let host else { return true }
        guard let route, let currentRoute = current.sharedHostRoute(host),
              RemoteEditorRoutePayload(route: currentRoute) == route else { return false }
        guard let pane else { return true }
        return !pane.isClosed && pane.matches(currentRoute.host) &&
            pane.recoveryRouteDigest == FileDraftRecord.routeSHA256(currentRoute)
    }

    static func current(_ workspace: Workspace, onTerminal: Bool, preferHost: Bool = false) -> Self {
        let pane = onTerminal ? workspace.terminal : nil
        if !preferHost, let pane, pane.view.holdsFirstResponder || workspace.selected == nil {
            return Self(workspace, pane: pane)
        }
        return Self(workspace, host: workspace.selected)
    }
}

@MainActor
struct ModuleNavigationRequest {
    static let notification = Notification.Name("Agent2SSH.moduleNavigation")
    let module: NavigationModule
    let scope: ModuleNavigationScope
    // AppKit can finish unhiding the destination before it publishes keyWindow.
    // Check both the invoking window and this explicit destination during that gap.
    weak var destination: NSWindow? = nil

    func send() {
        if let blocker = ModuleNavigationInput.blocker(destination: destination) {
            scope.workspace.noteNavigationBlock(blocker.message)
            return
        }
        NotificationCenter.default.post(name: Self.notification, object: self)
    }
}

enum ModuleNavigationBlocker: Equatable {
    case windowUnavailable, modal, sheet, popover, menu, composition

    var message: String {
        switch self {
        case .windowUnavailable: L("请先打开主窗口，再重试。")
        case .modal, .sheet: L("请先处理当前对话框。")
        case .popover: L("请先关闭当前弹出面板。")
        case .menu: L("请先关闭当前菜单。")
        case .composition: L("请先完成或取消输入法组词。")
        }
    }
}

@MainActor
enum ModuleNavigationInput {
    static func startObservingSurfaces() {
        _ = ModuleNavigationSurfaces.shared
    }

    static func allowsNavigation() -> Bool {
        blocker() == nil
    }

    static func blocker(destination: NSWindow? = nil) -> ModuleNavigationBlocker? {
        let source = NSApplication.shared.keyWindow
        let surfaces = ModuleNavigationSurfaces.shared
        return blocker(source: source, destination: destination, hasModal: NSApp.modalWindow != nil,
                       hasPopover: surfaces.hasPopover(in: source) || surfaces.hasPopover(in: destination),
                       hasMenu: surfaces.hasMenu)
    }

    static func blocker(source: NSWindow?, destination: NSWindow? = nil, hasModal: Bool = false,
                        hasPopover: Bool = false, hasMenu: Bool = false) -> ModuleNavigationBlocker? {
        if hasModal { return .modal }
        let windows = [source, destination].compactMap { $0 }
        guard !windows.isEmpty else { return .windowUnavailable }
        if windows.contains(where: { $0.attachedSheet != nil || $0.sheetParent != nil }) { return .sheet }
        if hasMenu { return .menu }
        if hasPopover { return .popover }
        if windows.contains(where: { NativeKeyboardInput.hasMarkedText($0.firstResponder) }) { return .composition }
        return nil
    }

    /// An explicit menu selection can be delivered by AppKit while its menu
    /// still tracks. Process that selection after tracking, like a shortcut
    /// performed with the menus closed.
    static func afterMenuTracking(_ action: @escaping @MainActor () -> Void) {
        if ModuleNavigationSurfaces.shared.hasMenu {
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { action() }
            }
        } else {
            action()
        }
    }
}

/// AppKit also attaches ordinary child windows for system UI such as Window
/// Sharing. Track AppKit presentations themselves, scoped to their windows.
@MainActor
private final class ModuleNavigationSurfaces: NSObject {
    static let shared = ModuleNavigationSurfaces()
    private let menus = NSHashTable<NSMenu>.weakObjects()
    private let popovers = NSMapTable<NSPopover, NSWindow>.weakToWeakObjects()

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(menuBegan(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(menuEnded(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(popoverWillOpen(_:)), name: NSPopover.willShowNotification, object: nil)
        center.addObserver(self, selector: #selector(popoverOpened(_:)), name: NSPopover.didShowNotification, object: nil)
        center.addObserver(self, selector: #selector(popoverClosed(_:)), name: NSPopover.didCloseNotification, object: nil)
    }

    var hasMenu: Bool { !menus.allObjects.isEmpty }

    func hasPopover(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        let visible = popovers.keyEnumerator().allObjects.compactMap { $0 as? NSPopover }
        return visible.contains { popover in
            guard popover.isShown, !popover.isDetached else { return false }
            return popover.contentViewController?.view.window === window || popovers.object(forKey: popover) === window
        }
    }

    @objc private func menuBegan(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { menus.add(menu) }
    }

    @objc private func menuEnded(_ notification: Notification) {
        if let menu = notification.object as? NSMenu { menus.remove(menu) }
    }

    @objc private func popoverWillOpen(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, let host = NSApp.keyWindow else { return }
        popovers.setObject(host, forKey: popover)
    }

    @objc private func popoverOpened(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              let window = popover.contentViewController?.view.window else { return }
        popovers.setObject(window.parent ?? popovers.object(forKey: popover) ?? window, forKey: popover)
    }

    @objc private func popoverClosed(_ notification: Notification) {
        if let popover = notification.object as? NSPopover { popovers.removeObject(forKey: popover) }
    }
}

@MainActor
struct ModuleNavigationActions {
    let available: (NavigationModule) -> Bool
    let open: (NavigationModule) -> Void
}

private struct ModuleNavigationActionsKey: FocusedValueKey {
    typealias Value = ModuleNavigationActions
}

extension FocusedValues {
    var moduleNavigation: ModuleNavigationActions? {
        get { self[ModuleNavigationActionsKey.self] }
        set { self[ModuleNavigationActionsKey.self] = newValue }
    }
}

struct RelatedNavigation: View {
    let source: NavigationModule
    let workspace: Workspace
    var identifier = "related-navigation"
    var inline = false
    var excluding: Set<NavigationModule> = []
    let open: (NavigationModule) -> Void

    private var links: [NavigationModule] {
        guard workspace.remoteServiceName != nil else { return source.related }
        switch source {
        case .hosts: return source.related + [.proxies, .keys, .config]
        case .approvals: return source.related + [.config]
        case .sync: return source.related + [.recordings]
        case .config: return source.related + [.recordings, .hosts]
        case .recordings: return source.related + [.sync]
        case .residentSessions: return source.related + [.execute]
        default: return source.related
        }
    }

    var modules: [NavigationModule] {
        links.filter { !excluding.contains($0) && $0.isAvailable(in: workspace) }
    }

    var body: some View {
        let modules = self.modules
        if !modules.isEmpty, workspace.remoteServiceName != nil || workspace.remoteWorkflow.active == nil {
            HStack(spacing: inline ? 3 : 10) {
                if !inline { Text(L("关联导航")).foregroundStyle(.secondary) }
                ForEach(modules) { module in
                    Button { open(module) } label: {
                        if inline {
                            Image(systemName: module.icon)
                                .frame(width: 22, height: 24)
                                .contentShape(Rectangle())
                        } else {
                            Label(module.title, systemImage: module.icon)
                        }
                    }
                    .buttonStyle(.borderless)
                    .help(module.shortcutHint.map { "\(module.title)  \($0)" } ?? module.title)
                    .accessibilityLabel(module.title)
                    .accessibilityIdentifier("\(identifier)-\(module.id)")
                }
                if !inline { Spacer(minLength: 0) }
            }
            .controlSize(.small)
            .font(inline ? .system(size: 12) : .callout)
            .padding(.vertical, inline ? 0 : 4)
            .padding(.horizontal, inline ? 0 : 12)
            .background(inline ? AnyShapeStyle(Color.clear) : NativeAppColors.chrome)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L("关联导航"))
            .accessibilityIdentifier(identifier)
        }
    }
}

extension View {
    /// Detached windows send navigation back to the main window that owns
    /// their service. Group-local routes can supply their own handler instead.
    func relatedNavigation(_ source: NavigationModule, workspace: Workspace, host: String? = nil,
                           pane: TerminalSession? = nil, identifier: String = "related-navigation") -> some View {
        let scope = ModuleNavigationScope(workspace, host: host, pane: pane)
        return safeAreaInset(edge: .top, spacing: 0) {
            RelatedNavigation(source: source, workspace: workspace, identifier: identifier) { module in
                ModuleNavigationRequest(module: module, scope: scope).send()
            }
        }
    }
}
