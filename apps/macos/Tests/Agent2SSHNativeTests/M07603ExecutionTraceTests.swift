import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite struct M07603ExecutionTraceTests {
    @Test func switchingModesAndReplacingDraftsKeepsEachSubmittedRun() async throws {
        let service = TraceExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("alpha"), host("beta")],
                                   previewDebounce: .zero)
        model.setSingleTarget(.host("alpha"))
        model.setSingleCommand("printf first")
        #expect(model.runSingle())
        let single = try #require(model.singleRun)

        model.setMode(.batch)
        model.setBatchSelection(["alpha", "beta"])
        model.setBatchCommand("printf second")
        model.setHostQuery("alpha")
        #expect(!model.runBatch())
        model.confirmBatchTargets()
        #expect(model.runBatch())
        let batch = try #require(model.batchRun)

        model.setMode(.single)
        model.setSingleTarget(.host("beta"))
        model.setSingleCommand("printf third")
        await model.waitForSingleRunToFinish()
        await model.waitForBatchRunToFinish()
        let prefill = model.requestPrefill(target: .host("alpha"), command: "printf draft")
        #expect(prefill.needsConfirmation)
        model.applyPrefill(prefill)

        model.setMode(.batch)
        model.setBatchSelection(["beta"])
        model.setHostQuery("beta")
        model.setBatchResultTab(.failed)
        #expect(model.batchRows(failedOnly: true).map(\.host) == ["beta"])
        model.setBatchResultTab(.compare)
        #expect(model.batchComparison.comparisons.map(\.host) == ["alpha", "beta"])

        #expect(model.singleRun?.id == single.id)
        #expect(model.singleRun?.startedAt == single.startedAt)
        #expect(model.singleRun?.target == .host("alpha"))
        #expect(model.singleRun?.trace.source == "native")
        #expect(model.singleRun?.phase == .nonZeroExit(9))
        #expect(model.batchRun?.id == batch.id && batch.id != single.id)
        #expect(model.batchRun?.request.hosts == ["alpha", "beta"])
        #expect(model.batchRows.map(\.host) == ["alpha", "beta"])
        #expect(model.batchRows.map(ExecutionBatchEvidence.Outcome.init) == [.success, .noExitCode])
        #expect(service.singleRequests.map(\.host) == ["alpha"])
        #expect(service.batchRequests.map(\.hosts) == [["alpha", "beta"]])
    }

    @Test func sameAliasCannotAdoptAReplyOrAnOldWorkspaceBinding() async throws {
        let service = TraceExecutionService()
        service.singleHostOverride = "unrelated"
        let model = ExecutionModel(service: service, hosts: [host("same")], previewDebounce: .zero)
        model.setSingleCommand("printf private-command")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        let run = try #require(model.singleRun)
        guard case .unknown = run.phase else {
            Issue.record("Expected a mismatched response to leave the outcome unknown")
            return
        }
        #expect(run.result == nil)
        #expect(service.singleRequests.count == 1)

        let workflow = RemoteWorkflowStore()
        let first = Workspace()
        first.seedForTest(hosts: [host("same")], recoveryIdentity: ("first-config", "first-instance"))
        first.seedRegisteredPresentationForTest(alias: "first", workflow: workflow,
                                                settingsAllowed: false, trustedTransport: false)
        let registeredModel = ExecutionModel(workspace: first)
        registeredModel.setSingleTarget(.host("same"))
        registeredModel.setSingleCommand("printf same")
        #expect(registeredModel.runSingle())
        let firstTrace = try #require(registeredModel.singleRun?.trace)

        let second = Workspace()
        second.seedForTest(hosts: [host("same")], recoveryIdentity: ("second-config", "second-instance"))
        second.seedRegisteredPresentationForTest(alias: "first", workflow: workflow,
                                                 settingsAllowed: false, trustedTransport: false)
        await registeredModel.waitForSingleRunToFinish()
        let blocked = try #require(registeredModel.singleRun)
        guard case .notExecuted = blocked.phase else {
            Issue.record("Expected dispatch to refuse the superseded workspace")
            return
        }
        #expect(blocked.trace == firstTrace)
        #expect(blocked.trace.service != ExecutionServiceBinding(second))
        #expect(!registeredModel.canRunSingle)
    }

    @Test func ambiguousRowsStayUnknownEvenWhenServiceAggregateClaimsSuccess() {
        let targets = ["one", "same", "two", "absent"]
        let response = ExecMultiBatchResult(
            results: [
                .init(host: "one", result: makeTraceResult("one", exit: 0), error: nil),
                .init(host: "same", result: makeTraceResult("same", exit: 0), error: nil),
                .init(host: "same", result: makeTraceResult("same", exit: 21), error: nil),
                .init(host: "two", result: makeTraceResult("one", exit: 0), error: nil),
                .init(host: "other", result: makeTraceResult("other", exit: 0), error: nil),
            ], totalHosts: 4, successful: 4, failed: 0, skipped: 3, stoppedEarly: true)
        let reconciled = ExecutionBatchEvidence.reconcile(response, targets: targets)
        let rows = ExecutionCompare.rows(targets: targets, response: reconciled)
        #expect(rows.map(\.host) == targets)
        #expect(rows.map(ExecutionBatchEvidence.Outcome.init) == [.success, .unknown, .unknown, .unknown])
        #expect(reconciled.successful == 1)
        #expect(reconciled.failed == 3)
        #expect(reconciled.skipped == 0)
        #expect(ExecutionCompare.compare(targets: targets, response: reconciled, baseline: "one")
            .comparisons.dropFirst().allSatisfy { $0.status == .missing })
    }

    @Test func onlyExplicitOmissionAndDispatchEvidenceSupportNotExecuted() {
        let targets = ["exit", "undispatched", "wire", "skipped"]
        let response = ExecMultiBatchResult(
            results: [
                .init(host: "exit", result: makeTraceResult("exit", exit: 7), error: nil),
                .init(host: "undispatched", result: nil, error: "connection never opened",
                      errorDetails: ExecFailureEvidence(dispatched: false)),
                .init(host: "wire", result: nil, error: "connection lost",
                      errorDetails: ExecFailureEvidence(dispatched: true, outcomeUnknown: true)),
            ], totalHosts: 4, successful: 0, failed: 3, skipped: 1, stoppedEarly: true)
        let reconciled = ExecutionBatchEvidence.reconcile(response, targets: targets)
        let rows = ExecutionCompare.rows(targets: targets, response: reconciled)
        #expect(rows.map(ExecutionBatchEvidence.Outcome.init) == [.nonZeroExit(7), .notExecuted, .unknown, .notExecuted])
        #expect(rows.last?.skipped == true)
    }

    @Test func localRunReferenceCopiesOnlyTypedMetadata() throws {
        let state = Workspace()
        state.seedForTest(hosts: [host("alpha"), host("beta")])
        let trace = ExecutionRunTrace(service: ExecutionServiceBinding(state), source: "native", routes: [:])
        let id = UUID()
        let single = try json(trace.reference(id: id, host: "alpha"))
        #expect(single["type"] as? String == "localRun")
        #expect(single["id"] as? String == id.uuidString)
        #expect(single["host"] as? String == "alpha")
        #expect(single["source"] as? String == "native")
        #expect(single["service_kind"] as? String == "local")
        #expect(single["request_id"] == nil && single["batch_request_id"] == nil)
        #expect(single["command"] == nil && single["output"] == nil)

        let batch = try json(trace.batchReference(id: id, targets: ["alpha", "beta"]))
        #expect(batch["id"] as? String == id.uuidString)
        #expect(batch["hosts"] as? [String] == ["alpha", "beta"])
        #expect(batch["host"] == nil && batch["request_id"] == nil)
    }

    private func json(_ reference: AgentOperationReference) throws -> [String: Any] {
        let decoded = try JSONSerialization.jsonObject(with: Data(reference.copyText.utf8))
        return try #require(decoded as? [String: Any])
    }

    private func host(_ name: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1")
    }
}

@MainActor
private final class TraceExecutionService: ExecutionService {
    var singleHostOverride: String?
    var singleRequests: [ExecutionRequest] = []
    var batchRequests: [ExecMultiRequest] = []

    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
        singleRequests.append(request)
        return makeTraceResult(singleHostOverride ?? request.host, exit: 9)
    }

    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
        batchRequests.append(request)
        return ExecMultiBatchResult(results: request.hosts.map { host in
            .init(host: host, result: makeTraceResult(host, exit: host == "beta" ? nil : 0), error: nil)
        }, totalHosts: request.hosts.count, successful: request.hosts.count, failed: 0)
    }

    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] { [] }

    func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview {
        ExecPreview(targets: [], overallRisk: "low", requiresApproval: false)
    }

    func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult { RiskCheckResult(riskLevel: "low") }
    func hostPolicy(_ host: String) async throws -> HostPolicySummary { HostPolicySummary(host: host) }
    func localEnvironments() async throws -> LocalEnvironmentCatalog { .unavailable }
}

private func makeTraceResult(_ host: String, exit: Int?) -> ExecResult {
    ExecResult(host: host, command: "private-command", exitCode: exit, stdout: "private-output",
               stderr: "", durationMs: 1)
}
