import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite("Mac 0.7.1 execution targets")
struct Mac071ExecutionTargetTests {
    @Test("The console target replaces an empty form default and matches the preview and receipt")
    func activeConsoleHost() async throws {
        let (model, service) = makeModel()
        model.setSingleTarget(.local)
        model.prepareConsoleLaunch(activeTarget: .host("beta"))

        #expect(model.singleTarget == .host("beta"))
        #expect(model.consoleSSHHost == "beta")
        #expect(service.singleRequests.isEmpty)
        model.setSingleCommand("echo console")
        await model.previewTask?.value
        #expect(service.previews.last?.host == "beta")
        #expect(try model.makeSingleRequest().host == "beta")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(service.singleRequests.map(\.host) == ["beta"])
        #expect(service.singleRequests.first?.source == "native")
        #expect(model.singleRun?.target == .host("beta"))
        #expect(model.singleRun?.result?.host == "beta")
    }

    @Test("The local pane selects local, preserves a conflicting SSH draft and never submits")
    func localConsoleTarget() async throws {
        let (model, service) = makeModel()
        let pane = TerminalSession(target: .local, number: 1)
        let alias = TerminalSession(profile: Host(name: "local", host: "example.test"), number: 2)
        #expect(alias.executionTarget == .unselected)
        model.prepareConsoleLaunch(activeTarget: .host("beta"))
        model.prepareConsoleLaunch(activeTarget: pane.executionTarget)
        #expect(model.singleTarget == .local)
        #expect(model.consoleSSHHost == nil)
        model.setSingleCommand("echo local")
        await model.previewTask?.value
        #expect(model.prepareSingleRequest()?.host == "local")
        model.prepareConsoleLaunch(activeTarget: pane.executionTarget)
        #expect(!model.singleTargetNeedsConfirmation)

        model.setSingleTarget(.host("beta"))
        model.setSingleCommand("echo keep-beta")
        model.prepareConsoleLaunch(activeTarget: pane.executionTarget)
        #expect(model.singleCommand == "echo keep-beta")
        #expect(model.singleTarget == .host("beta"))
        #expect(model.singleTargetNeedsConfirmation)
        #expect(!model.canRunSingle)
        #expect(service.singleRequests.isEmpty)
    }

    @Test("Without an active terminal the console requires an explicit target, including local")
    func chooseLocalWithoutTerminal() async {
        let (model, service) = makeModel()
        model.prepareConsoleLaunch(activeTarget: .unselected)
        model.setSingleCommand("echo local")
        await model.previewTask?.value
        #expect(model.singleTarget == .unselected)
        #expect(!model.canRunSingle)
        #expect(model.prepareSingleRequest() == nil)
        #expect(!model.runSingle())
        #expect(service.previews.isEmpty && service.riskChecks.isEmpty)
        #expect(service.singleRequests.isEmpty)

        model.setSingleTarget(.local)
        await model.previewTask?.value
        #expect(service.riskChecks.count == 1)
        #expect(model.prepareSingleRequest()?.host == "local")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(service.singleRequests.map(\.host) == ["local"])
        #expect(model.singleRun?.result?.host == "local")
    }

    @Test("Reopening a single draft from another terminal preserves all input and blocks both submission paths")
    func singleDraftReentry() async throws {
        let (model, service) = makeModel()
        model.prepareConsoleLaunch(activeTarget: .host("alpha"))
        model.setSingleCommand("  printf retained  ")
        model.setSingleTimeoutText("17")
        model.stdinText = "retained stdin\n"
        model.reasonText = "retained reason"
        await model.previewTask?.value
        model.windowDidClose()
        model.prepareConsoleLaunch(activeTarget: .host("beta"))

        #expect(model.singleCommand == "  printf retained  ")
        #expect(model.singleTarget == .host("alpha"))
        #expect(model.singleTargetNeedsConfirmation)
        #expect(model.consoleSSHHost == "beta")
        #expect(!model.canRunSingle)
        #expect(!model.runSingle())
        #expect(model.prepareSingleRequest() == nil)
        #expect(model.singleRisk.isEmpty)
        #expect(service.previews.map(\.host) == ["alpha"])
        #expect(service.singleRequests.isEmpty)

        model.setSingleTarget(.host("alpha"))
        #expect(model.canRunSingle)
        model.prepareConsoleLaunch(activeTarget: .unselected)
        #expect(model.singleTargetNeedsConfirmation)
        #expect(!model.canRunSingle)
        model.prepareConsoleLaunch(activeTarget: .host("beta"))
        model.setSingleTarget(.host("beta"))
        await model.previewTask?.value
        #expect(service.previews.last?.host == "beta")
        let request = try model.makeSingleRequest()
        #expect(request.host == "beta")
        #expect(request.command == "  printf retained  ")
        #expect(request.stdin == "retained stdin\n")
        #expect(request.reason == "retained reason")
        #expect(request.timeoutSecs == 17)
        #expect(service.singleRequests.isEmpty)
    }

    @Test("An SSH alias using a local execution identifier cannot become a local request",
          arguments: ["local", "local:probe"])
    func rejectsReservedSSHAlias(_ alias: String) {
        let service = RecordingExecutionService()
        let model = ExecutionModel(service: service, hosts: [Self.host(alias)], previewDebounce: .zero)
        model.prepareConsoleLaunch(activeTarget: .host(alias))
        #expect(model.consoleSSHHost == nil)
        #expect(model.singleTarget == .unselected)

        model.setSingleTarget(.host(alias))
        model.setSingleCommand("echo reserved")
        #expect(!model.runSingle())
        #expect(model.prepareSingleRequest() == nil)
        #expect(service.singleRequests.isEmpty)
    }

    @Test("Removing the selected alias never substitutes the remaining host or local")
    func removedHost() {
        let (model, service) = makeModel()
        model.prepareConsoleLaunch(activeTarget: .host("alpha"))
        model.setSingleCommand("echo retained")
        model.sync(hosts: [Self.host("beta")], groups: [])
        #expect(model.singleTarget == .unselected)
        #expect(model.consoleSSHHost == nil)
        #expect(model.singleCommand == "echo retained")
        #expect(!model.runSingle())
        #expect(model.prepareSingleRequest() == nil)
        #expect(service.singleRequests.isEmpty)
    }

    @Test("A filtered batch exposes its full selection and freezes only visible targets after trimming")
    func filteredBatchTargets() async throws {
        let (model, service) = makeModel()
        model.setMode(.batch)
        model.setBatchCommand("echo batch")
        model.setBatchSelection(["alpha", "beta"])
        model.setHostQuery("alpha")
        await model.previewTask?.value

        #expect(model.selectedBatchTargets == ["alpha", "beta"])
        #expect(model.hiddenBatchTargets == ["beta"])
        #expect(service.previews.last?.hosts == ["alpha", "beta"])
        #expect(model.batchTargetsNeedConfirmation)
        #expect(!model.runBatch())
        #expect(throws: ValidationError.self) { try model.makeBatchRequest() }
        #expect(service.batchRequests.isEmpty)

        model.confirmBatchTargets()
        #expect(try model.makeBatchRequest().hosts == ["alpha", "beta"])
        model.setHostQuery("beta")
        #expect(model.hiddenBatchTargets == ["alpha"])
        #expect(model.batchTargetsNeedConfirmation)
        model.setHostQuery("alpha")
        #expect(model.batchTargetsNeedConfirmation)
        model.keepVisibleBatchTargets()
        await model.previewTask?.value
        #expect(model.hiddenBatchTargets.isEmpty)
        #expect(service.previews.last?.hosts == ["alpha"])
        #expect(try model.makeBatchRequest().hosts == ["alpha"])
        #expect(model.runBatch())
        model.setBatchSelection(["beta"])
        await model.waitForBatchRunToFinish()
        #expect(service.batchRequests.map(\.hosts) == [["alpha"]])
        #expect(model.batchRun?.targets == ["alpha"])
        #expect(model.batchRows.map(\.host) == ["alpha"])
    }

    @Test("A reopened batch requires confirmation even after the saved filter is cleared")
    func batchDraftReentry() async throws {
        let (model, service) = makeModel()
        model.prepareConsoleLaunch(activeTarget: .host("alpha"))
        model.setMode(.batch)
        model.setBatchCommand("  echo retained  ")
        model.setBatchSelection(["alpha", "beta"])
        model.setHostQuery("alpha")
        model.confirmBatchTargets()
        #expect(try model.makeBatchRequest().hosts == ["alpha", "beta"])

        model.windowDidClose()
        model.prepareConsoleLaunch(activeTarget: .host("beta"))
        #expect(model.mode == .batch)
        #expect(model.batchCommand == "  echo retained  ")
        #expect(model.hostQuery == "alpha")
        #expect(model.hiddenBatchTargets == ["beta"])
        #expect(model.batchSelectionNeedsReview)
        model.setHostQuery("")
        #expect(!model.canRunBatch)
        #expect(throws: ValidationError.self) { try model.makeBatchRequest() }

        model.confirmBatchTargets()
        #expect(model.canRunBatch)
        #expect(service.batchRequests.isEmpty)
        model.prepareConsoleLaunch(activeTarget: .host("alpha"))
        #expect(model.batchSelectionNeedsReview)
        #expect(!model.runBatch())
        model.confirmBatchTargets()
        #expect(model.runBatch())
        await model.waitForBatchRunToFinish()
        #expect(service.batchRequests.map(\.hosts) == [["alpha", "beta"]])
    }

    @Test("Changing a hidden endpoint invalidates prior confirmation, even with the same alias")
    func changedHiddenEndpoint() throws {
        let (model, service) = makeModel()
        model.setMode(.batch)
        model.setBatchCommand("echo frozen")
        model.setBatchSelection(["alpha", "beta"])
        model.setHostQuery("alpha")
        model.confirmBatchTargets()
        model.sync(hosts: [Self.host("alpha"), Self.host("beta")], groups: [])
        #expect(model.canRunBatch)

        var replacement = Self.host("beta")
        replacement.port = 2222
        model.sync(hosts: [Self.host("alpha"), replacement], groups: [])
        #expect(model.batchTargetsNeedConfirmation)
        #expect(!model.runBatch())
        #expect(service.batchRequests.isEmpty)
        model.keepVisibleBatchTargets()
        #expect(try model.makeBatchRequest().hosts == ["alpha"])
    }

    private func makeModel() -> (ExecutionModel, RecordingExecutionService) {
        let service = RecordingExecutionService()
        let model = ExecutionModel(service: service, hosts: [Self.host("alpha"), Self.host("beta")],
                                   previewDebounce: .zero)
        return (model, service)
    }

    private static func host(_ name: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "tester", port: 22, keyPath: nil,
                             jumpHost: nil, proxyId: nil, riskOverride: nil, tags: nil, group: nil,
                             env: nil, role: nil, owner: nil, initCommand: nil, aiAllowed: true)
    }
}

@MainActor
private final class RecordingExecutionService: ExecutionService {
    var singleRequests: [ExecutionRequest] = []
    var batchRequests: [ExecMultiRequest] = []
    var previews: [ExecPreviewRequest] = []
    var riskChecks: [RiskCheckRequest] = []

    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
        singleRequests.append(request)
        return result(host: request.host, command: request.command)
    }

    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
        batchRequests.append(request)
        let rows = request.hosts.map { host in
            ExecMultiResult(host: host, result: result(host: host, command: request.command), error: nil)
        }
        return ExecMultiBatchResult(results: rows, totalHosts: rows.count, successful: rows.count, failed: 0)
    }

    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] { [] }

    func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview {
        previews.append(request)
        let hosts = request.hosts ?? request.host.map { [$0] } ?? []
        return ExecPreview(targets: hosts.map { host in
            ExecPreviewTarget(host: host, riskLevel: "low", needsForce: false,
                              blocked: false, timeoutSecs: request.timeoutSecs ?? 60)
        }, overallRisk: "low", requiresApproval: false)
    }

    func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult {
        riskChecks.append(request)
        return RiskCheckResult(riskLevel: "low")
    }

    func hostPolicy(_ host: String) async throws -> HostPolicySummary {
        HostPolicySummary(host: host)
    }

    func localEnvironments() async throws -> LocalEnvironmentCatalog { .unavailable }

    private func result(host: String, command: String) -> ExecResult {
        ExecResult(host: host, command: command, exitCode: 0, stdout: host, stderr: "", durationMs: 1)
    }
}
