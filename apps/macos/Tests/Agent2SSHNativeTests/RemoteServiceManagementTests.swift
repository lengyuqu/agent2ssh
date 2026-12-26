import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct RemoteServiceManagementTests {
    private nonisolated static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M8_01_FIXTURE"]

    @Test func restoredPolicyDraftRequiresTheOriginalRemoteOriginEvenWithIdenticalPolicyFiles() async throws {
        let source = ApprovalPolicyTarget(generation: UUID(), directory: "/fixture", editorSupported: true,
                                          recoveryOrigin: String(repeating: "a", count: 64))
        let other = ApprovalPolicyTarget(generation: UUID(), directory: source.directory, editorSupported: true,
                                         recoveryOrigin: String(repeating: "b", count: 64))
        let snapshot = ApprovalPolicySnapshot(source: "policy.toml", revision: "same", rules: [])
        var writes = 0
        func client(_ target: ApprovalPolicyTarget) -> ApprovalPolicyClient {
            ApprovalPolicyClient(target: target, isCurrent: { true }, read: { snapshot }, write: { _ in
                writes += 1
                return snapshot
            }, preview: { _ in throw CocoaError(.featureUnsupported) })
        }
        let first = ApprovalPolicyStore()
        await first.reload(client(source))
        first.update(.init(policy: .init(name: "remote-synthetic-draft")), id: nil)
        let draft = try #require(first.workDraft)
        let restored = ApprovalPolicyStore()
        restored.restore(draft)
        await restored.reload(client(other))
        #expect(restored.status == .changedTarget)
        #expect(!restored.canSave(other))
        #expect(writes == 0)
        let restarted = ApprovalPolicyTarget(generation: UUID(), directory: source.directory, editorSupported: true,
                                             recoveryOrigin: source.recoveryOrigin)
        await restored.reload(client(restarted))
        #expect(restored.canSave(restarted))
        #expect(restored.pending == nil && writes == 0)
    }

    @Test(.enabled(if: RemoteServiceManagementTests.fixture != nil))
    func nativeWorkspaceReadsSelectedServiceAndRecoversEncryptedApprovalDraft() async throws {
        let cli = try #require(DaemonManagementCLI.bundled())
        let local = Workspace(daemon: Daemon(settings: try DaemonSettings()))
        local.configureWorkRecovery(profile: cli.settings.directory)
        local.start()
        defer { local.stop() }
        for _ in 0..<100 {
            if local.available { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(local.available)
        await local.remoteWorkflow.refreshRegistry()
        let registry = try #require(local.remoteWorkflow.registry)
        let first = try await local.remoteWorkspace(alias: "alpha", registry: registry.revision)
        defer { first.stop() }
        let second = try await local.remoteWorkspace(alias: "beta", registry: registry.revision)
        defer { second.stop() }
        let old = try await local.remoteWorkspace(alias: "legacy", registry: registry.revision)
        defer { old.stop() }
        #expect(old.remoteManagementSupported && !old.remoteServiceManagementSupported)
        let target = try #require(first.remoteServiceManagementTarget)
        let snapshot = try await first.remoteEnvironmentSnapshot(target)
        #expect(snapshot.definitions.first?.description == "first")
        let result = try await second.remoteEnvironmentSnapshot(#require(second.remoteServiceManagementTarget))
        #expect(result.definitions.first?.description == "second")
        let discovered = try await first.containers(includeStopped: false, runtime: "docker")
        #expect(discovered.containers.first?.containerName == "same")

        let client = try #require(first.approvalPolicyClient)
        await first.approvalPolicies.reload(client)
        let initial = try #require(first.approvalPolicies.snapshot)
        let marker = "m8-approval-secret-synthetic"
        first.approvalPolicies.update(ApprovalPolicyRule(policy: ApprovalPolicy(name: marker)), id: nil)
        #expect(first.workRecovery.flush())

        let recovered = try await local.remoteWorkspace(alias: "alpha", registry: registry.revision)
        defer { recovered.stop() }
        for _ in 0..<100 {
            if !recovered.workRecovery.records.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let record = try #require(recovered.workRecovery.records.first { $0.payload.kind == .approvalPolicy })
        #expect(second.workRecovery.records.isEmpty)
        #expect(local.workRecovery.records.isEmpty)
        #expect(!second.restoreWorkDraft(record, showWindows: false))
        let folder = cli.settings.directory.appending(path: "native-work-recovery-" + record.source)
        let envelope = folder.appending(path: record.id.uuidString + ".draft-v1")
        #expect(try Data(contentsOf: envelope).range(of: Data(marker.utf8)) == nil)
        #expect(recovered.restoreWorkDraft(record, showWindows: false))
        let recoveryClient = try #require(recovered.approvalPolicyClient)
        #expect(try await recoveryClient.read() == initial)
        #expect(recovered.approvalPolicies.rows.last?.rule.policy.name == marker)
        #expect(recovered.approvalPolicies.pending == nil)
        #expect(recovered.remoteApprovalRecoveryRequested)
        #expect(recovered.workRecovery.prepareExit(keep: false))
    }
}
