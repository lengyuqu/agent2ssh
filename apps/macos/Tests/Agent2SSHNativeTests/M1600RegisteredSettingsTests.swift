import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1600RegisteredSettingsTests {
    private func registered(_ owner: RemoteWorkflowStore, trusted: Bool = true, extended: Bool = true) -> Workspace {
        let workspace = Workspace()
        var capabilities: Set<String> = ["remote.workflow.management", "remote.workflow.service_settings"]
        if extended { capabilities.insert("remote.workflow.extended_settings") }
        workspace.seedForTest(hosts: [], capabilities: capabilities)
        workspace.seedRegisteredPresentationForTest(alias: "selected", workflow: owner, settingsAllowed: true, trustedTransport: trusted)
        return workspace
    }

    @Test func registeredSettingsRequireActiveServiceAndTrustedTransport() {
        let owner = RemoteWorkflowStore(management: nil)
        let workspace = registered(owner)
        #expect(workspace.supportsExtendedSettings)
        for section in [RemoteServiceSettingsSection.team, .sshSync, .doctor, .credentials] {
            #expect(section.isAvailable(in: workspace))
        }
        let location = RemoteManagementLocation(.settings(.doctor), workspace: workspace)
        #expect(location.matches(workspace))
        let untrusted = registered(owner, trusted: false)
        #expect(!workspace.supportsExtendedSettings)
        #expect(!location.matches(untrusted))
        #expect(!untrusted.supportsExtendedSettings)
        let legacy = registered(owner, extended: false)
        #expect(!legacy.supportsExtendedSettings)
        #expect(!RemoteServiceSettingsSection.doctor.isAvailable(in: legacy))
        #expect(RemoteServiceSettingsSection.algorithms.isAvailable(in: legacy))
    }

    @Test func registeredShortcutsRouteToSelectedSettingsWithoutActing() throws {
        let owner = RemoteWorkflowStore(management: nil)
        let workspace = registered(owner)
        let destinations: [String: RemoteServiceSettingsSection] = [
            "ssh_config_export": .team, "ssh_config_import": .team, "ssh_config_import_preview": .team,
            "ssh_sync_diff": .sshSync, "ssh_sync_export": .sshSync, "ssh_doctor": .doctor,
        ]
        for (tool, section) in destinations {
            let row = try #require(RemotePaletteModel.mcpCommands(query: ">" + tool, workspace: workspace).first)
            guard case .remote(let request) = row.destination else { Issue.record("Missing registered route for \(tool)"); continue }
            #expect(request.action == .management(.settings(section)))
            #expect(row.availability.isEnabled)
            #expect(workspace.configSync.pendingConfirmation == nil)
            let other = try #require(RemotePaletteModel.mcpCommands(query: ">" + tool + " other", workspace: workspace).first)
            #expect(!other.availability.isEnabled)
        }
        #expect(Set(RemotePaletteModel.excludedTools.keys) == [
            "ssh_load_tools", "ssh_events_subscribe", "local_environment_inspect", "local_task",
            "ssh_host_info", "ssh_host_update", "ssh_memory_search", "ssh_memory_read",
            "ssh_memory_write", "ssh_memory_history",
        ])
    }
}
