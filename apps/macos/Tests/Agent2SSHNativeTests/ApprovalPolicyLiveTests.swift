import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M6_POLICY_DAEMON"] != nil,
                "Use the isolated M6-04 daemon fixture"))
struct ApprovalPolicyLiveTests {
    @Test func savesAndPreviewsAcrossRestartWithoutRunningCommand() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let profile = settings.directory
        let home = try #require(environment["HOME"])
        let daemonPath = try #require(environment["AGENT2SSH_M6_POLICY_DAEMON"])
        try #require(profile.deletingLastPathComponent().lastPathComponent.hasPrefix("a2s-m6-policy-"))
        try #require(home == profile.deletingLastPathComponent().appending(path: "home").path)
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)
        let file = profile.appending(path: "policy.toml")
        let marker = profile.appending(path: "would-have-run")
        let baseline = """
            future_field = "must survive"
            [approval]
            mode = "ask"
            [[approval.policies]]
            name = "baseline"
            ttl_secs = 60
            future = { kept = true }
            """
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try baseline.write(to: file, atomically: true, encoding: .utf8)
        try """
            {"schema_version":1,"hosts":[{"name":"synthetic","host":"127.0.0.1","tags":["qa"]}]}
            """.write(to: profile.appending(path: "hosts.json"), atomically: true, encoding: .utf8)

        func launch() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: daemonPath)
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            return process
        }
        func stop(_ process: Process) {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
        }
        var daemon = try launch()
        defer { stop(daemon) }
        try await waitUntil { await listening(settings.baseURL, pid: daemon.processIdentifier) }
        let workspace = Workspace()
        defer { workspace.stop() }
        workspace.start()
        try await waitUntil { workspace.approvalPolicyClient != nil && workspace.hosts.contains { $0.name == "synthetic" } }
        let client = try #require(workspace.approvalPolicyClient)
        let store = workspace.approvalPolicies
        await store.reload(client)
        #expect(store.snapshot?.source == "policy.toml")
        #expect(store.rules.first?.policy.ttlSecs == 60)

        let rule = ApprovalPolicyRule(policy: ApprovalPolicy(name: "QA match", hosts: ["synthetic"], tags: ["qa"],
            minRisk: "low", commandPattern: "echo *", requiresApproval: false, ttlSecs: 42))
        store.update(rule, id: nil)
        store.moveSelected(-1)
        store.makePlan(client.target)
        let cancelled = try #require(store.pending)
        store.cancelPlan()
        await store.save(cancelled, using: client)
        #expect(try String(contentsOf: file, encoding: .utf8) == baseline)

        let command = "echo synthetic > \(marker.path)"
        let before = try await client.preview(
            ApprovalPolicyPreviewRequest(host: "synthetic", command: command, rules: store.rules))
        #expect(before.matchedIndex == 0)
        #expect(before.matchedPolicy == "QA match")
        #expect(before.tags.contains("qa"))
        #expect(!before.requiresApproval)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(try String(contentsOf: file, encoding: .utf8) == baseline)

        let selected = try #require(store.rows.first)
        var disabled = selected.rule
        disabled.enabled = false
        store.update(disabled, id: selected.id)
        store.makePlan(client.target)
        try await store.save(#require(store.pending), using: client)
        #expect(store.status == .saved)
        let after = try await client.preview(
            ApprovalPolicyPreviewRequest(host: "synthetic", command: command, rules: store.rules))
        #expect(after.matchedIndex == 1)
        #expect(after.matchedPolicy == "baseline")
        #expect(after.requiresApproval)
        #expect(after.ttlSecs == 60)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(workspace.approvals.isEmpty)
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("must survive"))
        #expect(saved.contains("kept = true"))

        var enabled = disabled
        enabled.enabled = true
        let row = try #require(store.rows.first)
        enabled.origin = row.rule.origin
        store.update(enabled, id: row.id)
        store.makePlan(client.target)
        let stale = try #require(store.pending)
        let external = ApprovalPolicyEdit(revision: stale.edit.revision, rules: Array(store.rules.dropFirst()))
        let written = try await client.write(external)
        await store.save(stale, using: client)
        #expect(store.status == .conflict)
        #expect(store.external == written)
        #expect(store.rules.first?.policy.name == "QA match")
        await store.reload(client, discardingDraft: true)
        #expect(store.rules.map(\.policy.name) == ["baseline"])

        stop(daemon)
        try await waitUntil { !workspace.available }
        store.connectionChanged(workspace.approvalPolicyTarget)
        #expect(!client.isCurrent())
        daemon = try launch()
        try await waitUntil { await listening(settings.baseURL, pid: daemon.processIdentifier) }
        await workspace.rediscoverDaemon()
        try await waitUntil { workspace.approvalPolicyTarget != client.target && workspace.approvalPolicyClient != nil }
        let restartedClient = try #require(workspace.approvalPolicyClient)
        await store.reload(restartedClient)
        #expect(store.rules.map(\.policy.name) == ["baseline"])
        #expect(workspace.approvals.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    private func listening(_ address: URL, pid: Int32) async -> Bool {
        var request = URLRequest(url: address.appending(path: "health"))
        request.timeoutInterval = 0.5
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let health = try? Daemon.decode(Health.self, from: data) else { return false }
        return health.ok && health.pid == Int(pid)
    }

    private func waitUntil(_ check: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(12)
        while !(await check()) {
            if ContinuousClock.now >= end { throw DaemonError(message: "M6-04 real daemon fixture timed out") }
            try await Task.sleep(for: .milliseconds(80))
        }
    }
}
