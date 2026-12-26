import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Remote native management")
struct RemoteManagementTests {
    private static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M7_01_FIXTURE"]

    @Test func oldAndScopedServicesDoNotGrantManagement() throws {
        let legacy = Data("""
        {"health":{"ok":true,"version":"0.6.0","pid":4,"config_dir":"/fixture"},
         "hosts":[],"routes":[],"terminal":true,"files":false}
        """.utf8)
        let binding = try Daemon.decode(RemoteWorkflowBinding.self, from: legacy)
        #expect(binding.management == nil)
        #expect(binding.terminal)
        let restricted = Data(#"{"hosts":[],"routes":[],"non_file":false,"management":false}"#.utf8)
        let inventory = try Daemon.decode(RemoteWorkflowInventory.self, from: restricted)
        #expect(inventory.management == false)
    }

    @MainActor
    @Test(.enabled(if: RemoteManagementTests.fixture != nil))
    func nativeWorkspaceConfirmsPeerManagementAndCancelsWithoutWriting() async throws {
        let cli = try #require(DaemonManagementCLI.bundled())
        let local = Workspace(daemon: Daemon(settings: try DaemonSettings()))
        local.start()
        defer { local.stop() }
        for _ in 0..<60 {
            if local.available { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(local.available)
        let registry = try await cli.registry()
        let peer = try await local.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { peer.stop() }
        let revision = try #require(peer.hostRevision)
        #expect(peer.remoteManagementSupported && peer.canWriteHosts)
        #expect(peer.credentials.status == nil)
        #expect(peer.canManageKeys && peer.canEditCredentials && peer.canDeleteKeys)
        #expect(peer.canImportNetcatty == peer.remoteServiceManagementSupported)

        let original = try #require(peer.hosts.first(where: { $0.name == "poc" }))
        let localSource = try #require(local.daemonConfigDir)
        var edited = original
        edited.env = "native-m7-peer"
        try await peer.writeHost(HostWrite(original: original, profile: edited, password: nil, passphrase: nil),
                                 revision: revision)
        let refreshed = try await peer.reloadEditedHost(original.name, revision: revision)
        #expect(refreshed?.env == edited.env)
        let originalAgain = try await local.reloadEditedHost(original.name, revision: local.hostRevision)
        #expect(originalAgain?.env != edited.env)

        let created = Host(name: "native-m7-remove", host: "127.0.0.1", group: "default")
        try await peer.writeHost(HostWrite(original: nil, profile: created, password: nil, passphrase: nil),
                                 revision: revision)
        let saved = try await peer.reloadEditedHost(created.name, revision: revision)
        let removal = try #require(saved)
        try await peer.deleteHost(removal, revision: revision)
        let afterRemoval = try await peer.reloadEditedHost(created.name, revision: revision)
        #expect(afterRemoval == nil)

        let peerAudit = URL(fileURLWithPath: try #require(peer.daemonConfigDir)).appending(path: "audit.jsonl")
        let baseline = Data("synthetic native audit entry\n".utf8)
        try baseline.write(to: peerAudit)
        let plan = try #require(peer.auditMaintenancePlan(.clear))
        #expect(plan.remoteService == "qa-peer")
        #expect(plan.configDirectory != localSource)
        peer.auditMaintenance.prepare(plan)
        peer.auditMaintenance.cancel()
        await peer.auditMaintenance.confirm(plan.id, apply: peer.confirmAuditMaintenance)
        #expect(try Data(contentsOf: peerAudit) == baseline)
        let confirmed = try #require(peer.auditMaintenancePlan(.clear))
        let applied = try await peer.confirmAuditMaintenance(confirmed)
        #expect(applied.ok && applied.changed)
        #expect((try? Data(contentsOf: peerAudit).isEmpty) != false)
    }
}
