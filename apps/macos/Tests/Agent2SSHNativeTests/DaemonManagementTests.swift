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
        fixture.stub.setRegistryEmpty()
        await workflow.refreshServiceAvailability()
        #expect(!workflow.hasRegisteredServices)
        fixture.stub.setRegistryEmpty(false)
        await workflow.refreshServiceAvailability()
        #expect(workflow.hasRegisteredServices)
        #expect(workflow.registry == nil)
        #expect(!workflow.busy)

        await workflow.refreshRegistry()
        let original = try #require(workflow.registry)
        fixture.stub.setRegistryEmpty()
        await workflow.refreshServiceAvailability()
        #expect(!workflow.hasRegisteredServices)
        #expect(workflow.registry == original)
        #expect(fixture.stub.actions.isEmpty)
    }

    @Test func removedActiveServiceReturnsToLocalWhileAnOlderRegistryReplyIsPending() async throws {
        let fixture = try Fixture()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        let local = Workspace()
        let remote = Workspace()
        remote.seedRegisteredPresentationForTest(alias: "example", workflow: workflow,
                                                 settingsAllowed: false, trustedTransport: false)
        await workflow.refreshRegistry()
        #expect(workflow.hasRegisteredServices)

        let oldRead = fixture.stub.pauseNextRegistryRead()
        defer { oldRead.release() }
        let oldRefresh = Task { await workflow.refreshServiceAvailability() }
        try #require(await oldRead.waitUntilStarted())

        fixture.stub.setRegistryEmpty()
        let removedRead = fixture.stub.pauseNextRegistryRead()
        defer { removedRead.release() }
        let refresh = Task {
            await workflow.refreshActive { active in
                #expect(active === remote)
                throw DaemonError(message: "fixture registration removed", code: "remote_registry_changed")
            }
        }
        try #require(await removedRead.waitUntilStarted())
        #expect(workflow.active === remote)
        #expect(workflow.needsReselection)
        #expect(workflow.error != nil)

        workflow.returnToLocal(local, confirmLeaving: { $0 === remote })
        #expect(workflow.active == nil)
        #expect(workflow.error == nil)
        #expect(!workflow.needsReselection)
        #expect(!workflow.hasRegisteredServices)
        #expect(local.tabs.displayed)

        removedRead.release()
        await refresh.value
        oldRead.release()
        await oldRefresh.value
        #expect(!workflow.hasRegisteredServices)
        #expect(workflow.registry == nil)
    }

    @Test func stalePickerReadCannotRestoreAnEntryAfterAConfigurationChange() async throws {
        let fixture = try Fixture()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        let oldRead = fixture.stub.pauseNextRegistryRead()
        defer { oldRead.release() }
        let refresh = Task { await workflow.refreshRegistry() }
        try #require(await oldRead.waitUntilStarted())
        fixture.stub.setRegistryEmpty()
        await workflow.refreshServiceAvailability(afterConfigurationChange: true)
        oldRead.release()
        await refresh.value
        #expect(!workflow.hasRegisteredServices)
        #expect(workflow.registry?.entries.isEmpty == true)
        #expect(!workflow.busy)
    }

    @Test func sceneActivationDoesNotSupersedeAnExplicitPickerRead() async throws {
        let fixture = try Fixture()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        let read = fixture.stub.pauseNextRegistryRead()
        defer { read.release() }
        let refresh = Task { await workflow.refreshRegistry() }
        try #require(await read.waitUntilStarted())
        await workflow.refreshServiceAvailability()
        read.release()
        await refresh.value
        #expect(workflow.hasRegisteredServices)
        #expect(workflow.registry?.entries.map(\.alias) == ["example"])
    }

    @Test func offlineRegisteredServiceKeepsTheSwitchAndReturnPaths() async throws {
        let fixture = try Fixture()
        let workflow = RemoteWorkflowStore(management: fixture.cli)
        let local = Workspace()
        let remote = Workspace()
        remote.seedRegisteredPresentationForTest(alias: "example", workflow: workflow,
                                                 settingsAllowed: false, trustedTransport: false)
        await workflow.refreshServiceAvailability()
        await workflow.refreshActive { _ in throw URLError(.cannotFindHost) }
        #expect(workflow.active === remote)
        #expect(workflow.hasRegisteredServices)
        #expect(workflow.error != nil)
        #expect(!workflow.needsReselection)
        workflow.returnToLocal(local, confirmLeaving: { $0 === remote })
        #expect(workflow.active == nil)
        #expect(workflow.hasRegisteredServices)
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

    private final class RegistryReadGate: Sendable {
        private let started = AsyncStream<Void>.makeStream()
        private let completion = DispatchSemaphore(value: 0)

        func waitUntilStarted() async -> Bool {
            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    for await _ in self.started.stream { return true }
                    return false
                }
                group.addTask {
                    try? await Task.sleep(for: .seconds(5))
                    return false
                }
                let didStart = await group.next() ?? false
                group.cancelAll()
                return didStart
            }
        }

        func release() { completion.signal() }

        func pause() throws {
            started.continuation.yield()
            started.continuation.finish()
            guard completion.wait(timeout: .now() + 10) == .success else { throw RemoteDaemonIssue.timedOut }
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
        private var pendingRegistryRead: RegistryReadGate?

        func setRegistryEmpty(_ empty: Bool = true) {
            lock.withLock { emptyRegistry = empty }
        }

        func pauseNextRegistryRead() -> RegistryReadGate {
            let gate = RegistryReadGate()
            lock.withLock { pendingRegistryRead = gate }
            return gate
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
            let (result, gate) = try lock.withLock { () -> (RemoteDaemonProcessResult, RegistryReadGate?) in
                recorded.append(Call(arguments: arguments, input: input))
                let gate = arguments.last == "list" ? pendingRegistryRead : nil
                if gate != nil { pendingRegistryRead = nil }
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
                return (RemoteDaemonProcessResult(exitStatus: 0, stdout: Data(stdout.utf8), stderr: Data()), gate)
            }
            try gate?.pause()
            return result
        }
    }
}
