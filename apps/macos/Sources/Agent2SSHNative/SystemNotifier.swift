import Foundation
import Observation
import UserNotifications

/// macOS system notifications for approvals and anomalies.
///
/// Delivery leaves the current window and keyboard focus alone. Notification
/// content is safe for the lock screen, and action callbacks carry only intent
/// to the app's foreground confirmation.
@MainActor @Observable
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// Whether the user has turned notifications on. Off by default: asking for
    /// permission is a decision the user makes, not something the app does on
    /// launch.
    private(set) var enabled = false
    /// What the system said about our permission. `.unknown` until asked.
    private(set) var authorization: Authorization = .unknown
    /// Set when the user asked for notifications but the system refused. The
    /// app then keeps its in-window badge and says why.
    private(set) var refusalReason: String?
    /// The last record a notification pointed at, for the window to consume.
    private(set) var pendingRoute: Route?
    private(set) var refusedRegisteredRoute: RegisteredNotificationRefusal?

    enum Authorization: Equatable, Sendable {
        case unknown
        /// Permission granted (possibly provisionally).
        case granted
        case denied
        /// No notification centre at all — a headless or unusual session.
        case unavailable
    }

    /// Where a notification points. Only identifiers: the window re-reads the
    /// real object, so a stale notification cannot act on a recycled id.
    struct Route: Equatable, Sendable {
        enum Kind: Hashable, Sendable {
            case approval, activity, privilege

            init?(prefix: String) {
                switch prefix {
                case "approval": self = .approval
                case "activity": self = .activity
                case "privilege": self = .privilege
                default: return nil
                }
            }

            /// One spelling, shared by `Route.identifier` and the tap handler.
            var identifierPrefix: String {
                switch self {
                case .approval: "approval"
                case .activity: "activity"
                case .privilege: "privilege"
                }
            }
        }
        let kind: Kind
        /// For `.approval` this is the **approval request** id from
        /// `data.id` — never the SSE frame's `event.id`. They are different
        /// objects that happen to arrive together, and confusing them is what
        /// made the acceptance probe report `activity-event42` for a request
        /// called `request42`.
        let id: String
        let host: String?
        /// The daemon instance the notification was made for. A notification
        /// from a previous instance must not resolve against the current one.
        let revision: UUID?
        var decision: ApprovalNotificationDecision? = nil
        var registeredScope: RegisteredNotificationScope? = nil
        var registeredDelivery: UUID? = nil
        var registeredHostRouteHash: String? = nil
        var daemonInstanceID: String? = nil
        /// The notification's own identifier, derived from the object id so a
        /// repeat delivery for the same object is recognisable — and so the tap
        /// handler can rebuild the route without trusting the banner's payload.
        var identifier: String {
            if let registeredDelivery { return "registered-\(registeredDelivery.uuidString)" }
            return "\(kind.identifierPrefix)-\(id)"
        }
    }

    /// Notification identifiers already delivered, so the same object cannot
    /// notify twice — SSE reconnects replay frames, and a snapshot re-read after
    /// a gap can mention an approval that was already announced.
    ///
    /// Keyed on kind + instance + object id, not the event id: two events about
    /// one approval must not produce two banners, and the same id in a new
    /// instance is a different object.
    @ObservationIgnored private var delivered = Set<String>()
    /// The routes already posted, so a tap can rebuild the full route (host and
    /// revision included) instead of inventing one from the identifier alone.
    @ObservationIgnored private var routes = [String: Route]()
    @ObservationIgnored private var order = [String]()
    /// How many posted routes are remembered. A tap on a banner older than this
    /// still navigates, but only with what the identifier carries.
    private static let routeCapacity = 64
    @ObservationIgnored private var center: UNUserNotificationCenter?
    @ObservationIgnored private var openedShortcuts = Set<String>()
    private struct RegisteredDeliveryKey: Hashable {
        let service: String
        let registry: String
        let instance: UUID
        let kind: Route.Kind
        let id: String
    }
    @ObservationIgnored private var registeredDeliveries = Set<RegisteredDeliveryKey>()
    @ObservationIgnored private var registeredRoutes = [String: Route]()
    @ObservationIgnored private var registeredOrder = [String]()
    @ObservationIgnored private var openedRegisteredShortcuts = Set<String>()

    static let approvalCategory = "agent2ssh.approval"
    static let approveAction = "agent2ssh.approval.approve"
    static let rejectAction = "agent2ssh.approval.reject"
    private static let revisionKey = "agent2ssh.delivery-revision"
    private static let instanceKey = "agent2ssh.delivery-instance"

    static func approvalNotificationCategory() -> UNNotificationCategory {
        UNNotificationCategory(identifier: approvalCategory, actions: [
            UNNotificationAction(identifier: approveAction, title: ApprovalNotificationDecision.approve.reviewTitle,
                                 options: [.foreground, .authenticationRequired]),
            UNNotificationAction(identifier: rejectAction, title: ApprovalNotificationDecision.reject.reviewTitle,
                                 options: [.foreground, .authenticationRequired, .destructive]),
        ], intentIdentifiers: [], options: [])
    }
    /// Injectable for tests: the real centre cannot be driven from a unit test.
    @ObservationIgnored private var poster: (@MainActor (UNNotificationRequest) async -> Void)?

    override init() { super.init() }

    /// Wire the real notification centre. Called once from the app delegate.
    ///
    /// Idempotent: `applicationDidFinishLaunching` and the first window both call
    /// it, and a second `UNUserNotificationCenter.current()` would replace the
    /// delegate binding.
    ///
    /// A process without a bundle identifier cannot have a notification centre at
    /// all: `UNUserNotificationCenter.current()` raises
    /// `bundleProxyForCurrentProcess is nil` rather than returning nil. That is a
    /// real condition — a `swift test` binary and any helper launched outside a
    /// bundle are in it — so the check happens first and the notifier reports
    /// `.unavailable` instead of taking the process down.
    func attach() {
        guard center == nil else { return }
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else {
            authorization = .unavailable
            refusalReason = L("当前进程没有应用包，无法使用系统通知中心。审批与异常仍会显示在窗口内。")
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories([Self.approvalNotificationCategory()])
        self.center = center
    }

    /// Whether the real centre is bound. The settings page uses this to explain
    /// why notifications cannot be turned on.
    var isAttached: Bool { center != nil }

    /// Test seam: a notifier with no system dependency.
    func attachForTest(poster: @escaping @MainActor (UNNotificationRequest) async -> Void) {
        self.poster = poster
    }

    // MARK: - Permission

    /// Ask the system for permission. Only ever called from a user action.
    func requestAuthorization() async {
        guard let center else {
            authorization = .unavailable
            refusalReason = L("这个会话没有系统通知中心。")
            return
        }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            authorization = granted ? .granted : .denied
            enabled = granted
            refusalReason = granted ? nil : L("系统通知权限被拒绝。审批和异常仍会显示在窗口内。")
        } catch {
            authorization = .unavailable
            refusalReason = L("无法请求通知权限：\(error.localizedDescription)")
        }
    }

    /// Re-read the current permission without prompting.
    ///
    /// The system prompt appears once. After that the answer only changes in
    /// System Settings, so the app has to ask for the current setting instead of
    /// assuming its cached one — otherwise "turn on" after the user allowed it
    /// in Settings would keep reporting a refusal.
    func refreshAuthorization() async {
        guard let center else {
            authorization = .unavailable
            return
        }
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            authorization = .granted
            if enabled { refusalReason = nil }
        case .denied:
            authorization = .denied
            enabled = false
            refusalReason = L("系统已拒绝通知权限。请在系统设置中允许后再打开。")
        case .notDetermined:
            authorization = .unknown
        @unknown default:
            authorization = .unavailable
        }
    }

    /// Turn notifications off from the app side, without touching system
    /// settings. Turning them back on does not re-prompt if the system already
    /// refused — the reason is shown instead.
    ///
    /// `enabled` is this app's switch, not the system's permission: turning it
    /// off must not withdraw a permission the user granted, and turning it on
    /// must not request one they declined.
    func setEnabled(_ on: Bool) async {
        if on {
            // A cached `.granted` can be stale — the user may have revoked it in
            // System Settings since. Re-read before believing it.
            if authorization == .granted { await refreshAuthorization() }
            switch authorization {
            case .granted:
                enabled = true
                refusalReason = nil
            case .denied:
                // Do not nag: the system will not show a second prompt.
                enabled = false
                refusalReason = L("系统已拒绝通知权限。请在系统设置中允许后再打开。")
            case .unavailable:
                enabled = false
                if refusalReason == nil { refusalReason = L("这个会话没有系统通知中心。") }
            case .unknown:
                await requestAuthorization()
            }
        } else {
            enabled = false
        }
    }

    // MARK: - Delivery

    /// Offer an approval for notification. Silently does nothing when disabled,
    /// denied, or already delivered for this request.
    func notifyApproval(_ request: Approval, revision: UUID?, supportsActions: Bool = true) async {
        let route = Route(kind: .approval, id: request.id, host: request.host,
                          revision: revision)
        guard enabled, authorization == .granted,
              delivered.insert(deliveryKey(route)).inserted else { return }
        await post(route, title: L("新的审批请求"),
                   supportsActions: supportsActions)
    }

    func notifyPrivilegeTask(_ id: String, scope: PrivilegeDesktopScope, waitingApproval: Bool = false) async {
        let route = Route(kind: .privilege, id: id, host: nil, revision: scope.revision,
                          daemonInstanceID: scope.daemonInstanceID)
        let delivery = "\(deliveryKey(route))|\(scope.daemonInstanceID)|\(waitingApproval)"
        guard enabled, authorization == .granted, delivered.insert(delivery).inserted else { return }
        await post(route, title: waitingApproval ? L("有待审批的托管任务") : L("有任务需要身份验证"))
    }

    /// Offer an activity event. Only the "needs attention" rule qualifies, so a
    /// highlight in the list and a banner are the same set.
    ///
    /// An `approval_requested` event is *not* an activity: it is the arrival of a
    /// request, and its banner must point at that request. `data.id` carries the
    /// approval id; `event.id` identifies the frame. They are different objects,
    /// so the approval path is taken here rather than a generic activity route.
    func notifyActivity(_ event: DaemonEvent, revision: UUID?, supportsActions: Bool = true) async {
        guard enabled, authorization == .granted else { return }
        guard ActivityAttention.needsAttention(event) else { return }
        if event.eventType == "approval_requested" {
            await notifyApprovalRequested(event, revision: revision, supportsActions: supportsActions)
            return
        }
        let route = Route(kind: .activity, id: event.id, host: event.data?.host,
                          revision: revision)
        guard delivered.insert(deliveryKey(route)).inserted else { return }
        let title: String
        switch event.eventType {
        case "anomaly_detected": title = L("检测到异常")
        case "event_bus_lagged": title = L("事件流出现缺口")
        case "gate_changed": title = L("执行开关已变化")
        case "approval_responded": title = L("审批已被拒绝")
        default: title = ReviewLabels.event(event.eventType)
        }
        await post(route, title: title)
    }

    /// The approval-arrival path: route on `data.id`, the request's own id.
    ///
    /// A frame without `data.id` cannot be resolved to a request, so it is not
    /// posted at all. Guessing the approval id from the event id would produce a
    /// banner that points at nothing — the exact failure the acceptance probe
    /// recorded.
    private func notifyApprovalRequested(_ event: DaemonEvent, revision: UUID?,
                                         supportsActions: Bool) async {
        guard let requestId = event.data?.id, !requestId.isEmpty else { return }
        let route = Route(kind: .approval, id: requestId, host: event.data?.host, revision: revision)
        guard delivered.insert(deliveryKey(route)).inserted else { return }
        await post(route, title: L("新的审批请求"), supportsActions: supportsActions)
    }

    func notifyRegisteredActivity(_ event: DaemonEvent, scope: RegisteredNotificationScope,
                                  supportsActions: Bool, hostRouteHash: String? = nil) async {
        guard enabled, authorization == .granted, ActivityAttention.needsAttention(event),
              !event.isLaggedNotice else { return }
        let approval = event.eventType == "approval_requested"
        guard let id = approval ? event.data?.id : event.id, !id.isEmpty else { return }
        let kind: Route.Kind = approval ? .approval : .activity
        let key = RegisteredDeliveryKey(service: scope.service, registry: scope.registry,
                                        instance: scope.daemonInstance, kind: kind, id: id)
        guard registeredDeliveries.insert(key).inserted else { return }
        let route = Route(kind: kind, id: id, host: event.data?.host, revision: scope.hostRevision,
                          registeredScope: scope, registeredDelivery: UUID(), registeredHostRouteHash: hostRouteHash)
        let title = approval ? L("新的审批请求") : L("登记服务活动需要关注")
        await post(route, title: title, supportsActions: supportsActions)
    }

    private func deliveryKey(_ route: Route) -> String {
        "\(route.revision?.uuidString ?? "noinst")|\(route.identifier)"
    }

    private func post(_ route: Route, title: String, supportsActions: Bool = false) async {
        remember(route)
        let request = UNNotificationRequest(identifier: route.identifier,
                                           content: content(route, title, supportsActions: supportsActions),
                                           trigger: nil)
        if let poster {
            await poster(request)
            return
        }
        guard let center else { return }
        try? await center.add(request)
    }

    private func remember(_ route: Route) {
        let key = route.identifier
        if route.registeredScope != nil {
            registeredRoutes[key] = route
            registeredOrder.append(key)
            while registeredOrder.count > Self.routeCapacity {
                let expired = registeredOrder.removeFirst()
                registeredRoutes.removeValue(forKey: expired)
                openedRegisteredShortcuts.remove(expired)
            }
            return
        }
        if routes[key] == nil { order.append(key) }
        routes[key] = route
        while order.count > Self.routeCapacity {
            routes.removeValue(forKey: order.removeFirst())
        }
    }

    private func content(_ route: Route, _ title: String,
                         supportsActions: Bool) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = L("打开窗口查看详情")
        content.sound = .default
        if let revision = route.revision {
            if route.registeredScope == nil {
                content.userInfo = [Self.revisionKey: revision.uuidString]
                if let instance = route.daemonInstanceID { content.userInfo[Self.instanceKey] = instance }
            }
            if route.kind == .approval && supportsActions {
                content.categoryIdentifier = Self.approvalCategory
            }
        }
        return content
    }

    /// Called by the window after it has navigated, so a route is consumed once.
    func takeRoute() -> Route? {
        defer { pendingRoute = nil }
        return pendingRoute
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// A notification arriving while the app is frontmost must not steal focus
    /// or interrupt typing: it is shown quietly instead of as a banner that
    /// takes the keyboard.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        let action = response.actionIdentifier
        let revision = (request.content.userInfo["agent2ssh.delivery-revision"] as? String)
            .flatMap(UUID.init(uuidString:))
        let instance = request.content.userInfo["agent2ssh.delivery-instance"] as? String
        let identifier = request.identifier
        let category = request.content.categoryIdentifier
        if identifier.hasPrefix("registered-") {
            await self.refreshAuthorization()
        }
        await self.route(tapped: identifier, action: action, deliveryRevision: revision,
                         deliveryInstance: instance, category: category)
    }

    func route(tapped identifier: String, action: String = UNNotificationDefaultActionIdentifier,
               deliveryRevision: UUID? = nil, deliveryInstance: String? = nil, category: String? = nil) {
        if identifier.hasPrefix("registered-") {
            routeRegistered(tapped: identifier, action: action, category: category)
            return
        }
        guard let split = identifier.firstIndex(of: "-") else { return }
        let prefix = String(identifier[..<split])
        let id = String(identifier[identifier.index(after: split)...])
        guard !id.isEmpty, let kind = Route.Kind(prefix: prefix) else { return }

        // A live callback uses its own provenance, never the remembered route
        // of a newer notification that may have reused the same identifier.
        let remembered = routes[identifier]
        let revision = category == nil ? remembered?.revision : deliveryRevision
        let host = remembered?.revision == revision ? remembered?.host : nil
        let instance = category == nil ? remembered?.daemonInstanceID : deliveryInstance
        var route = Route(kind: kind, id: id, host: host, revision: revision, daemonInstanceID: instance)
        switch action {
        case UNNotificationDefaultActionIdentifier:
            break
        case Self.approveAction, Self.rejectAction:
            guard kind == .approval, category == Self.approvalCategory, revision != nil,
                  openedShortcuts.insert(deliveryKey(route)).inserted else { return }
            route.decision = action == Self.approveAction ? .approve : .reject
        default:
            return
        }
        pendingRoute = route
    }

    private func routeRegistered(tapped identifier: String, action: String, category: String?) {
        guard action == UNNotificationDefaultActionIdentifier ||
                action == Self.approveAction || action == Self.rejectAction else { return }
        guard enabled, authorization == .granted else {
            refusedRegisteredRoute = .init(issue: .changedAccess)
            return
        }
        guard var route = registeredRoutes[identifier] else {
            refusedRegisteredRoute = .init(issue: .gone)
            return
        }
        if action != UNNotificationDefaultActionIdentifier {
            guard route.kind == .approval, category == Self.approvalCategory else { return }
            guard openedRegisteredShortcuts.insert(identifier).inserted else {
                refusedRegisteredRoute = .init(issue: .duplicate)
                return
            }
            route.decision = action == Self.approveAction ? .approve : .reject
        }
        pendingRoute = route
    }

    /// Clears the de-duplication memory, for a new daemon instance: its ids are
    /// not the previous instance's ids.
    ///
    /// The route table is cleared too, so a banner from the old instance cannot
    /// be tapped into the new one — `takeRoute` after a restart must find
    /// nothing, and the window's own revision check then refuses the stale tap.
    func resetDelivery() {
        center?.removeDeliveredNotifications(withIdentifiers: order)
        center?.removePendingNotificationRequests(withIdentifiers: order)
        delivered.removeAll()
        openedShortcuts.removeAll()
        routes.removeAll()
        order.removeAll()
        if pendingRoute?.registeredScope == nil { pendingRoute = nil }
    }

    /// Test seam: the real permission prompt cannot be driven from a unit test,
    /// so the outcome is injected instead.
    func applyAuthorizationForTest(granted: Bool) {
        authorization = granted ? .granted : .denied
        enabled = granted
        refusalReason = granted ? nil : L("系统通知权限被拒绝。审批和异常仍会显示在窗口内。")
    }
}
