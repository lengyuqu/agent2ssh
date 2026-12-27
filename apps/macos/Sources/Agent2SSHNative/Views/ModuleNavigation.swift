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
            case .files: return workspace.available
            case .execute:
                return workspace.available &&
                    (!workspace.hosts.isEmpty || workspace.supportsShared("remote.workflow.advanced"))
            case .approvals, .tunnels, .audit, .residentSessions:
                return workspace.available && workspace.remoteOperationsSupported
            default: return false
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
        self.host = pane?.host ?? host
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

    func send() {
        guard ModuleNavigationInput.allowsNavigation() else { return }
        NotificationCenter.default.post(name: Self.notification, object: self)
    }
}

@MainActor
enum ModuleNavigationInput {
    static func allowsNavigation() -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        return allowsNavigation(hasModal: NSApp.modalWindow != nil,
                                hasSheet: window.attachedSheet != nil || window.sheetParent != nil,
                                hasPopover: window.parent != nil ||
                                    window.childWindows?.contains(where: \.isVisible) == true,
                                isComposing: NativeKeyboardInput.hasMarkedText(window.firstResponder))
    }

    nonisolated static func allowsNavigation(hasModal: Bool, hasSheet: Bool, hasPopover: Bool,
                                             isComposing: Bool) -> Bool {
        !hasModal && !hasSheet && !hasPopover && !isComposing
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
    let open: (NavigationModule) -> Void

    var body: some View {
        let links: [NavigationModule]
        if workspace.remoteServiceName != nil {
            switch source {
            case .hosts: links = source.related + [.proxies, .keys, .config]
            case .approvals: links = source.related + [.config]
            case .sync: links = source.related + [.recordings]
            case .config: links = source.related + [.recordings, .hosts]
            case .recordings: links = source.related + [.sync]
            case .residentSessions: links = source.related + [.execute]
            default: links = source.related
            }
        } else {
            links = source.related
        }
        let modules = links.filter { $0.isAvailable(in: workspace) }
        if !modules.isEmpty, workspace.remoteServiceName != nil || workspace.remoteWorkflow.active == nil {
            HStack(spacing: 10) {
                Text(L("关联导航")).foregroundStyle(.secondary)
                ForEach(modules) { module in
                    Button(module.title, systemImage: module.icon) { open(module) }
                        .buttonStyle(.borderless)
                        .help(module.shortcutHint.map { "\(module.title)  \($0)" } ?? module.title)
                        .accessibilityIdentifier("\(identifier)-\(module.id)")
                }
                Spacer(minLength: 0)
            }
            .controlSize(.small)
            .font(.callout)
            .padding(.vertical, 4)
            .padding(.horizontal, 12)
            .background(NativeAppColors.chrome)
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
