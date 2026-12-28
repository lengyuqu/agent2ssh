import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor @Suite("Daemon management")
struct DaemonManagementTests {
    @Test func onlyConfirmedStopClearsTransientDisconnectWarnings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = Workspace()
        workspace.recovery.begin(directory: directory)
        defer { workspace.recovery.finish() }
        workspace.recovery.capture(.serviceUnavailable)
        workspace.recovery.capture(.eventStreamDisconnected)
        workspace.recovery.capture(.writeOutcomeUnknown)
        await workspace.reconcileLocalDaemonLifecycle(previousPID: 42,
            receipt: LocalDaemonReceipt(outcome: .unknown, status: nil))
        #expect(workspace.recovery.current.count == 3)
        await workspace.reconcileLocalDaemonLifecycle(previousPID: 42,
            receipt: LocalDaemonReceipt(outcome: .stopped, status: nil))
        #expect(workspace.recovery.current.count == 1)
        #expect(workspace.recovery.current[.writeOutcomeUnknown] != nil)
    }

    @Test func cancelAndWorkspaceInstanceChangeSendNoLifecycleMutation() async throws {
        let fixture = try Fixture()
        let model = LocalDaemonLifecycle(cli: fixture.cli)
        let workspaceID = UUID()
        await model.refresh()
        model.prepare(.stop, workspaceInstance: workspaceID)
        let canceled = try #require(model.confirmation)
        model.cancel()
        #expect(model.submit(canceled.id, workspaceInstance: workspaceID) == nil)
        model.prepare(.restart, workspaceInstance: workspaceID)
        let stale = try #require(model.confirmation)
        #expect(model.submit(stale.id, workspaceInstance: UUID()) == nil)
        #expect(fixture.stub.actions.isEmpty)
    }

    @Test func confirmationIsConsumedBeforeDialogDismissalAndDispatchesOnce() async throws {
        let fixture = try Fixture()
        let model = LocalDaemonLifecycle(cli: fixture.cli)
        let workspaceID = UUID()
        await model.refresh()
        model.prepare(.restart, workspaceInstance: workspaceID)
        let plan = try #require(model.confirmation)
        let submission = try #require(model.submit(plan.id, workspaceInstance: workspaceID))
        model.cancel() // SwiftUI can dismiss its dialog in this same run-loop turn.
        #expect(model.submit(plan.id, workspaceInstance: workspaceID) == nil)
        let receipt = await submission.value
        #expect(receipt?.outcome == .restarted)
        #expect(fixture.stub.actions.count == 1)
        let action = try #require(fixture.stub.actions.first)
        #expect(action.arguments == ["daemon", "lifecycle", "restart"])
        let payload = try #require(action.input)
        let body = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(body["instance_id"] as? String == "instance")
        #expect(body["config_id"] as? String == "profile")
        #expect(body["pid"] as? Int == 71)
        #expect(body["config_dir"] as? String == "/private/tmp")
    }

    @Test func lostLifecycleReplyRechecksAndRequiresAnExplicitRefresh() async throws {
        let fixture = try Fixture()
        let model = LocalDaemonLifecycle(cli: fixture.cli)
        let instance = UUID()
        await model.refresh()
        fixture.stub.setOutcome(status: nil, throwing: true)
        model.prepare(.stop, workspaceInstance: instance)
        let plan = try #require(model.confirmation)
        let task = try #require(model.submit(plan.id, workspaceInstance: instance))
        #expect(await task.value == nil)
        #expect(model.outcome == .unknown)
        #expect(!model.canControl)
        #expect(fixture.stub.statusReads == 2)
        #expect(fixture.stub.actions.count == 1)
        await model.refresh()
        #expect(model.canControl)
        #expect(fixture.stub.actions.count == 1)
    }

    @Test func servicePickerFollowsRegistrationWithoutChangingTheSelectionSnapshot() async throws {
        let fixture = try Fixture()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        #expect(!workflow.hasRegisteredServices)
        await workflow.refreshServiceAvailability()
        #expect(workflow.hasRegisteredServices)
        #expect(workflow.registry == nil)
        #expect(!workflow.busy)

        await workflow.refreshRegistry()
        let original = try #require(workflow.registry)
        let empty = RemoteRegistrySnapshot(revision: "r2", entries: [])
        workflow.updateServiceAvailability(empty)
        #expect(!workflow.hasRegisteredServices)
        #expect(workflow.registry == original)
        workflow.updateServiceAvailability(original)
        #expect(workflow.hasRegisteredServices)
        #expect(fixture.stub.actions.isEmpty)
    }

    @Test func emptyOrUnavailableRegistryDoesNotInterruptLocalUse() async throws {
        let fixture = try Fixture()
        fixture.stub.setRegistryEmpty()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        await workflow.refreshServiceAvailability()
        #expect(!workflow.hasRegisteredServices)
        #expect(workflow.error == nil)

        let unavailable = RemoteWorkflowStore(management: nil)
        await unavailable.refreshServiceAvailability()
        #expect(!unavailable.hasRegisteredServices)
        #expect(unavailable.error == nil)
        #expect(!unavailable.busy)
    }

    @Test func remoteWritesKeepCredentialOutOfArgumentsAndUseExpectedRevision() async throws {
        let fixture = try Fixture()
        let registry = RemoteRegistryStore(cli: fixture.cli)
        await registry.refresh()
        registry.prepare(.add)
        let plan = try #require(registry.plan)
        var invalidations = 0
        let credential = RemoteRegistryEdit.Credential(mode: .token, token: "SYNTHETIC-SECRET", variable: nil)
        let submission = try #require(registry.submit(plan.id, alias: "fixture", url: "https://example.invalid",
                                                        credential: credential, invalidating: { invalidations += 1 }))
        #expect(registry.submit(plan.id, alias: "fixture", url: nil, credential: nil, invalidating: {}) == nil)
        await submission.value
        let action = try #require(fixture.stub.actions.first)
        #expect(action.arguments == ["daemon", "registry", "apply"])
        #expect(!action.arguments.joined().contains("SYNTHETIC-SECRET"))
        let payload = try #require(action.input)
        let body = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(body["expected_revision"] as? String == "r1")
        #expect((body["credential"] as? [String: String])?["token"] == "SYNTHETIC-SECRET")
        #expect(invalidations == 1)
        #expect(fixture.stub.actions.count == 1)
    }

    @Test func registryConflictRequiresFreshSnapshotAndNewConfirmation() async throws {
        let fixture = try Fixture()
        let registry = RemoteRegistryStore(cli: fixture.cli)
        await registry.refresh()
        let entry = try #require(registry.snapshot?.entries.first)
        registry.prepare(.delete, entry: entry)
        let canceled = try #require(registry.plan)
        registry.cancel()
        #expect(registry.submit(canceled.id, alias: entry.alias, url: nil, credential: nil, invalidating: {}) == nil)
        #expect(fixture.stub.actions.isEmpty)
        fixture.stub.setOutcome(status: #"{"ok":false,"error":"changed"}"#)
        registry.prepare(.delete, entry: entry)
        let plan = try #require(registry.plan)
        let submission = try #require(registry.submit(plan.id, alias: entry.alias, url: nil,
                                                        credential: nil, invalidating: {}))
        await submission.value
        #expect(registry.issue == .changed)
        #expect(registry.snapshot == nil)
        #expect(!registry.canEdit)
        await registry.refresh()
        #expect(registry.canEdit)
        #expect(registry.plan == nil)
        #expect(fixture.stub.actions.count == 1)
    }

    @Test func processInputReachesOnlyStdinAndOlderHelperClosesPipeSafely() throws {
        let synthetic = Data("probe".utf8)
        let runner = RemoteDaemonProcessRunner.live
        let cat = try runner.run(URL(fileURLWithPath: "/bin/cat"), [], [:], 5, input: synthetic)
        #expect(cat.stdout == synthetic)
        let unsupported = try runner.run(URL(fileURLWithPath: "/usr/bin/false"), [], [:], 5,
                                         input: Data(repeating: 0x41, count: 64 * 1024))
        #expect(unsupported.exitStatus == 1)
    }

    private struct Fixture {
        let cli: DaemonManagementCLI
        let stub: Stub

        init() throws {
            let environment = ["AGENT2SSH_CONFIG_DIR": "/private/tmp", "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:9812",
                               "AGENT2SSH_NATIVE_CLI": "/bin/echo"]
            let stub = Stub()
            self.stub = stub
            cli = DaemonManagementCLI(settings: try DaemonSettings(environment: environment),
                                      environment: environment,
                                      runner: .init(withInput: { _, args, _, _, input in
                                          try stub.respond(args, input: input)
                                      }))
        }
    }

    private final class Stub: @unchecked Sendable {
        struct Call {
            let arguments: [String]
            let input: Data?
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        private var result: String?
        private var fails = false
        private var emptyRegistry = false

        func setRegistryEmpty() {
            lock.withLock { emptyRegistry = true }
        }

        var actions: [Call] { lock.withLock { recorded.filter { ["restart", "stop", "apply"].contains($0.arguments.last ?? "") } } }
        var statusReads: Int { lock.withLock { recorded.filter { $0.arguments.last == "status" }.count } }

        func setOutcome(status: String?, throwing: Bool = false) {
            lock.withLock {
                result = status
                fails = throwing
            }
        }

        func respond(_ arguments: [String], input: Data?) throws -> RemoteDaemonProcessResult {
            try lock.withLock {
                recorded.append(Call(arguments: arguments, input: input))
                let status = """
                    {"state":"ready","config_dir":"/private/tmp","address":"127.0.0.1:9812","pid":71,
                    "binding":{"pid":71,"instance_id":"instance","config_id":"profile",
                    "config_dir":"/private/tmp","address":"127.0.0.1:9812"}}
                    """
                let stdout: String
                switch arguments.last {
                case "status": stdout = status
                case "list" where emptyRegistry:
                    stdout = #"{"ok":true,"snapshot":{"revision":"r2","entries":[]}}"#
                case "list":
                    stdout = #"{"ok":true,"snapshot":{"revision":"r1","entries":[{"alias":"example","origin":"https://example.invalid","credential":"environment"}]}}"#
                case "restart", "stop":
                    if fails { throw RemoteDaemonIssue.timedOut }
                    let changed = status.replacingOccurrences(of: "71", with: "72")
                    stdout = result ?? "{\"outcome\":\"restarted\",\"status\":\(changed)}"
                case "apply":
                    if fails { throw RemoteDaemonIssue.timedOut }
                    stdout = result ?? #"{"ok":true}"#
                default: throw RemoteDaemonIssue.unsupportedCLI
                }
                return RemoteDaemonProcessResult(exitStatus: 0, stdout: Data(stdout.utf8), stderr: Data())
            }
        }
    }
}
