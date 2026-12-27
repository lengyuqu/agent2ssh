import Foundation
import Testing
import UserNotifications
@testable import Agent2SSHNative

@Suite @MainActor struct M1605NotificationTests {
    private func scope(service: String = "synthetic-alpha", registry: String = "fixture-registry",
                       daemon: UUID = UUID(), workspace: UUID = UUID(), revision: UUID = UUID(),
                       access: UUID = UUID()) -> RegisteredNotificationScope {
        RegisteredNotificationScope(service: service, registry: registry, daemonInstance: daemon,
                                    workspaceInstance: workspace, hostRevision: revision, accessEpoch: access)
    }

    private func event(_ id: String, kind: String = "approval_requested",
                       request: String? = "same-request") throws -> DaemonEvent {
        var data = ["host": "synthetic-host", "command": "synthetic private command",
                    "reason": "synthetic private reason"]
        data["id"] = request
        let payload: [String: Any] = ["event_type": kind, "id": id, "data": data]
        return try Daemon.decode(DaemonEvent.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    @Test func sameRequestAndActivityIDsStayIsolatedByServiceAndInstance() async throws {
        let notifier = SystemNotifier()
        var deliveries = [UNNotificationRequest]()
        notifier.attachForTest { deliveries.append($0) }
        notifier.applyAuthorizationForTest(granted: true)
        let alpha = scope()
        let beta = scope(service: "synthetic-beta", daemon: alpha.daemonInstance)
        let restarted = scope()
        let approval = try event("frame-one")
        let anomaly = try event("frame-one", kind: "anomaly_detected")

        for source in [alpha, beta, restarted] {
            await notifier.notifyRegisteredActivity(approval, scope: source, supportsActions: true)
            await notifier.notifyRegisteredActivity(try event("replay"), scope: source, supportsActions: true)
            await notifier.notifyRegisteredActivity(anomaly, scope: source, supportsActions: true)
            await notifier.notifyRegisteredActivity(anomaly, scope: source, supportsActions: true)
        }
        try #require(deliveries.count == 6)
        #expect(Set(deliveries.map(\.identifier)).count == 6)
        for (offset, source) in [alpha, beta, restarted].enumerated() {
            let approvalBanner = deliveries[offset * 2]
            let activityBanner = deliveries[offset * 2 + 1]
            for banner in [approvalBanner, activityBanner] {
                #expect(banner.identifier.hasPrefix("registered-"))
                #expect(banner.content.userInfo.isEmpty)
                for marker in ["synthetic", "same-request", "frame-one", "fixture-registry"] {
                    #expect(!banner.identifier.contains(marker))
                    #expect(!banner.content.title.contains(marker))
                    #expect(!banner.content.body.contains(marker))
                }
                notifier.route(tapped: banner.identifier, category: banner.content.categoryIdentifier)
                let tapped = try #require(notifier.takeRoute())
                #expect(tapped.registeredScope == source)
                #expect(tapped.revision == source.hostRevision)
                #expect(tapped.decision == nil)
                #expect(tapped.id == (banner.identifier == approvalBanner.identifier ? "same-request" : "frame-one"))
            }
            #expect(approvalBanner.content.categoryIdentifier == SystemNotifier.approvalCategory)
            #expect(activityBanner.content.categoryIdentifier.isEmpty)
        }
    }

    @Test func existingAuthorizationAndLocatableRecordsControlDelivery() async throws {
        let notifier = SystemNotifier()
        var deliveries = [UNNotificationRequest]()
        notifier.attachForTest { deliveries.append($0) }
        let source = scope()
        let approval = try event("frame-one")
        notifier.applyAuthorizationForTest(granted: false)
        await notifier.notifyRegisteredActivity(approval, scope: source, supportsActions: true)
        #expect(deliveries.isEmpty)
        notifier.applyAuthorizationForTest(granted: true)
        let nonRecords = try [event("gap", kind: "event_bus_lagged"), event("missing", request: nil),
                              event("connected", kind: "stream_connected")]
        for skipped in nonRecords {
            await notifier.notifyRegisteredActivity(skipped, scope: source, supportsActions: true)
        }
        #expect(deliveries.isEmpty)
        await notifier.notifyRegisteredActivity(approval, scope: source, supportsActions: false)
        let banner = try #require(deliveries.first)
        #expect(banner.content.categoryIdentifier.isEmpty)
        notifier.applyAuthorizationForTest(granted: false)
        notifier.route(tapped: banner.identifier)
        #expect(notifier.takeRoute() == nil)
        #expect(notifier.refusedRegisteredRoute?.issue == .changedAccess)
    }

    @Test func duplicateShortcutCannotOpenOrSubmitAnotherConfirmation() async throws {
        let notifier = SystemNotifier()
        var identifier: String?
        notifier.attachForTest { identifier = $0.identifier }
        notifier.applyAuthorizationForTest(granted: true)
        let source = scope()
        try await notifier.notifyRegisteredActivity(event("approval"), scope: source, supportsActions: true)
        let delivered = try #require(identifier)
        notifier.route(tapped: delivered, action: SystemNotifier.approveAction, category: SystemNotifier.approvalCategory)
        let requested = try #require(notifier.takeRoute())
        #expect(requested.decision == .approve)
        notifier.route(tapped: delivered, action: SystemNotifier.rejectAction, category: SystemNotifier.approvalCategory)
        #expect(notifier.takeRoute() == nil)
        #expect(notifier.refusedRegisteredRoute?.issue == .duplicate)

        let approval = fixtureApproval()
        let plan = ApprovalNotificationPlan(request: approval, revision: source.hostRevision,
                                            daemonInstance: source.daemonInstance.uuidString,
                                            workspaceInstance: source.workspaceInstance,
                                            serviceName: source.service, decision: .approve,
                                            registeredNotification: requested)
        let review = ApprovalNotificationReview()
        var submits = [ApprovalNotificationPlan]()
        try await review.open { plan }
        #expect(submits.isEmpty)
        try await review.confirm(plan.id) { submits.append($0) }
        try await review.confirm(plan.id) { submits.append($0) }
        #expect(submits == [plan])
    }

    @Test func aStaleOrOffscreenRegistrationAndPermissionChangeAreDistinguished() throws {
        let source = scope()
        try source.requireCurrent(source, presented: true, available: true, permitted: true)
        let changed = [
            scope(service: "synthetic-beta", daemon: source.daemonInstance, workspace: source.workspaceInstance,
                  revision: source.hostRevision, access: source.accessEpoch),
            scope(registry: "next-registry", daemon: source.daemonInstance, workspace: source.workspaceInstance,
                  revision: source.hostRevision, access: source.accessEpoch),
            scope(workspace: source.workspaceInstance, revision: source.hostRevision, access: source.accessEpoch),
            scope(daemon: source.daemonInstance, revision: source.hostRevision, access: source.accessEpoch),
            scope(daemon: source.daemonInstance, workspace: source.workspaceInstance, access: source.accessEpoch),
        ]
        for current in changed {
            #expect(throws: RegisteredNotificationIssue.changedService) {
                try source.requireCurrent(current, presented: true, available: true, permitted: true)
            }
        }
        #expect(throws: RegisteredNotificationIssue.changedService) {
            try source.requireCurrent(source, presented: false, available: true, permitted: true)
        }
        #expect(throws: RegisteredNotificationIssue.changedAccess) {
            try source.requireCurrent(source, presented: true, available: true, permitted: false)
        }
        #expect(throws: RegisteredNotificationIssue.changedAccess) {
            try source.requireCurrent(scope(daemon: source.daemonInstance, workspace: source.workspaceInstance,
                                            revision: source.hostRevision),
                                      presented: true, available: true, permitted: true)
        }
        #expect(throws: RegisteredNotificationIssue.unavailable) {
            try source.requireCurrent(source, presented: true, available: false, permitted: false)
        }
    }

    @Test func onlyTheSamePendingUnexpiredRequestCanBeLocatedOrReviewed() throws {
        let now = Date.now
        let request = fixtureApproval(now: now)
        let route = SystemNotifier.Route(kind: .approval, id: request.id, host: request.host, revision: UUID())
        #expect(try RegisteredNotificationApproval.pending(route: route, in: [request], now: now) == request)
        for snapshot in [[], [request.withStatus("approved")], [request.withStatus("rejected")],
                         [fixtureApproval(now: now.addingTimeInterval(-120))],
                         [fixtureApproval(host: "different-host", now: now)], [request, request]] {
            #expect(throws: RegisteredNotificationIssue.gone) {
                try RegisteredNotificationApproval.pending(route: route, in: snapshot, now: now)
            }
        }
        #expect(throws: RegisteredNotificationIssue.busy) {
            try RegisteredNotificationApproval.pending(route: route, in: [request], uncertain: [request.id], now: now)
        }
    }

    @Test func evictedSystemCallbackCannotTurnIntoALocalRoute() async throws {
        let notifier = SystemNotifier()
        var identifiers = [String]()
        notifier.attachForTest { identifiers.append($0.identifier) }
        notifier.applyAuthorizationForTest(granted: true)
        let source = scope()
        for id in 0...64 {
            try await notifier.notifyRegisteredActivity(event("frame", request: "request-\(id)"),
                                                        scope: source, supportsActions: true)
        }
        notifier.route(tapped: try #require(identifiers.first))
        #expect(notifier.takeRoute() == nil)
        #expect(notifier.refusedRegisteredRoute?.issue == .gone)
    }

    @Test func lockCheckRefusesLockedOrUnverifiableConsole() throws {
        try RegisteredNotificationSession.requireUnlocked(onConsole: true, locked: false)
        #expect(throws: RegisteredNotificationIssue.locked) {
            try RegisteredNotificationSession.requireUnlocked(onConsole: true, locked: true)
        }
        #expect(throws: RegisteredNotificationIssue.locked) {
            try RegisteredNotificationSession.requireUnlocked(onConsole: false, locked: false)
        }
        #expect(throws: RegisteredNotificationIssue.locked) {
            try RegisteredNotificationSession.requireUnlocked(onConsole: nil, locked: nil)
        }
    }

    private func fixtureApproval(host: String = "synthetic-host", now: Date = .now) -> Approval {
        Approval(id: "same-request", host: host, command: "echo fixture", riskLevel: "high",
                 requestedAt: APITime.string(now), ttlSecs: 60, status: "pending",
                 context: nil, rewrittenCommand: nil, revokedAt: nil)
    }
}
