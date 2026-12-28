import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct M073WorkbenchCopyTests {
    @Test func unknownExecutionKeepsItsWarningAndCopyableEvidence() throws {
        let error = DaemonError(message: "response interrupted", status: 503, traceId: "probe-trace",
                               kind: .resultUnknown, code: "RESULT_UNKNOWN")
        let request = ExecutionRequest(host: "local:probe", command: "printf probe", stdin: "private input")
        var run = SingleRun(target: .namedEnvironment("local:probe"), request: request, startedAt: Date(),
                            phase: .unknown(error.localizedDescription), predictedApproval: false)
        run.error = ExecutionModel.diagnosticText(error)
        run.failureEvidence = ExecFailureEvidence(dispatched: true, outcomeUnknown: true, processStopped: false,
                                                   outputComplete: false, stdout: "partial\nsecond line",
                                                   stderr: "[REDACTED]", truncated: true, droppedBytes: 42)

        let summary = try #require(run.phase.workbenchDetail)
        #expect(summary == L("命令可能已在目标上执行。请先核对审计，应用不会自动重发。"))
        #expect(!summary.contains("probe-trace"))

        let copy = try #require(run.failureTechnicalDetails)
        #expect(copy.contains("targets: local:probe"))
        #expect(copy.contains("HTTP 503"))
        #expect(copy.contains("response interrupted"))
        #expect(copy.contains("probe-trace"))
        #expect(copy.contains("code: RESULT_UNKNOWN"))
        #expect(copy.contains("dispatched: true"))
        #expect(copy.contains("outcome_unknown: true"))
        #expect(copy.contains("process_stopped: false"))
        #expect(copy.contains("output_complete: false"))
        #expect(copy.contains("truncated: true"))
        #expect(copy.contains("dropped_bytes: 42"))
        #expect(copy.contains("--- stdout ---\npartial\nsecond line\n--- stderr ---\n[REDACTED]"))
        #expect(!copy.contains("private input"))
    }

    @Test func batchRefusalKeepsFrozenTargetsInDiagnostics() throws {
        let targets = ["first-host", "second-host"]
        let request = ExecMultiRequest(hosts: targets, command: "printf probe")
        var run = BatchRun(targets: targets, request: request, startedAt: Date(),
                           phase: .running, predictedApproval: false)
        #expect(run.failureTechnicalDetails == nil)

        run.phase = .rejected("approval denied")
        let copy = try #require(run.failureTechnicalDetails)
        #expect(copy == "targets: first-host, second-host\napproval denied")
        #expect(run.phase.workbenchDetail == L("请求未获执行授权。"))
    }

    @Test func localRiskDetailsPreserveRoutesAndDiagnosticText() throws {
        let empty = RiskAssessment()
        #expect(empty.technicalDetails(isLocal: false) == nil)

        let risk = RiskAssessment(matchedRule: "probe rule", error: "HTTP 403 · probe trace", localTarget: true)
        let copy = try #require(risk.technicalDetails(isLocal: false))
        #expect(copy.contains("/risk/check · /local-exec"))
        #expect(copy.contains("probe rule"))
        #expect(copy.contains("HTTP 403 · probe trace"))
        #expect(RiskAssessment(riskLevel: "low").technicalDetails(isLocal: false) == "/exec/preview")
    }

    @Test func pingAndPlaybooksUseUserFacingIntroductionsAndDisclosedTechnicalDetails() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative/Views")
        let execution = try String(contentsOf: sources.appending(path: "ExecutionWindow.swift"), encoding: .utf8)
        let playbooks = try String(contentsOf: sources.appending(path: "PlaybooksWindow.swift"), encoding: .utf8)
        #expect(execution.contains("检查当前服务能否通过 SSH 连接所选主机"))
        #expect(execution.contains("text: \"POST /ping · ssh_connect\", identifier: \"exec-ping-technical\""))
        #expect(execution.contains("DisclosureGroup(isExpanded: $disclosed)"))
        #expect(execution.contains("copyToPasteboard(text)"))
        #expect(playbooks.contains("编排命令，预演后在所选 SSH 主机上运行。"))
        #expect(playbooks.contains("WorkbenchTechnicalDetails(text: error, identifier: \"playbook-run-technical\")"))
        #expect(playbooks.contains("identifier: \"playbooks-technical\""))
    }
}
