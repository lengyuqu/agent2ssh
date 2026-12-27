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
