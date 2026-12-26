import AppKit
import Foundation
import Testing
import UserNotifications
@testable import Agent2SSHNative

/// PM09: the notification's *object*, not its frame.
///
/// The acceptance finding was concrete: the probe injected `event42` carrying
/// `data.id = request42` and the client produced `activity-event42`. An SSE event
/// and the approval request it announces are two different objects, and a banner
/// that points at the event cannot locate the request.
///
/// These assertions pin the identity, the instance, the dedup rule, and the fact
/// that a tap is navigation only.
@Suite @MainActor struct PM09NotificationRouteTests {
    private func approvalEvent(id: String = "event42", request: String? = "request42",
                               host: String = "poc", risk: String = "high") -> DaemonEvent {
        var data: [String: Any] = ["host": host, "command": "echo hi", "risk_level": risk]
        if let request { data["id"] = request }
        let payload: [String: Any] = ["id": id, "event_type": "approval_requested", "data": data]
        return try! Daemon.decode(DaemonEvent.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    private func activityEvent(_ type: String, id: String = "e1",
                               host: String = "poc") -> DaemonEvent {
        let payload: [String: Any] = [
            "id": id, "event_type": type,
            "data": ["host": host, "command": "rm -rf /tmp/x"],
        ]
        return try! Daemon.decode(DaemonEvent.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    private func ready() async -> (SystemNotifier, Capture) {
        let notifier = SystemNotifier()
        let capture = Capture()
        notifier.attachForTest { capture.append($0) }
        notifier.applyAuthorizationForTest(granted: true)
        return (notifier, capture)
    }

    // MARK: - Object identity

    /// The headline: the banner names the approval request, not the frame.
    @Test func anApprovalNotificationPointsAtTheRequestNotTheEvent() async {
        let (notifier, capture) = await ready()
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        #expect(capture.identifiers == ["approval-request42"],
                "审批通知必须引用审批请求 ID，实际 \(capture.identifiers)")
        #expect(!capture.identifiers.contains { $0.contains("event42") })
    }

    /// The route a tap rebuilds carries the same object id, and the remembered
    /// host and instance, so the window can verify before locating.
    @Test func aTappedApprovalRebuildsItsFullRoute() async throws {
        let (notifier, _) = await ready()
        let instance = UUID()
        await notifier.notifyActivity(approvalEvent(host: "poc"), revision: instance)
        notifier.route(tapped: "approval-request42")
        let route = try #require(notifier.takeRoute())
        #expect(route.kind == .approval)
        #expect(route.id == "request42")
        #expect(route.host == "poc")
        #expect(route.revision == instance, "路由必须带着投递时的 daemon 实例")
        #expect(notifier.takeRoute() == nil, "路由只能被消费一次")
    }

    /// A tap on a banner whose remembered route has been evicted still resolves,
    /// but without a revision — which the window treats as "verify first".
    @Test func anEvictedRouteStillResolvesButWithoutAnInstance() async throws {
        let (notifier, _) = await ready()
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        notifier.resetDelivery()
        notifier.route(tapped: "approval-request42")
        let route = try #require(notifier.takeRoute())
        #expect(route.id == "request42")
        #expect(route.revision == nil, "没有记住实例时不得假装知道")
    }

    /// A frame with no `data.id` cannot be resolved to a request, so it is not
    /// posted. Guessing would produce a banner pointing at nothing.
    @Test func anApprovalFrameWithoutARequestIDIsNotPosted() async {
        let (notifier, capture) = await ready()
        await notifier.notifyActivity(approvalEvent(request: nil), revision: UUID())
        #expect(capture.identifiers.isEmpty, "无法定位审批请求时不得投递通知")
    }

    // MARK: - Instance

    /// Two instances, one id: the second is a different object, so it notifies.
    @Test func theSameIDInANewInstanceIsANewObject() async {
        let (notifier, capture) = await ready()
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        #expect(capture.identifiers == ["approval-request42", "approval-request42"],
                "换代后同一 ID 是不同对象，应重新通知")
    }

    /// Within one instance, a replayed frame and a snapshot re-read after a gap
    /// must not produce a second banner for the same request.
    @Test func oneRequestNotifiesOncePerInstance() async {
        let (notifier, capture) = await ready()
        let instance = UUID()
        await notifier.notifyActivity(approvalEvent(), revision: instance)
        // A different event id for the same request — an SSE replay or a
        // re-announcement after a gap.
        await notifier.notifyActivity(approvalEvent(id: "event43"), revision: instance)
        #expect(capture.identifiers.count == 1, "同一实例内同一审批只通知一次")
    }

    /// The notifier's reset drops the route table too, so a banner from the old
    /// instance cannot be tapped into the new one.
    @Test func resettingDeliveryDropsStaleRoutes() {
        let notifier = SystemNotifier()
        notifier.resetDelivery()
        #expect(notifier.takeRoute() == nil)
    }

    // MARK: - Navigation only

    @Test func aBannerCarriesOnlyItsIdentityAndForegroundReviewIntent() async throws {
        let (notifier, capture) = await ready()
        let revision = UUID()
        await notifier.notifyActivity(approvalEvent(host: "private-fixture"), revision: revision)
        let request = try #require(capture.requests.first)
        #expect(request.content.categoryIdentifier == SystemNotifier.approvalCategory)
        #expect(request.content.userInfo as? [String: String] == ["agent2ssh.delivery-revision": revision.uuidString])
        #expect(!request.content.body.contains("private-fixture"))
        #expect(!request.content.body.contains("echo hi"))
        let actions = SystemNotifier.approvalNotificationCategory().actions
        #expect(actions.map(\.identifier) == [SystemNotifier.approveAction, SystemNotifier.rejectAction])
        #expect(actions.allSatisfy { $0.options.contains([.foreground, .authenticationRequired]) })

        notifier.route(tapped: request.identifier, action: UNNotificationDefaultActionIdentifier,
                       deliveryRevision: revision, category: request.content.categoryIdentifier)
        #expect(notifier.takeRoute()?.decision == nil)

        notifier.route(tapped: request.identifier, action: SystemNotifier.rejectAction,
                       deliveryRevision: revision, category: request.content.categoryIdentifier)
        let intent = try #require(notifier.takeRoute())
        #expect(intent.id == "request42")
        #expect(intent.revision == revision)
        #expect(intent.decision == .reject)

        notifier.route(tapped: request.identifier, action: SystemNotifier.rejectAction,
                       deliveryRevision: revision, category: request.content.categoryIdentifier)
        #expect(notifier.takeRoute() == nil)
    }

    @Test func aStaleCallbackKeepsItsDeliveryRevisionEvenAfterTheIDIsReused() async throws {
        let (notifier, capture) = await ready()
        let old = UUID()
        await notifier.notifyActivity(approvalEvent(), revision: old)
        let request = try #require(capture.requests.first)
        notifier.resetDelivery()
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        notifier.route(tapped: request.identifier, action: SystemNotifier.approveAction,
                       deliveryRevision: old, category: request.content.categoryIdentifier)
        let intent = try #require(notifier.takeRoute())
        #expect(intent.revision == old)
        #expect(intent.host == nil)
        #expect(intent.decision == .approve)
    }

    @Test func anOlderDaemonDeliversNavigationWithoutShortcuts() async throws {
        let (notifier, capture) = await ready()
        let revision = UUID()
        await notifier.notifyActivity(approvalEvent(), revision: revision, supportsActions: false)
        let request = try #require(capture.requests.first)
        #expect(request.content.categoryIdentifier.isEmpty)
        notifier.route(tapped: request.identifier, action: SystemNotifier.approveAction,
                       deliveryRevision: revision, category: request.content.categoryIdentifier)
        #expect(notifier.takeRoute() == nil)
    }

    /// Only events the attention rule flags are eligible, and an approval
    /// response is only interesting when it was a rejection.
    @Test func onlyAttentionEventsNotify() async {
        let (notifier, capture) = await ready()
        await notifier.notifyActivity(activityEvent("stream_connected", id: "quiet"),
                                      revision: UUID())
        #expect(capture.identifiers.isEmpty)
        await notifier.notifyActivity(activityEvent("anomaly_detected", id: "a"), revision: UUID())
        #expect(capture.identifiers == ["activity-a"])
    }

    // MARK: - Permission

    /// Off by default: nothing is posted until the user turns it on.
    @Test func notificationsAreOffUntilEnabled() async {
        let notifier = SystemNotifier()
        var posted = 0
        notifier.attachForTest { _ in posted += 1 }
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        #expect(posted == 0)
        #expect(!notifier.enabled)
        #expect(notifier.authorization == .unknown, "未询问前不得假装已知权限")
    }

    /// A refusal is explained, keeps the switch off, and does not stop the
    /// in-window surfaces — they are not this type's to gate.
    @Test func aRefusalIsExplainedAndKeepsTheSwitchOff() async {
        let notifier = SystemNotifier()
        notifier.attachForTest { _ in }
        notifier.applyAuthorizationForTest(granted: false)
        #expect(notifier.authorization == .denied)
        #expect(!notifier.enabled)
        #expect(notifier.refusalReason?.contains("系统") == true)
        var posted = 0
        notifier.attachForTest { _ in posted += 1 }
        await notifier.notifyActivity(approvalEvent(), revision: UUID())
        #expect(posted == 0, "拒绝后不得尝试投递")
    }

    /// Turning the switch off must not touch the system permission, and must
    /// stop delivery immediately.
    @Test func turningItOffStopsDeliveryWithoutWithdrawingPermission() async {
        let notifier = SystemNotifier()
        notifier.attachForTest { _ in }
        notifier.applyAuthorizationForTest(granted: true)
        var posted = 0
        notifier.attachForTest { _ in posted += 1 }
        await notifier.setEnabled(false)
        #expect(notifier.authorization == .granted, "关闭应用开关不等于撤回系统权限")
        await notifier.notifyActivity(activityEvent("anomaly_detected"), revision: UUID())
        #expect(posted == 0)
    }

    /// A notifier with no centre reports that it cannot deliver, rather than
    /// silently pretending to be off.
    ///
    /// `attach()` must not crash here: `UNUserNotificationCenter.current()` raises
    /// `bundleProxyForCurrentProcess is nil` in a process without an app bundle,
    /// which is exactly what a `swift test` binary is. So the guard runs first and
    /// the outcome is `.unavailable`.
    @Test func aMissingCentreIsReportedAsUnavailable() async {
        let notifier = SystemNotifier()
        notifier.attach()
        await notifier.setEnabled(true)
        #expect(notifier.authorization == .unavailable)
        #expect(notifier.refusalReason != nil)
        #expect(!notifier.enabled)
        #expect(!notifier.isAttached, "没有应用包时不得假装已绑定通知中心")
    }

    /// MAC-FIX-03: an approval locate request must remain untouched by non-approval
    /// consumers (and vice versa), so the destination view receives it intact.
    @Test func macFix03EventAndApprovalTargetsStayDistinctDuringRouting() {
        let approvalRequest = LocateRequest(target: .approval("req-1"), revision: UUID())
        #expect(approvalRequest.approvalID == "req-1")
        #expect(approvalRequest.eventID == nil)
        #expect(ApprovalPanel.shouldConsumeLocate(approvalRequest) == true)
        #expect(ApprovalPanel.shouldConsumeLocate(LocateRequest(target: .event("evt-1"), revision: nil)) == false)
        #expect(ActivityView.shouldConsumeLocate(LocateRequest(target: .approval("req-1"), revision: nil)) == false)
        #expect(ActivityView.shouldConsumeLocate(LocateRequest(target: .event("evt-1"), revision: nil)) == true)
    }
}

/// Collects what a notifier actually posted, so a test can count banners and
/// inspect the content the system would show.
@MainActor
final class Capture {
    private(set) var requests: [UNNotificationRequest] = []
    var identifiers: [String] { requests.map(\.identifier) }
    func append(_ request: UNNotificationRequest) { requests.append(request) }
}
