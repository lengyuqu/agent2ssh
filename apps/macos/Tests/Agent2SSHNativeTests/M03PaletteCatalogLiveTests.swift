import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// M03 catalog against the real isolated daemon started by
/// `scripts/m03-palette-fixture.py --live`. Read-only: builds palette commands
/// and checks availability/destinations without choosing or invoking anything.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M03_MANIFEST"] != nil,
                "Run scripts/m03-palette-fixture.py --live to run M03 live catalog checks"))
@MainActor
struct M03PaletteCatalogLiveTests {
    struct Manifest: Decodable {
        let addr: String
        let config_dir: String
        let cli: String
        let relay_port: Int
    }

    private func manifest() throws -> Manifest {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M03_MANIFEST"])
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    @Test func allNineteenEntriesResolveAgainstRealDaemonCapabilities() async throws {
        let manifest = try manifest()
        _ = NSApplication.shared
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": manifest.config_dir,
            "AGENT2SSH_DAEMON_ADDR": manifest.addr,
            "AGENT2SSH_NATIVE_CLI": manifest.cli
        ])
        let daemon = Daemon(settings: settings)
        let workspace = Workspace(daemon: daemon)
        workspace.start()
        defer { workspace.stop() }

        let deadline = ContinuousClock.now + .seconds(20)
        while !(workspace.available && workspace.hostsLoaded && !workspace.hosts.isEmpty) {
            guard ContinuousClock.now < deadline else {
                throw DaemonError(message: "Timed out waiting for real fixture daemon state")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let canRunOrderedBatch = workspace.hostCapabilities.contains("sftp.batch.bound_route")
        var expectedDisabled: Set<String> = canRunOrderedBatch ? [] : ["ssh_sftp_file", "ssh_sftp_chmod", "ssh_sftp_batch"]
        let canAccessBinaryFiles = workspace.hostCapabilities.contains("sftp.content")
            && workspace.hostCapabilities.contains("sftp.content.bound_route")
        if !canAccessBinaryFiles { expectedDisabled.formUnion(["ssh_sftp_read", "ssh_sftp_write"]) }
        let rows = Dictionary(uniqueKeysWithValues:
            PaletteModel.mcpCommands(query: ">", workspace: workspace).map { ($0.title, $0) })
        #expect(rows.count == 104)
        let expectedRoutes: [String: PaletteDestination] = [
            "ssh_task_start": .executionForm(.single, host: workspace.selected),
            "ssh_task_start_multi": .executionForm(.batch, host: nil),
            "ssh_task_poll": .jobs(.exec),
            "ssh_task_status": .jobs(.exec),
            "ssh_task_stop": .jobs(.exec),
            "ssh_task_list": .jobs(.exec),
            "ssh_task_result": .jobs(.exec),
            "ssh_sftp_read": .binaryFile(.read, host: workspace.selected),
            "ssh_sftp_write": .binaryFile(.write, host: workspace.selected),
            "ssh_sftp_chmod": canRunOrderedBatch ? .filePermissions(host: workspace.selected, path: nil) : .openFiles,
            "ssh_sftp_file": canRunOrderedBatch ? .orderedSFTPBatch(host: workspace.selected) : .openFiles,
            "ssh_sftp_batch": .orderedSFTPBatch(host: workspace.selected),
            "ssh_transfer": .jobs(.transfer),
            "ssh_forward_control": .activity(.tunnels),
            "ssh_session_usage": .session(.occupancy),
            "ssh_snippet_run": .settings(.snippets),
            "ssh_playbook_save": .openPlaybooks,
            "ssh_playbook_delete": .openPlaybooks,
            "ssh_playbook_status": .jobs(.playbook),
            "ssh_load_tools": .settings(.integrations)
        ]
        for (tool, route) in expectedRoutes {
            let row = try #require(rows[tool], "\(tool) missing from > search")
            #expect(row.destination == route, "\(tool) destination mismatch")
            #expect(row.group == .mcp)
            if expectedDisabled.contains(tool) {
                #expect(!row.isEnabled, "\(tool) should explain why it is unavailable here")
                #expect(row.availability.reason?.isEmpty == false)
            } else {
                #expect(row.isEnabled, "\(tool) should be enabled: \(row.availability.reason ?? "")")
            }
        }
        #expect(rows["ssh_task_start_multi"]?.isEnabled == true)
        #expect(rows["ssh_sftp_read"]?.isEnabled == canAccessBinaryFiles)
        #expect(rows["ssh_sftp_write"]?.isEnabled == canAccessBinaryFiles)
        #expect(rows["ssh_snippet_run"]?.detail.contains("选择执行主机") == true)
        #expect(rows["ssh_load_tools"]?.detail.contains("MCP 会话") == true)
        #expect(rows["ssh_audit_export"]?.destination == .page(.audit))
        #expect(rows["containers_start_service"]?.destination == .activity(.containers))
        #expect(rows["containers_start_service"]?.isEnabled == true)
        #expect(rows["ssh_daemons_view"]?.destination == .remoteServices)
        #expect(rows["ssh_daemons_view"]?.isEnabled == true)
    }
}
