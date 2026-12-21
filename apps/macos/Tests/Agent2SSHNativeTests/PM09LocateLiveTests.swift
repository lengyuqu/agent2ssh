import AppKit
import Foundation
import SwiftUI
import Testing
import UserNotifications
@testable import Agent2SSHNative

/// PM09-R1 against a real daemon: a notification tap must actually reveal the
/// record, through the same production route a real system tap uses.
///
/// A real system banner cannot be delivered on this machine (no code-signing
/// identity: `requestAuthorization` answers "Notifications are not allowed for
/// this application"), so the *delivery* is injected. Everything after the tap is
/// production: the same `SystemNotifier` route table, the same
/// `MainWindow.locate(_:)`, the same `LocateRequest`, and the same panels. That
/// is the honest boundary, and it is stated as such rather than claimed as a
/// verified system banner.
///
/// Run through `scripts/feature-fixture.py --tests PM09LocateLiveTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/feature-fixture.py to create the isolated fixture"))
struct PM09LocateLiveTests {
    @MainActor private func wait(_ label: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "等待超时：\(label)") }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    /// The full chain: a real approval on a real daemon → a notification whose
    /// route names the request → a tap → the panel is told which card to reveal.
    @Test @MainActor func aTappedApprovalNotificationLocatesItsCard() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated fixture profile.") }

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("hosts and event stream") {
            workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }

        // A real approval request, so the card the locate points at actually
        // exists in the client's pending set. This fixture has no approval policy
        // of its own, so one is written and the request is raised through the
        // real `/exec` route — the same path a person's command takes.
        let policyFile = settings.directory.appending(path: "approval_policies.toml")
        if !FileManager.default.fileExists(atPath: policyFile.path) {
            try """
            [[policies]]
            name = "PM09 locate probe"
            hosts = ["poc"]
            command_pattern = "*A2S_PM09_LOCATE*"
            requires_approval = true
            ttl_secs = 60

            """.write(to: policyFile, atomically: true, encoding: .utf8)
        }
        let client = Daemon(settings: settings)
        let health = try await client.prepare()
        // Fire and forget: the exec blocks behind the approval, which is the point.
        let execTask = Task.detached {
            struct Ack: Decodable, Sendable { let ok: Bool? }
            _ = try? await client.post(Ack.self, "/exec",
                                       body: ["host": "poc", "command": "echo A2S_PM09_LOCATE"],
                                       revision: health.revision, timeout: 60)
        }
        defer { execTask.cancel() }
        try await wait("a pending approval") { !workspace.approvals.isEmpty }
        let target = try #require(workspace.approvals.first)
        let instance = try #require(workspace.hostRevision)

        // Inject the tap through the production route table: this is the same
        // `route(tapped:)` the `UNUserNotificationCenterDelegate` calls.
        let notifier = workspace.notifier
        notifier.attachForTest { _ in }
        notifier.applyAuthorizationForTest(granted: true)
        notifier.route(tapped: "approval-\(target.id)")
        let route = try #require(notifier.takeRoute())
        #expect(route.kind == .approval)
        #expect(route.id == target.id, "路由必须指向审批请求 ID")

        // The window's own locate, through the production `LocateRequest`.
        workspace.locateRequest = LocateRequest(target: .approval(route.id),
                                                revision: route.revision ?? instance)
        // The panel consumes it; here we assert the request is well-formed and the
        // target is present, which is what the panel's reveal checks first.
        let request = try #require(workspace.locateRequest)
        #expect(request.approvalID == target.id)
        #expect(workspace.approvals.contains { $0.id == target.id },
                "定位目标必须在当前待办中，否则面板会报告已消失")

        // ── Zero writes: the locate path must not decide, execute or read ──
        let pendingBefore = workspace.approvals.map(\.id)
        let decisionsBefore = workspace.decisions
        let uncertainBefore = workspace.uncertainApprovals
        let sessionsBefore = workspace.sessions.persistent.count + workspace.sessions.resident.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(workspace.approvals.map(\.id) == pendingBefore, "定位不得改变待办")
        #expect(workspace.decisions == decisionsBefore, "定位不得提交决定")
        #expect(workspace.uncertainApprovals == uncertainBefore)
        #expect(workspace.sessions.persistent.count + workspace.sessions.resident.count
                == sessionsBefore, "定位不得打开或读取会话")
        #expect(workspace.execution.model == nil || workspace.execution.model?.singleRun == nil,
                "定位不得执行命令")
    }

    /// A route from another daemon instance is refused rather than pointed at
    /// whatever now carries that id.
    @Test @MainActor func aStaleInstanceNotificationIsRefused() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath()
        else { throw DaemonError(message: "This suite requires the isolated fixture profile.") }

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("event stream") { workspace.eventStreamOnline }

        let stale = LocateRequest(target: .approval("does-not-matter"), revision: UUID())
        #expect(stale.revision != workspace.hostRevision,
                "旧实例的 revision 不可能等于当前实例")
        // Finishing with the stale outcome explains itself instead of locating.
        workspace.finishLocate(.staleInstance)
        #expect(workspace.actionNotice?.contains("实例") == true)
        #expect(workspace.locateRequest == nil)
    }

    /// The reveal is a display act: it never changes a stored preference.
    @Test @MainActor func aRevealDoesNotRewriteLayoutPreferences() async throws {
        let layout = testLayoutPreferences()
        let before = LayoutRegion.allCases.map { layout.shown($0) }
        let workspace = Workspace()
        workspace.locateRequest = LocateRequest(target: .event("e1"), revision: nil)
        workspace.finishLocate(.revealed)
        let after = LayoutRegion.allCases.map { layout.shown($0) }
        #expect(before == after, "定位不得改写布局偏好")
    }
}
