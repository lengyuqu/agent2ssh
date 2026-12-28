import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07306RecentSSHFailuresTests {
    private let alpha = Host(name: "alpha", host: "192.0.2.1")
    private let beta = Host(name: "beta", host: "192.0.2.2")
    private let zero = Date(timeIntervalSince1970: 100_000)
    private let refused = SSHConnectionFailure(raw: "Connection refused", traceID: "example")

    @Test func boundsHistoryByTimeAndNumberAndRetainsTheLatestFailurePerHost() {
        var store = RecentSSHFailures()
        for index in 0...RecentSSHFailures.limit {
            let attempt = store.begin(host: "host-\(index)", route: "route-\(index)")
            store.finish(attempt, with: .failed(refused), now: zero.addingTimeInterval(Double(index)))
        }
        let newest = "host-\(RecentSSHFailures.limit)"
        let later = zero.addingTimeInterval(100)
        let original = store.recent(at: later)
        #expect(original.count == RecentSSHFailures.limit)
        #expect(original.first?.host == newest)
        #expect(!original.contains { $0.host == "host-0" })

        let retry = store.begin(host: "host-1", route: "route-1")
        let timedOut = SSHConnectionFailure(raw: "SSH handshake did not finish within 10s")
        store.finish(retry, with: .failed(timedOut), now: later)
        let retried = store.recent(at: later)
        #expect(retried.count == RecentSSHFailures.limit)
        #expect(retried.first?.host == "host-1")
        #expect(retried.first?.reason.kind == .timeout)
        #expect(store.recent(at: later.addingTimeInterval(RecentSSHFailures.window)).isEmpty)
    }

    @Test func successClearsItsRouteAndLateOrCancelledAttemptsCannotReplaceIt() {
        var store = RecentSSHFailures()
        let first = store.begin(host: "alpha", route: "route-1")
        store.finish(first, with: .failed(refused), now: zero)
        let cancelled = store.begin(host: "alpha", route: "route-1")
        store.finish(cancelled, with: .ignored, now: zero)
        #expect(store.recent(at: zero).first?.id == first.id)

        let pending = store.begin(host: "alpha", route: "route-1")
        let success = store.begin(host: "alpha", route: "route-1")
        store.finish(success, with: .connected, now: zero)
        store.finish(pending, with: .failed(refused), now: zero)
        #expect(store.recent(at: zero).isEmpty)

        let replacedRoute = store.begin(host: "alpha", route: "route-1")
        store.reconcile(hosts: ["alpha"]) { _ in "route-2" }
        store.finish(replacedRoute, with: .failed(refused), now: zero)
        #expect(store.recent(at: zero).isEmpty)
    }

    @Test func refusesPolicyServiceAndCancellationResults() {
        for message in [
            "Command rejected by approver", "Approval request timed out", "Command blocked by policy",
            "SSH connect cancelled", "Cancelled while connecting", "Remote service registration changed; select it again.",
            "Server shutting down", "unknown host profile"
        ] {
            #expect(RecentSSHFailures.failure(raw: message, traceID: nil) == nil)
        }
        guard case .ignored = RecentSSHFailures.retainedOutcome(URLError(.cancelled)) else {
            Issue.record("Cancellation was recorded")
            return
        }
        let approval = DaemonError(message: "Connect failed", status: 400, code: "approval_rejected")
        guard case .ignored = RecentSSHFailures.retainedOutcome(approval) else {
            Issue.record("Approval rejection was recorded")
            return
        }
        let service = DaemonError(message: "Connection refused", status: 503)
        guard case .ignored = RecentSSHFailures.retainedOutcome(service) else {
            Issue.record("Unrelated service outage was recorded")
            return
        }
        let rejected = DaemonError(message: "Connection refused", status: 400, traceId: "example")
        guard case .failed(let reason) = RecentSSHFailures.retainedOutcome(rejected) else {
            Issue.record("SSH refusal was not recorded")
            return
        }
        #expect(reason == refused)
    }

    @Test func terminalOutcomeReachesTheWorkspaceAndSurvivesPaneClosure() throws {
        let (workspace, daemon) = try fixture()
        #expect(workspace.recentSSHFailures(at: .now).isEmpty)
        workspace.openTerminal(for: alpha.name)
        let failed = try #require(workspace.terminal)
        failed.handleControl(#"{"type":"error","error":"Connection refused"}"#,
                             daemon: daemon, revision: nil, capabilities: [])
        workspace.tabs.remove(failed)

        workspace.openTerminal(for: beta.name)
        let betaPane = try #require(workspace.terminal)
        betaPane.handleControl(#"{"type":"connected"}"#, daemon: daemon, revision: nil, capabilities: [])
        betaPane.handleControl(#"{"type":"error","error":"Connection refused"}"#,
                               daemon: daemon, revision: nil, capabilities: [])
        workspace.tabs.remove(betaPane)
        #expect(workspace.recentSSHFailures(at: .now).map(\.host) == [alpha.name])
        #expect(OverviewModel.snapshot(workspace).card(.anomalies)?.state == .empty)

        let recorded = try #require(workspace.recentSSHFailures(at: .now).first)
        workspace.openTerminal(for: alpha.name)
        let retry = try #require(workspace.terminal)
        workspace.tabs.remove(retry)
        // The pane was closed before the daemon's opening result.
        retry.handleControl(#"{"type":"error","error":"Connection refused"}"#,
                            daemon: daemon, revision: nil, capabilities: [])
        #expect(workspace.recentSSHFailures(at: .now).first?.id == recorded.id)
        workspace.openTerminal(for: alpha.name)
        let recovered = try #require(workspace.terminal)
        recovered.handleControl(#"{"type":"connected"}"#, daemon: daemon, revision: nil, capabilities: [])
        workspace.tabs.remove(recovered)
        #expect(workspace.recentSSHFailures(at: .now).isEmpty)
    }

    @Test func deletionRenameAndAReplacementDaemonInvalidateHistory() throws {
        let (workspace, daemon) = try fixture()
        defer { workspace.tabs.endAll() }
        func failAlpha() throws {
            workspace.openTerminal(for: alpha.name, newTab: true)
            let pane = try #require(workspace.terminal)
            pane.handleControl(#"{"type":"error","error":"Connection refused"}"#,
                               daemon: daemon, revision: nil, capabilities: [])
            workspace.tabs.remove(pane)
        }
        try failAlpha()
        let first = try #require(workspace.recentSSHFailures(at: .now).first)
        #expect(workspace.recentSSHFailureRoute(first)?.host == alpha)
        var renamed = alpha
        renamed.name = "renamed"
        workspace.hosts = [renamed, beta]
        #expect(workspace.recentSSHFailureRoute(first) == nil)
        workspace.hosts = [alpha]
        #expect(workspace.recentSSHFailures(at: .now).isEmpty)
        try failAlpha()
        workspace.hosts = []
        #expect(workspace.recentSSHFailures(at: .now).isEmpty)
        workspace.hosts = [alpha]
        try failAlpha()
        let (otherWorkspace, _) = try fixture()
        #expect(otherWorkspace.recentSSHFailures(at: .now).isEmpty)
        workspace.seedForTest(hosts: [alpha], recoveryIdentity: ("/tmp/fixture", "next-instance"))
        #expect(workspace.recentSSHFailures(at: .now).isEmpty)
    }

    private func fixture() throws -> (Workspace, Daemon) {
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory(),
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50001",
        ])
        let daemon = Daemon(settings: settings)
        let workspace = Workspace(daemon: daemon)
        workspace.seedForTest(hosts: [alpha, beta], recoveryIdentity: ("/tmp/fixture", "first-instance"))
        return (workspace, daemon)
    }
}
