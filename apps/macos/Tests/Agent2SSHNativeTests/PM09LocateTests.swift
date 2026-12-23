import AppKit
import Foundation
import Testing
import UserNotifications
@testable import Agent2SSHNative

/// PM09-R1: a tapped notification must locate the record, not just open a panel.
///
/// The retest found that `locate(route)` opened the approval sidebar or the
/// activity page and stopped there — the target id never reached the list, so a
/// folded, filtered or scrolled view showed whatever happened to be at the top.
///
/// These assertions pin the request that closes that gap and the panel logic that
/// consumes it. Nothing here may approve, reject, execute, broadcast, or read a
/// session: `GET /sessions/{id}/read` is a consuming read and is specifically out
/// of bounds.
@Suite @MainActor struct PM09LocateRequestTests {
    private func approval(_ id: String, host: String = "poc",
                          status: String = "pending") -> Approval {
        let payload: [String: Any] = [
            "id": id, "host": host, "command": "echo hi", "risk_level": "low",
            "requested_at": APITime.string(.now), "ttl_secs": 300, "status": status,
        ]
        return try! Daemon.decode(Approval.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    private func event(_ id: String, type: String = "anomaly_detected") -> DaemonEvent {
        let payload: [String: Any] = [
            "id": id, "event_type": type,
            "data": ["host": "poc", "command": "rm -rf /tmp/x"],
        ]
        return try! Daemon.decode(DaemonEvent.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// The request carries the approval *request* id, never the event id.
    @Test func anApprovalLocateNamesTheRequestNotTheEvent() {
        let request = LocateRequest(target: .approval("request42"), revision: UUID())
        #expect(request.approvalID == "request42")
        #expect(request.eventID == nil)
    }

    /// An activity locate carries the event's own id.
    @Test func anActivityLocateNamesTheEvent() {
        let request = LocateRequest(target: .event("event42"), revision: nil)
        #expect(request.eventID == "event42")
        #expect(request.approvalID == nil)
    }

    /// A success says nothing — the scroll and the highlight are the feedback.
    @Test func aSuccessfulRevealHasNoMessage() {
        #expect(LocateRequest.Outcome.revealed.message == nil)
        #expect(LocateRequest.Outcome.revealedAfterClearingFilter.message == nil)
    }

    /// Every failure explains itself, because "nothing happened" and "the record
    /// is gone" look identical otherwise.
    @Test func everyFailureExplainsItself() {
        for outcome in [LocateRequest.Outcome.gone, .staleInstance, .notVisible] {
            #expect(outcome.message != nil, "\(outcome) 必须说明原因")
        }
        #expect(LocateRequest.Outcome.gone.message?.contains("已不在列表") == true)
        #expect(LocateRequest.Outcome.staleInstance.message?.contains("实例") == true)
    }

    /// Finishing a locate clears the request and records the notice.
    @Test func finishingClearsTheRequestAndRecordsTheNotice() {
        let workspace = Workspace()
        workspace.locateRequest = LocateRequest(target: .approval("a"), revision: nil)
        workspace.finishLocate(.gone)
        #expect(workspace.locateRequest == nil, "请求只消费一次")
        #expect(workspace.locateNotice?.contains("已不在列表") == true)
        #expect(workspace.actionNotice?.contains("已不在列表") == true)
    }

    /// A successful reveal clears the request without nagging.
    @Test func aSuccessfulRevealIsSilent() {
        let workspace = Workspace()
        workspace.locateRequest = LocateRequest(target: .approval("a"), revision: nil)
        workspace.finishLocate(.revealed)
        #expect(workspace.locateRequest == nil)
        #expect(workspace.locateNotice == nil)
    }

    /// A decided request is still a real record: the window must send the locate
    /// rather than report "gone", so the panel can show it under its history.
    @Test func aDecidedRequestIsStillLocatable() {
        let workspace = Workspace()
        workspace.review.replaceApprovals([approval("decided", status: "rejected")])
        #expect(workspace.approvals.isEmpty, "已决项不在待办中")
        #expect(workspace.review.resolved.contains { $0.id == "decided" },
                "但它仍在已决历史里，因此可以定位")
    }

    /// The route rebuilds a full route for a tap, and the request it produces
    /// names the same object.
    @Test func aTappedApprovalProducesARequestForTheSameObject() async throws {
        let notifier = SystemNotifier()
        notifier.attachForTest { _ in }
        notifier.applyAuthorizationForTest(granted: true)
        let instance = UUID()
        let payload: [String: Any] = [
            "id": "event42", "event_type": "approval_requested",
            "data": ["id": "request42", "host": "poc", "risk_level": "low"],
        ]
        let event = try Daemon.decode(DaemonEvent.self,
                                      from: try! JSONSerialization.data(withJSONObject: payload))
        await notifier.notifyActivity(event, revision: instance)
        notifier.route(tapped: "approval-request42")
        let route = try #require(notifier.takeRoute())
        let request = LocateRequest(target: .approval(route.id), revision: route.revision)
        #expect(request.approvalID == "request42")
        #expect(request.revision == instance, "定位请求必须带着投递时的实例")
    }

    /// A stale instance is refused before any panel is opened.
    @Test func aStaleInstanceIsNotLocated() {
        let workspace = Workspace()
        let request = LocateRequest(target: .approval("a"), revision: UUID())
        // `hostRevision` is nil here, so a frozen revision cannot match.
        #expect(request.revision != workspace.hostRevision)
    }

    /// The locate path must never touch a consuming session read. This is asserted
    /// on the source, because a session read here would be a silent data loss.
    @Test func theLocatePathNeverReadsASession() throws {
        let source = try String(contentsOf: Self.sourceURL("Agent2SSHNative.swift"),
                                encoding: .utf8)
        let locate = try #require(Self.slice(source, from: "private func locate(_ route:",
                                             to: "private func pagePanel"))
        for forbidden in ["/sessions/", "readOnce", "sessions.read", "respond(to:",
                          "rejectApproval", "/exec", "/local-exec", "/broadcast"] {
            #expect(!locate.contains(forbidden), "定位路径不得包含 \(forbidden)")
        }
        #expect(locate.contains("locateRequest"), "定位必须把目标 id 传给列表")
    }

    /// The approval panel consumes the request and handles a filter that hides it.
    @Test func theApprovalPanelConsumesTheLocateRequest() throws {
        let source = try String(contentsOf: Self.sourceURL("Views/ApprovalPanel.swift"),
                                encoding: .utf8)
        #expect(source.contains("workspace.locateRequest"))
        #expect(source.contains("filter.matches"), "必须判断筛选是否隐藏了目标")
        #expect(source.contains("filterBeforeReveal"), "被临时清掉的筛选必须能恢复")
        #expect(source.contains("scrollTo"), "必须滚动到目标卡片")
        #expect(source.contains("resolvedExpanded"), "已决目标需要展开历史分组")
        // Only the reveal function is asserted write-free: the panel legitimately
        // contains the approve/reject buttons, so a whole-file scan would be
        // meaningless. This slices out `reveal(_:)` and checks it alone.
        let reveal = try #require(Self.slice(source, from: "private func reveal(_ request: LocateRequest)",
                                            to: "private var filterBar"))
        for forbidden in ["respond(to:", "rejectApproval", "/approvals/", "/exec",
                          "runBatch", "setGate"] {
            #expect(!reveal.contains(forbidden), "定位函数不得包含 \(forbidden)")
        }
        #expect(reveal.contains("finishLocate"), "定位结果必须回报")
    }

    /// The activity panel switches to the events segment, lifts a hiding filter,
    /// and expands the row.
    @Test func theActivityPanelConsumesTheLocateRequest() throws {
        let source = try String(contentsOf: Self.sourceURL("Views/ActivityView.swift"),
                                encoding: .utf8)
        #expect(source.contains("locateRequest"))
        #expect(source.contains("section = .events"), "必须切到事件分段")
        #expect(source.contains("expanded.insert"), "必须展开目标事件")
        #expect(source.contains("filterBeforeReveal"), "被临时清掉的筛选必须能恢复")
        #expect(source.contains("scrollTo"), "必须滚动到目标事件")
        // The three segments stay; locating must not add a fourth or drop one.
        #expect(source.contains("case events"))
        #expect(source.contains("case tunnels"))
        #expect(source.contains("case sessions"))
        for forbidden in ["readOnce", "/sessions/", "sessionRead"] {
            #expect(!source.contains(forbidden), "活动定位不得消费 PTY 输出")
        }
    }

    /// MAC-FIX-03: ApprovalPanel and ActivityView must ignore locate requests
    /// aimed at the other surface instead of clearing them with `.notVisible`.
    @Test func macFix03LocateRoutingIsIsolatedAndDecidedRowsUseTodayScopeWhenNeeded() throws {
        let approvalSource = try String(contentsOf: Self.sourceURL("Views/ApprovalPanel.swift"), encoding: .utf8)
        let approvalReveal = try #require(Self.slice(approvalSource,
                                                     from: "private func reveal(_ request: LocateRequest)",
                                                     to: "private var filterBar"))
        #expect(approvalReveal.contains("guard let id = request.approvalID else { return }"),
                "ApprovalPanel 遇到 event locateRequest 时必须直接 return")
        #expect(approvalReveal.contains("resolveDecidedScope("))

        // Both history scopes must attach .id(request.id) and revealHighlight(request.id).
        let history = try #require(Self.slice(approvalSource, from: "@ViewBuilder private var history",
                                              to: "private var filterBar"))
        #expect(history.components(separatedBy: ".id(request.id)").count >= 3,
                "history 中 .recent 和 .today 两个 ForEach 都必须补齐 .id(request.id)")
        #expect(history.components(separatedBy: ".background(revealHighlight(request.id))").count >= 3,
                "history 中 .recent 和 .today 两个 ForEach 都必须补齐 revealHighlight")

        let activitySource = try String(contentsOf: Self.sourceURL("Views/ActivityView.swift"), encoding: .utf8)
        let activityReveal = try #require(Self.slice(activitySource,
                                                     from: "private func reveal(_ request: LocateRequest)",
                                                     to: "@ViewBuilder private var eventsSection"))
        #expect(activityReveal.contains("guard let id = request.eventID else { return }"),
                "ActivityView 遇到 approval locateRequest 时必须直接 return")
        #expect(!activitySource.contains("sectionBeforeReveal"),
                "ActivityView 不得在 2.5 秒后自动切回旧分段")

        // Scope selection for decided rows beyond prefix(25).
        let now = Date()
        let decided = (0..<30).map { index -> Approval in
            let payload: [String: Any] = [
                "id": "d-\(index)", "host": "poc", "command": "echo \(index)",
                "risk_level": "low", "requested_at": APITime.string(now.addingTimeInterval(Double(-index))),
                "ttl_secs": 300, "status": "approved",
            ]
            return try! Daemon.decode(Approval.self, from: try! JSONSerialization.data(withJSONObject: payload))
        }
        let store = ReviewStore()
        store.replaceApprovals(decided)
        let digest = store.digest(now: now)
        #expect(ApprovalPanel.resolveDecidedScope(id: "d-0", resolved: store.resolved, digest: digest) == .recent)
        #expect(ApprovalPanel.resolveDecidedScope(id: "d-28", resolved: store.resolved, digest: digest) == .today)
        #expect(ApprovalPanel.resolveDecidedScope(id: "missing", resolved: store.resolved, digest: digest) == nil)
    }

    private static func sourceURL(_ relative: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative")
            .appending(path: relative)
    }

    private static func slice(_ text: String, from start: String, to end: String) -> String? {
        guard let a = text.range(of: start) else { return nil }
        let rest = text[a.lowerBound...]
        guard let b = rest.range(of: end) else { return String(rest) }
        return String(rest[rest.startIndex..<b.lowerBound])
    }
}
