import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1504RemoteMCPTests {
    @Test func registrationCatalogAccountsForAllNinetySixTools() throws {
        let workspace = makeWorkspace()
        let catalog = Set(McpPaletteDirectory.entries.map(\.tool))
        let excluded = RemotePaletteModel.excludedTools
        let availableEntries = RemotePaletteModel.mcpCommands(query: ">", workspace: workspace)
        let mapped = Set(availableEntries.map { String($0.id.dropFirst("mcp:".count)) })

        #expect(catalog.count == 96)
        #expect(mapped.count == 94)
        #expect(excluded.count == 2)
        #expect(mapped.isDisjoint(with: excluded.keys))
        #expect(mapped.union(excluded.keys) == catalog)
        for (tool, reason) in excluded {
            let row = try #require(RemotePaletteModel.mcpCommands(query: ">\(tool)", workspace: workspace).first)
            #expect(row.availability.reason == reason)
            #expect(try request(">\(tool)", workspace).action == .unavailable)
        }
    }

    @Test func directoryAndTransferActionsKeepExactHostAndPathBytes() throws {
        let workspace = makeWorkspace()
        let target = RemotePaletteHost("Lab Node", workspace: workspace)
        let path = "/Data Folder/Case File "
        let actions: [(String, RemotePaletteRequest.FileAction)] = [
            ("ssh_sftp_chmod", .chmod), ("ssh_sftp_ls", .list), ("ssh_sftp_write", .write), ("ssh_sftp_upload", .upload),
            ("ssh_sftp_download", .download), ("ssh_sftp_mkdir", .mkdir), ("ssh_sftp_rename", .rename),
            ("ssh_sftp_rm", .remove), ("ssh_sftp_rmdir", .rmdir), ("ssh_sftp_rm_rf", .removeTree),
        ]
        for (tool, action) in actions {
            #expect(try request(">\(tool) Lab Node \(path)", workspace).action == .file(action, target, path: path))
        }
        #expect(try request(">ssh_sftp_write \(path)", workspace).action == .file(.write, target, path: path))
        let unknown = try request(">ssh_sftp_write Missing Node \(path)", workspace)
        #expect(!RemotePaletteModel.availability(of: unknown.action, in: workspace).isEnabled)
    }

    @Test func executionAndReviewToolsResolveToDedicatedForms() throws {
        let workspace = makeWorkspace()
        let host = RemotePaletteHost("Lab Node", workspace: workspace)
        let routes: [(String, RemotePaletteRequest.Action)] = [
            (">ssh_connect Lab Node", .connection(.connect, host)),
            (">ssh_disconnect Lab Node", .connection(.disconnect, host)),
            (">ssh_connection_status Lab Node", .connection(nil, host)),
            (">ssh_exec_multi Lab Node", .batch(.execute, host)),
            (">ssh_exec_compare", .batch(.compare, nil)),
            (">ssh_task_start_multi", .batch(.background, nil)),
            (">ssh_risk_check Lab Node", .risk(host)),
            (">local_exec", .localExecution(.local)),
            (">ssh_playbook_delete Mixed Case", .playbooks(.delete, name: "Mixed Case")),
            (">ssh_approval_check", .policy(.preview)),
            (">ssh_audit_export", .auditExport),
            (">ssh_import_config", .management(.importSSH)),
            (">ssh_webhook_config", .management(.settings(.webhook))),
            (">ssh_highlight_rule_reset", .management(.settings(.highlights))),
            (">ssh_metrics_trend", .monitor(.trend)),
        ]
        for (query, action) in routes {
            #expect(try request(query, workspace).action == action, "\(query)")
        }
        #expect(!RemotePaletteModel.availability(of: .batch(.background, nil), in: workspace).isEnabled)
        #expect(!RemotePaletteModel.availability(of: .localExecution(.local), in: workspace).isEnabled)
    }

    @Test func batchRouteKeepsSingleAndExistingBatchDrafts() {
        let model = ExecutionModel(workspace: makeWorkspace())
        model.setSingleTimeoutText("19")
        #expect(!RemotePaletteModel.batchAvailability(model, host: nil).isEnabled)
        #expect(model.mode == .single)
        #expect(model.singleTimeoutText == "19")

        model.setSingleTimeoutText("60")
        model.setMode(.batch)
        model.setBatchCommand("printf draft")
        #expect(RemotePaletteModel.batchAvailability(model, host: nil).isEnabled)
        #expect(!RemotePaletteModel.batchAvailability(model, host: "Lab Node").isEnabled)
        #expect(model.batchCommand == "printf draft")
    }

    @Test func tunnelSelectorNeverFallsBackFromUnknownOrMalformedID() throws {
        let workspace = makeWorkspace()
        let id = try #require(UUID(uuidString: "7f845ceb-e887-4078-8b47-f540b9c32c17"))
        let rule = ForwardRule(id: id, host: "Lab Node", direction: .local, bindPort: 56343,
                               targetHost: "127.0.0.1", targetPort: 3000, name: nil, groupId: nil, via: nil)
        workspace.seedForTest(hosts: workspace.hosts, capabilities: ["remote.workflow.non_file", "forwards.control"],
                              rules: [rule])

        let capture = try request(">ssh_forward_remove \(id.uuidString)", workspace)
        #expect(capture.action == .tunnel(.remove, rule))
        #expect(RemotePaletteModel.availability(of: capture.action, in: workspace).isEnabled)
        #expect(try request(">ssh_forward_remove incomplete", workspace).action == .unavailable)
        #expect(try request(">ssh_forward_control \(UUID().uuidString)", workspace).action == .unavailable)
        workspace.seedForTest(hosts: workspace.hosts, capabilities: ["remote.workflow.non_file", "forwards.control"])
        #expect(!RemotePaletteModel.availability(of: capture.action, in: workspace).isEnabled)
    }

    private func makeWorkspace() -> Workspace {
        let workspace = Workspace()
        workspace.seedForTest(hosts: [
            Host(name: "Lab", host: "192.0.2.10"),
            Host(name: "Lab Node", host: "192.0.2.11"),
        ])
        workspace.selected = "Lab Node"
        return workspace
    }

    private func request(_ query: String, _ workspace: Workspace) throws -> RemotePaletteRequest {
        let row = try #require(RemotePaletteModel.mcpCommands(query: query, workspace: workspace).first)
        guard case .remote(let request) = row.destination else { throw ValidationError(query) }
        return request
    }
}
