import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M803_ROOT"] != nil,
                             "Run apps/macos/scripts/m8-03-live.py"))
@MainActor
struct M803LiveTests {
    private let environment = ProcessInfo.processInfo.environment

    @Test func receivesRealTrafficAndStopsSendingWhileApprovalIsPending() async throws {
        let settings = try DaemonSettings(environment: environment)
        let root = try fixtureRoot()
        let expectedProfile = root.appending(path: "local/profile", directoryHint: .isDirectory)
        try #require(settings.directory.resolvingSymlinksInPath().path == expectedProfile.resolvingSymlinksInPath().path)
        let local = Daemon(settings: settings)
        let localHealth = try await local.prepare()
        let localRevision = try #require(localHealth.revision)
        let helper = DaemonManagementCLI(settings: settings, environment: environment)
        let registry = try await helper.registry()
        let (remote, remoteBinding) = try await local.bindRemoteWorkflow(
            alias: "qa-peer", registry: registry.revision, revision: localRevision)
        try #require(remoteBinding.nonFile == true)
        let revision = try #require(remoteBinding.health.revision)
        let store = TunnelStore()
        store.bind(remote, revision: revision, capabilities: Set(remoteBinding.health.capabilities ?? []))
        let hosts = Set(["poc", "m8-bastion"])
        let targetPort = try #require(environment["AGENT2SSH_M803_TARGET_PORT"].flatMap(Int.init))
        let approvalPort = try #require(environment["AGENT2SSH_M803_APPROVAL_PORT"].flatMap(Int.init))

        let locked = socket(AF_INET, SOCK_STREAM, 0)
        try #require(locked >= 0)
        var heldDescriptor: Int32? = locked
        defer { if let heldDescriptor { close(heldDescriptor) } }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(locked, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(bound == 0)
        try #require(listen(locked, 1) == 0)
        var addressLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(locked, $0, &addressLength)
            }
        }
        try #require(named == 0)
        let conflictPort = Int(UInt16(bigEndian: address.sin_port))

        let batch = TunnelBatch(host: "poc", revision: revision, service: "qa-peer")
        batch.drafts = [
            draft(bind: 0, target: targetPort, via: "m8-bastion"),
            draft(bind: 0, target: targetPort, direction: .remote),
            draft(bind: conflictPort, target: targetPort),
        ]
        batch.review(hosts: hosts, existing: [], listeningPorts: [:])
        let ids = batch.plan.map(\.id)
        try #require(ids.count == 3)
        await submit(batch, through: store)
        guard case .created(let localRule) = batch.results[ids[0]],
              case .created(let reverseRule) = batch.results[ids[1]],
              case .failed(let conflict) = batch.results[ids[2]] else {
            Issue.record("Expected two successful rules and one confirmed conflict")
            return
        }
        #expect(localRule.via == "m8-bastion")
        #expect(reverseRule.direction == .remote)
        #expect(conflict.contains("failed to bind 127.0.0.1:\(conflictPort)"))
        try await assertTraffic([localRule.id, reverseRule.id], remote: remote, revision: revision)

        close(locked)
        heldDescriptor = nil
        batch.reviewRetry()
        #expect(batch.plan.map(\.id) == [ids[2]])
        await submit(batch, through: store)
        guard case .created(let retried) = batch.results[ids[2]] else {
            Issue.record("The released port should be created on retry")
            return
        }
        try await assertTraffic([retried.id], remote: remote, revision: revision)

        let cancellation = TunnelBatch(host: "poc", revision: revision, service: "qa-peer")
        cancellation.drafts = [draft(bind: approvalPort, target: targetPort), draft(bind: 0, target: targetPort)]
        cancellation.review(hosts: hosts, existing: [], listeningPorts: [:])
        let cancelIDs = cancellation.plan.map(\.id)
        let submission = Task { await submit(cancellation, through: store) }
        let approval: Approval
        do {
            approval = try await pendingApproval(for: approvalPort, remote: remote, revision: revision)
        } catch {
            cancellation.cancel()
            await submission.value
            throw error
        }
        cancellation.cancel()
        _ = try await remote.post(Acknowledgment.self, "/approvals/\(approval.id)/approve",
                                  body: [String: String](), revision: revision)
        await submission.value
        guard case .created(let current) = cancellation.results[cancelIDs[0]],
              case .unsent = cancellation.results[cancelIDs[1]] else {
            Issue.record("Cancellation should preserve the approved rule and stop the next one")
            return
        }
        try await assertTraffic([current.id], remote: remote, revision: revision)
        let peerRules = try await remote.get([ForwardRule].self, "/forwards", revision: revision)
        let localRules = try await local.get([ForwardRule].self, "/forwards", revision: localRevision)
        #expect(peerRules.count == 4)
        #expect(localRules.isEmpty)
    }

    @Test func clearsCrashedIdentityAndDecryptsOnlyToNewFile() async throws {
        let root = try fixtureRoot()
        var stoppedEnvironment = environment
        let staleProfile = root.appending(path: "stale/profile")
        stoppedEnvironment["AGENT2SSH_CONFIG_DIR"] = staleProfile.path
        stoppedEnvironment["AGENT2SSH_DAEMON_ADDR"] = try #require(environment["AGENT2SSH_M803_STALE_ADDR"])
        let offline = DaemonManagementCLI(settings: try DaemonSettings(environment: stoppedEnvironment),
                                           environment: stoppedEnvironment)
        let bridge = OfflineMaintenanceCLI(helper: offline)
        let stale = try await offline.localStatus()
        try #require(stale.state == .stale)
        try #require(stale.staleInstance != nil)
        try await bridge.clearStale(stale)
        let stopped = try await offline.localStatus()
        #expect(stopped.state == .notRunning)
        await #expect(throws: OfflineMaintenanceCLI.Issue.changed) { try await bridge.clearStale(stale) }

        let source = URL(fileURLWithPath: try #require(environment["AGENT2SSH_M803_BACKUP_PATH"]))
        let password = try #require(environment["AGENT2SSH_M803_BACKUP_PASSWORD"])
        let output = root.appending(path: "decrypted.json")
        let original = try Data(contentsOf: source)
        let profileFile = staleProfile.appending(path: "hosts.json")
        let config = try Data(contentsOf: profileFile)
        await #expect(throws: OfflineMaintenanceCLI.Issue.backupAuthentication) {
            try await bridge.decryptBackup(input: source, output: output, password: "wrong-fixture-passphrase")
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        try await bridge.decryptBackup(input: source, output: output, password: password)
        let plaintext = try Data(contentsOf: output)
        let object = try #require(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        let entries = try #require(object["files"] as? [[String: Any]])
        #expect(entries.contains { $0["path"] as? String == "hosts.json" })
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        await #expect(throws: OfflineMaintenanceCLI.Issue.outputExists) {
            try await bridge.decryptBackup(input: source, output: output, password: password)
        }
        await #expect(throws: OfflineMaintenanceCLI.Issue.outputExists) {
            try await bridge.decryptBackup(input: source, output: source, password: password)
        }
        #expect(try Data(contentsOf: output) == plaintext)
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: profileFile) == config)

        let registration = root.appending(path: "_agent2ssh")
        try await bridge.exportCompletions(.zsh, to: registration)
        let contents = try String(contentsOf: registration, encoding: .utf8)
        #expect(contents.contains("agent2ssh"))
        await #expect(throws: OfflineMaintenanceCLI.Issue.outputExists) {
            try await bridge.exportCompletions(.bash, to: registration)
        }
        #expect(try String(contentsOf: registration, encoding: .utf8) == contents)

        let local = DaemonManagementCLI(settings: try DaemonSettings(environment: environment), environment: environment)
        let preview = try await OfflineMaintenanceCLI(helper: local).retagPreview()
        #expect(preview.legacyEntries.isEmpty)
    }

    @Test func realLegacyStoreOnlyChangesAfterReviewedConfirmation() async throws {
        let directory = try fixtureRoot().appending(path: "legacy", directoryHint: .isDirectory)
        let files = ["hosts.json", "secrets.enc"].map { directory.appending(path: $0) }
        let before = try files.map { try Data(contentsOf: $0) }
        var env = environment
        let password = try #require(env["AGENT2SSH_M803_LEGACY_PASSWORD"])
        env.removeValue(forKey: "AGENT2SSH_M803_LEGACY_PASSWORD")
        env["AGENT2SSH_CONFIG_DIR"] = directory.path
        env["AGENT2SSH_SECRETS_BACKEND"] = "encrypted"
        env["AGENT2SSH_AUTO_UNLOCK"] = "0"
        let helper = DaemonManagementCLI(settings: try DaemonSettings(environment: env), environment: env)
        let cli = OfflineMaintenanceCLI(helper: helper)
        let plan = try await cli.retagPreview()
        #expect(plan.upgradableRefs == 1)
        #expect(try files.map { try Data(contentsOf: $0) } == before)
        await #expect(throws: OfflineMaintenanceCLI.Issue.locked) { try await cli.applyRetag(plan) }
        await #expect(throws: OfflineMaintenanceCLI.Issue.locked) {
            try await cli.applyRetag(plan, legacyPassword: "incorrect-synthetic-password")
        }
        #expect(try files.map { try Data(contentsOf: $0) } == before)
        try await cli.applyRetag(plan, legacyPassword: password)
        let changed = try await cli.retagPreview()
        #expect(changed.legacyEntries.isEmpty && changed.upgradableRefs == 0)
    }

    private func fixtureRoot() throws -> URL {
        let path = try #require(environment["AGENT2SSH_M803_ROOT"])
        try #require(path.hasPrefix("/private/tmp/a8-03-"))
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func draft(bind: Int, target: Int, via: String = "",
                       direction: ForwardRule.Direction = .local) -> TunnelEditorDraft {
        var draft = TunnelEditorDraft(host: "poc")
        draft.bindPort = String(bind)
        draft.targetPort = String(target)
        draft.via = via
        draft.direction = direction
        return draft
    }

    private func submit(_ batch: TunnelBatch, through store: TunnelStore) async {
        await batch.submit(isCurrent: { true },
            existing: { try await store.rulesForBatch(revision: batch.revision) },
            create: { try await store.createForBatch($0.request, via: $0.via, revision: batch.revision) })
    }

    private func assertTraffic(_ ids: [UUID], remote: Daemon, revision: UUID) async throws {
        let stats = try await remote.get([ForwardStats].self, "/forwards/stats", revision: revision)
        let expected = Data(Array("M8-03 native forwards".utf8) + [0, 255, 10])
        for id in ids {
            let port = try #require(stats.first { $0.id == id }?.listeningPort)
            let url = try #require(URL(string: "http://127.0.0.1:\(port)/"))
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            let (bytes, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(bytes == expected)
        }
    }

    private func pendingApproval(for port: Int, remote: Daemon, revision: UUID) async throws -> Approval {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let approvals = try await remote.get([Approval].self, "/approvals", revision: revision)
            if let approval = approvals.first(where: {
                $0.status == "pending" && $0.command.hasPrefix("forward local \(port):")
            }) { return approval }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw DaemonError(message: "No approval for fixture forward")
    }
}
