import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M1306RemotePaletteTests {
    @Test func identicalAliasesDoNotIdentifyAService() {
        let first = Workspace()
        let second = Workspace()
        let host = Host(name: "shared", host: "192.0.2.10")
        first.seedForTest(hosts: [host])
        second.seedForTest(hosts: [host])

        let scope = RemotePaletteScope(first)
        let target = RemotePaletteHost(host.name, workspace: first)
        #expect(target.matches(second))
        #expect(scope != RemotePaletteScope(second))
        #expect(!scope.matches(second))

        first.seedForTest(hosts: [host])
        #expect(scope.instance == RemotePaletteScope(first).instance)
        #expect(scope.revision != RemotePaletteScope(first).revision)
    }

    @Test func aReplacementJumpInvalidatesTheCapturedHost() throws {
        let workspace = Workspace()
        let host = Host(name: "shared", host: "192.0.2.10", jumpHost: "jump")
        let oldJump = Host(name: "jump", host: "192.0.2.20")
        let newJump = Host(name: "jump", host: "192.0.2.30")
        workspace.seedForTest(hosts: [host, newJump])
        let previous = try #require(SharedHostRoute(alias: host.name, hosts: [host, oldJump], proxies: []))
        let captured = RemotePaletteHost(alias: host.name, route: previous)

        #expect(!captured.matches(workspace))
        let current = RemotePaletteHost(host.name, workspace: workspace)
        #expect(current.matches(workspace))
        #expect(captured != current)
        #expect(RemotePaletteModel.availability(of: .host(.locate, captured), in: workspace).reason != nil)
    }

    @Test func explicitHostArgumentNeverFallsBackToTheSelectedHost() throws {
        let workspace = Workspace()
        let known = Host(name: "same", host: "192.0.2.10")
        workspace.seedForTest(hosts: [known])
        workspace.selected = known.name

        let fallback = try request(">ssh_exec", in: workspace)
        #expect(fallback.action == .host(.execute, RemotePaletteHost("same", workspace: workspace)))
        let explicit = try request(">ssh_exec missing", in: workspace)
        #expect(explicit.action == .host(.execute, RemotePaletteHost(alias: "missing", route: nil)))
        #expect(!RemotePaletteModel.availability(of: explicit.action, in: workspace).isEnabled)
        #expect(try !request(">local_exec", in: workspace).availability(in: workspace).isEnabled)
    }

    @Test func lookupUsesTheRegisteredToolAndPreservesArgumentCase() throws {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["exec.tasks"])
        let id = "2cb6a7f0-0aa9-4d77-856b-ae6e38118cce"
        let task = try request(">SSH_TASK_STATUS \(id)", in: workspace)
        #expect(task.action == .tasks(id))
        #expect(RemotePaletteModel.availability(of: task.action, in: workspace).isEnabled)
        #expect(RemotePaletteModel.taskQuery("task \(id)") == id)
        #expect(RemotePaletteModel.taskQuery(id) == id)
        #expect(!RemotePaletteModel.availability(of: .tasks("partial"), in: workspace).isEnabled)
        let query = RemoteMcpPaletteQuery(" >SSH_SNIPPET_RUN Mixed Case", tools: ["ssh_snippet_run"])
        #expect(query.tool == "ssh_snippet_run")
        #expect(query.argument == "Mixed Case")
    }

    @Test func changingHostPreservesAnExistingDraftAndStdin() {
        let workspace = Workspace()
        let model = ExecutionModel(workspace: workspace)
        model.setSingleTarget(.host("old"))
        model.setSingleCommand("printf draft")

        #expect(RemotePaletteModel.executionAvailability(model, host: "old").isEnabled)
        #expect(!RemotePaletteModel.executionAvailability(model, host: "replacement").isEnabled)
        #expect(model.singleTarget == .host("old"))
        #expect(model.singleCommand == "printf draft")

        model.setSingleCommand("")
        model.stdinText = "draft input"
        #expect(!RemotePaletteModel.executionAvailability(model, host: "replacement").isEnabled)
        #expect(model.stdinText == "draft input")
    }

    @Test func fileArgumentsBindAnExactHostAndRetainPathCase() throws {
        let workspace = Workspace()
        let short = Host(name: "Lab", host: "192.0.2.10")
        let long = Host(name: "Lab Node", host: "192.0.2.11")
        workspace.seedForTest(hosts: [short, long], capabilities: ["sftp.content", "sftp.content.bound_route"])
        workspace.selected = short.name
        let target = RemotePaletteHost(long.name, workspace: workspace)

        let read = try request(">ssh_sftp_read Lab Node /Data/Case Sensitive.txt", in: workspace)
        #expect(read.action == .file(.read, target, path: "/Data/Case Sensitive.txt"))
        #expect(RemotePaletteModel.availability(of: read.action, in: workspace).isEnabled)
        let unknown = try request(">ssh_sftp_read Removed /Data/Case Sensitive.txt", in: workspace)
        #expect(!RemotePaletteModel.availability(of: unknown.action, in: workspace).isEnabled)
        #expect(workspace.selected == short.name)
        let stat = try request(">ssh_sftp_stat Lab Node /Data/File", in: workspace)
        #expect(stat.action == .file(.properties, target, path: "/Data/File"))
        #expect(!RemotePaletteModel.availability(of: stat.action, in: workspace).isEnabled)
    }

    @Test func pingPrefillRequiresAdvancedPermissionAndPreservesInput() throws {
        let workspace = Workspace()
        let host = Host(name: "Peer", host: "192.0.2.10")
        workspace.seedForTest(hosts: [host])
        let ping = try request(">ssh_ping Peer", in: workspace)
        #expect(ping.action == .host(.ping, RemotePaletteHost(host.name, workspace: workspace)))
        #expect(!RemotePaletteModel.availability(of: ping.action, in: workspace).isEnabled)

        workspace.seedForTest(hosts: [host], capabilities: ["remote.workflow.advanced"])
        #expect(RemotePaletteModel.availability(of: ping.action, in: workspace).isEnabled)
        let model = ExecutionModel(workspace: workspace)
        model.setPingTimeoutText("12")
        #expect(!RemotePaletteModel.pingAvailability(model, host: host.name).isEnabled)
        #expect(model.pingTimeoutText == "12")
        model.setPingTimeoutText("5")
        model.setSingleCommand("printf draft")
        #expect(!RemotePaletteModel.pingAvailability(model, host: host.name).isEnabled)
        #expect(model.singleCommand == "printf draft")
    }

    @Test func toolDestinationsMatchActualRecordAndFormTypes() throws {
        let workspace = Workspace()
        let host = Host(name: "Peer", host: "192.0.2.10")
        workspace.seedForTest(hosts: [host], capabilities: ["remote.workflow.non_file"])
        let uuid = "2cb6a7f0-0aa9-4d77-856b-ae6e38118cce"
        let expected: [(String, RemotePaletteRequest.Action)] = [
            (">ssh_playbook_list", .playbooks(.list, name: nil)),
            (">ssh_playbook_save Mixed Case", .playbooks(.edit, name: "Mixed Case")),
            (">ssh_playbook_dry_run Mixed Case", .playbooks(.preview, name: "Mixed Case")),
            (">ssh_playbook_run Mixed Case", .playbooks(.run, name: "Mixed Case")),
            (">ssh_playbook_status \(uuid)", .playbookRuns(UUID(uuidString: uuid))),
            (">ssh_session_open Peer", .session(.createPersistent(host: "Peer"), RemotePaletteHost("Peer", workspace: workspace))),
            (">ssh_session_read \(uuid)", .session(.persistent(id: uuid), nil)),
            (">ssh_session_write \(uuid)", .session(.persistent(id: uuid), nil)),
            (">ssh_session_close \(uuid)", .session(.persistent(id: uuid), nil)),
            (">resident_session_exec \(uuid)", .session(.resident(id: uuid), nil)),
            (">resident_session_close \(uuid)", .session(.resident(id: uuid), nil)),
            (">resident_session_open", .session(.createResident(environment: "local"), nil)),
            (">ssh_task_stop \(uuid)", .tasks(uuid)),
            (">ssh_transfer", .transfers),
            (">containers_start_service", .containerRuntime),
        ]
        for (query, action) in expected {
            #expect(try request(query, in: workspace).action == action, "Query: \(query)")
        }
        #expect(try request(">ssh_session_read partial", in: workspace).action == .unavailable)
        #expect(try request(">ssh_playbook_status partial", in: workspace).action == .unavailable)
        let removal = try request(">ssh_sftp_rm Peer", in: workspace)
        #expect(!RemotePaletteModel.availability(of: removal.action, in: workspace).isEnabled)
        let usage = try request(">ssh_session_usage", in: workspace)
        #expect(usage.action == .session(.occupancy, nil))
        #expect(!RemotePaletteModel.availability(of: usage.action, in: workspace).isEnabled)
        let missingEnv = try request(">resident_session_open local:missing", in: workspace)
        #expect(!RemotePaletteModel.availability(of: missingEnv.action, in: workspace).isEnabled)
        let edit = try request(">ssh_playbook_save Mixed Case", in: workspace)
        let run = try request(">ssh_playbook_run Mixed Case", in: workspace)
        let preview = try request(">ssh_playbook_dry_run Mixed Case", in: workspace)
        #expect(!RemotePaletteModel.availability(of: edit.action, in: workspace).isEnabled)
        #expect(!RemotePaletteModel.availability(of: run.action, in: workspace).isEnabled)
        #expect(RemotePaletteModel.availability(of: preview.action, in: workspace).isEnabled)
    }

    @Test func playbookPaletteKeepsDirtyDraftWithoutQueuingDiscard() {
        let store = PlaybookStore()
        #expect(store.applyPaletteNavigation(.edit, name: nil))
        store.setName("Unsaved fixture")
        #expect(store.hasUnsavedChanges)
        #expect(!store.applyPaletteNavigation(.preview, name: "Different"))
        #expect(store.currentName == "Unsaved fixture")
        #expect(store.pending == nil)
    }

    private func request(_ query: String, in workspace: Workspace) throws -> RemotePaletteRequest {
        let rows = RemotePaletteModel.mcpCommands(query: query, workspace: workspace)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        guard case .remote(let request) = row.destination else {
            throw ValidationError("Expected a remote palette destination")
        }
        return request
    }
}
