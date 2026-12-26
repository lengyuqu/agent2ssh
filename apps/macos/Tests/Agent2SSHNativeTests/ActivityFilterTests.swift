import Foundation
import Testing
import UserNotifications
@testable import Agent2SSHNative

/// PM09: activity filtering and the "needs attention" rule.
@Suite struct ActivityFilterTests {
    private func event(_ type: String, host: String? = "alpha", source: String? = "native",
                       command: String? = nil, status: String? = nil,
                       exit: Int? = nil, id: String = "e1") -> DaemonEvent {
        var data: [String: Any] = [:]
        if let host { data["host"] = host }
        if let source { data["source"] = source }
        if let command { data["command"] = command }
        if let status { data["status"] = status }
        if let exit { data["exit_code"] = exit }
        var payload: [String: Any] = ["id": id, "event_type": type, "data": data]
        payload["timestamp"] = APITime.string(.now)
        return try! Daemon.decode(DaemonEvent.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    @Test func anEmptyFilterMatchesEveryEvent() {
        let filter = ActivityFilter()
        #expect(filter.isEmpty)
        #expect(filter.matches(event("exec_started")))
        #expect(filter.matches(event("gate_changed")))
    }

    @Test func searchSpansTypeHostCommandAndReason() {
        var filter = ActivityFilter()
        filter.search = "beta"
        #expect(filter.matches(event("exec_started", host: "beta")))
        #expect(!filter.matches(event("exec_started", host: "alpha")))

        filter.search = "ls -la"
        #expect(filter.matches(event("exec_started", command: "ls -la")))
        #expect(!filter.matches(event("exec_started", command: "uptime")))
    }

    @Test func sourceAndKindCombineWithSearch() {
        var filter = ActivityFilter()
        filter.source = "mcp"
        filter.kind = "exec_started"
        #expect(filter.matches(event("exec_started", source: "mcp")))
        #expect(!filter.matches(event("exec_started", source: "native")))
        #expect(!filter.matches(event("gate_changed", source: "mcp")))
    }

    /// "Needs attention" is one definition, used by both the list and the
    /// notifier, so a highlighted row is exactly a row that can notify.
    @Test func theAttentionRuleIsNarrowAndStated() {
        #expect(ActivityAttention.needsAttention(event("anomaly_detected")))
        #expect(ActivityAttention.needsAttention(event("approval_requested")))
        #expect(ActivityAttention.needsAttention(event("event_bus_lagged")))
        #expect(ActivityAttention.needsAttention(event("gate_changed")))
        #expect(ActivityAttention.needsAttention(event("approval_responded", status: "rejected")))
        // A plain approval response is not unusual.
        #expect(!ActivityAttention.needsAttention(event("approval_responded", status: "approved")))
        // A non-zero exit is worth surfacing even on a routine type.
        #expect(ActivityAttention.needsAttention(event("exec_started", exit: 1)))
        #expect(!ActivityAttention.needsAttention(event("exec_started", exit: 0)))
        #expect(!ActivityAttention.needsAttention(event("stream_connected")))
    }

    @Test func attentionOnlyKeepsJustTheFlagged() {
        var filter = ActivityFilter()
        filter.attentionOnly = true
        #expect(filter.matches(event("anomaly_detected")))
        #expect(!filter.matches(event("exec_started", exit: 0)))
    }

    @Test func theSummaryNamesEveryActiveTerm() {
        var filter = ActivityFilter()
        #expect(filter.summary == "未筛选")
        filter.search = "db"
        filter.attentionOnly = true
        #expect(filter.summary.contains("db"))
        #expect(filter.summary.contains("仅需关注"))
    }
}

/// PM09: the system notifier's rules.
///
/// The two that matter: it never decides anything, and it never notifies twice
/// for the same object.
@Suite @MainActor struct SystemNotifierTests {
    private func approval(_ id: String, host: String = "alpha") -> Approval {
        let payload: [String: Any] = [
            "id": id, "host": host, "command": "secret-command --password hunter2",
            "risk_level": "high", "requested_at": APITime.string(.now),
            "ttl_secs": 300, "status": "pending",
        ]
        return try! Daemon.decode(Approval.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    private func event(_ type: String, id: String = "e1") -> DaemonEvent {
        let payload: [String: Any] = [
            "id": id, "event_type": type,
            "data": ["host": "alpha", "command": "rm -rf /tmp/x"],
        ]
        return try! Daemon.decode(DaemonEvent.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    @Test func notificationsAreOffUntilEnabled() async {
        let notifier = SystemNotifier()
        var posted = 0
        notifier.attachForTest { _ in posted += 1 }
        await notifier.notifyApproval(approval("a"), revision: UUID())
        #expect(posted == 0, "默认不开启时不得投递")
        #expect(!notifier.enabled)
    }

    /// The body must not carry the command: a lock-screen banner is a leak.
    @Test func theBodyNeverCarriesTheCommand() async throws {
        let notifier = SystemNotifier()
        notifier.attachForTest { _ in }
        await notifier.requestAuthorizationForTest(granted: true)
        var captured: UNNotificationRequest?
        notifier.attachForTest { captured = $0 }
        await notifier.notifyApproval(approval("a"), revision: UUID())
        let request = try #require(captured)
        #expect(!request.content.body.contains("hunter2"), "通知正文不得包含命令或凭据")
        #expect(!request.content.title.contains("hunter2"))
        #expect(!request.content.body.contains("alpha"))
        #expect(!request.content.title.contains("alpha"))
        #expect(!request.content.body.isEmpty)
    }

    @Test func onlyInstanceBoundApprovalsOfferReviewActions() async throws {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: true)
        var posted: [UNNotificationRequest] = []
        notifier.attachForTest { posted.append($0) }
        let revision = UUID()
        await notifier.notifyApproval(approval("active"), revision: revision, supportsActions: true)
        await notifier.notifyApproval(approval("legacy"), revision: revision, supportsActions: false)
        await notifier.notifyApproval(approval("unbound"), revision: nil, supportsActions: true)
        await notifier.notifyActivity(event("anomaly_detected"), revision: revision)
        try #require(posted.count == 4)
        #expect(posted[0].content.categoryIdentifier == SystemNotifier.approvalCategory)
        #expect(posted.dropFirst().allSatisfy { $0.content.categoryIdentifier.isEmpty })
        for index in [0, 1, 3] {
            let payload = posted[index].content.userInfo
            #expect(payload.count == 1)
            #expect(payload["agent2ssh.delivery-revision"] as? String == revision.uuidString)
        }
        #expect(posted[2].content.userInfo.isEmpty)
        #expect(notifier.pendingRoute == nil, "Delivering a notification must not submit a decision")
    }

    /// The same event delivered twice (an SSE replay) notifies once.
    @Test func theSameEventNotifiesOnce() async {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: true)
        var count = 0
        notifier.attachForTest { _ in count += 1 }
        // One instance: a replay is the same daemon re-sending the same frame.
        // A different instance makes the same id a different object, which is
        // asserted separately in PM09NotificationRouteTests.
        let instance = UUID()
        await notifier.notifyActivity(event("anomaly_detected"), revision: instance)
        await notifier.notifyActivity(event("anomaly_detected"), revision: instance)
        #expect(count == 1, "重复帧不得重复通知")
    }

    /// Only events the attention rule flags are eligible.
    @Test func onlyAttentionEventsNotify() async {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: true)
        var count = 0
        notifier.attachForTest { _ in count += 1 }
        await notifier.notifyActivity(event("stream_connected", id: "quiet"), revision: UUID())
        #expect(count == 0)
    }

    /// A new daemon instance forgets the dedup memory: its ids are not the old
    /// instance's ids.
    @Test func aNewInstanceForgetsDelivery() async {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: true)
        var count = 0
        notifier.attachForTest { _ in count += 1 }
        await notifier.notifyActivity(event("anomaly_detected"), revision: UUID())
        notifier.resetDelivery()
        await notifier.notifyActivity(event("anomaly_detected"), revision: UUID())
        #expect(count == 2)
    }

    /// Turning it off stops delivery immediately.
    @Test func disablingStopsDelivery() async {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: true)
        var count = 0
        notifier.attachForTest { _ in count += 1 }
        await notifier.setEnabled(false)
        await notifier.notifyActivity(event("anomaly_detected"), revision: UUID())
        #expect(count == 0)
    }

    /// A refusal is explained rather than silently swallowed.
    @Test func aDeniedPermissionExplainsItself() async {
        let notifier = SystemNotifier()
        await notifier.requestAuthorizationForTest(granted: false)
        #expect(notifier.authorization == .denied)
        #expect(notifier.refusalReason != nil)
        #expect(!notifier.enabled)
    }
}

extension SystemNotifier {
    /// Test-only: set the permission outcome without a real notification centre.
    func requestAuthorizationForTest(granted: Bool) async {
        attachForTest { _ in }
        applyAuthorizationForTest(granted: granted)
    }
}
