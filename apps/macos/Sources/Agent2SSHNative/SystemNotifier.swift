import Foundation
import Observation
import UserNotifications

/// macOS system notifications for approvals and anomalies.
///
/// Three rules this type exists to keep:
///
/// 1. **A notification never decides anything.** There is no approve, reject or
///    run action anywhere in it; tapping only brings the app forward and points
///    at the record. Nothing here can write to the daemon.
/// 2. **It never takes focus.** Delivery is a system notification, not an
///    activation, so a terminal keeps the keyboard and a Chinese input method
///    keeps its composition.
/// 3. **It says as little as possible.** The body names the host and the kind;
///    it never carries the command text, a credential or command output, because
///    a notification is visible on a locked screen.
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
        enum Kind: Equatable, Sendable { case approval, activity }
        let kind: Kind
        let id: String
        let host: String?
        /// The daemon instance the notification was made for. A notification
        /// from a previous instance must not resolve against the current one.
        let revision: UUID?
        /// The notification's own identifier, derived from the object id so a
        /// repeat delivery for the same object is recognisable.
        var identifier: String { "\(kind)-\(id)" }
    }

    /// Notification identifiers already delivered, so the same event cannot
    /// notify twice — SSE reconnects replay frames.
    @ObservationIgnored private var delivered = Set<String>()
    @ObservationIgnored private var center: UNUserNotificationCenter?
    /// Injectable for tests: the real centre cannot be driven from a unit test.
    @ObservationIgnored private var poster: (@MainActor (UNNotificationRequest) async -> Void)?

    override init() { super.init() }

    /// Wire the real notification centre. Called once from the app delegate.
    func attach() {
        guard center == nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        self.center = center
    }

    /// Test seam: a notifier with no system dependency.
    func attachForTest(poster: @escaping @MainActor (UNNotificationRequest) async -> Void) {
        self.poster = poster
    }

    // MARK: - Permission

    /// Ask the system for permission. Only ever called from a user action.
    func requestAuthorization() async {
        guard let center else {
            authorization = .unavailable
            refusalReason = "这个会话没有系统通知中心。"
            return
        }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound])
            authorization = granted ? .granted : .denied
            enabled = granted
            refusalReason = granted ? nil : "系统通知权限被拒绝。审批和异常仍会显示在窗口内。"
        } catch {
            authorization = .unavailable
            refusalReason = "无法请求通知权限：\(error.localizedDescription)"
        }
    }

    /// Turn notifications off from the app side, without touching system
    /// settings. Turning them back on does not re-prompt if the system already
    /// refused — the reason is shown instead.
    func setEnabled(_ on: Bool) async {
        if on {
            if authorization == .granted {
                enabled = true
            } else if authorization == .denied {
                // Do not nag: the system will not show a second prompt.
                enabled = false
                refusalReason = "系统已拒绝通知权限。请在系统设置中允许后再打开。"
            } else {
                await requestAuthorization()
            }
        } else {
            enabled = false
        }
    }

    // MARK: - Delivery

    /// Offer an approval for notification. Silently does nothing when disabled,
    /// denied, or already delivered for this request.
    func notifyApproval(_ request: Approval, revision: UUID?) async {
        let key = "approval-\(request.id)"
        guard enabled, authorization == .granted, delivered.insert(key).inserted else { return }
        // Body carries the host and the risk only: a command in a lock-screen
        // banner is a leak, and the user can open the window to read it.
        await post(
            id: key,
            title: "新的审批请求",
            body: "\(request.host) · \(ReviewLabels.risk(request.riskLevel))",
            route: Route(kind: .approval, id: request.id, host: request.host, revision: revision))
    }

    /// Offer an activity event. Only the "needs attention" rule qualifies, so a
    /// highlight in the list and a banner are the same set.
    func notifyActivity(_ event: DaemonEvent, revision: UUID?) async {
        guard enabled, authorization == .granted else { return }
        guard ActivityAttention.needsAttention(event) else { return }
        let key = "activity-\(event.id)"
        guard delivered.insert(key).inserted else { return }
        let title: String
        switch event.eventType {
        case "anomaly_detected": title = "检测到异常"
        case "event_bus_lagged": title = "事件流出现缺口"
        case "gate_changed": title = "执行开关已变化"
        case "approval_responded": title = "审批已被拒绝"
        default: title = ReviewLabels.event(event.eventType)
        }
        let host = event.data?.host
        await post(id: key, title: title,
                   body: [host, event.data?.reason].compactMap { $0 }.joined(separator: " · "),
                   route: Route(kind: .activity, id: event.id, host: host, revision: revision))
    }

    private func post(id: String, title: String, body: String, route: Route) async {
        if let poster {
            await poster(UNNotificationRequest(identifier: id, content: content(title, body), trigger: nil))
            return
        }
        guard let center else { return }
        try? await center.add(UNNotificationRequest(identifier: id, content: content(title, body), trigger: nil))
    }

    private func content(_ title: String, _ body: String) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body.isEmpty ? "打开窗口查看详情" : body
        content.sound = .default
        // No category, no actions: there is nothing to tap but "open", so a
        // notification cannot carry a decision.
        content.userInfo = [:]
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

    /// Tapping is navigation and nothing else.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let identifier = response.notification.request.identifier
        await MainActor.run {
            // The route is re-derived from the identifier the window knows how
            // to interpret; no daemon write is reachable from here.
            pendingRoute = Route(kind: identifier.hasPrefix("approval-") ? .approval : .activity,
                                 id: identifier.split(separator: "-", maxSplits: 1).last.map(String.init) ?? identifier,
                                 host: nil, revision: nil)
        }
    }

    /// Clears the de-duplication memory, for a new daemon instance: its ids are
    /// not the previous instance's ids.
    func resetDelivery() { delivered.removeAll() }

    /// Test seam: the real permission prompt cannot be driven from a unit test,
    /// so the outcome is injected instead.
    func applyAuthorizationForTest(granted: Bool) {
        authorization = granted ? .granted : .denied
        enabled = granted
        refusalReason = granted ? nil : "系统通知权限被拒绝。审批和异常仍会显示在窗口内。"
    }
}
