import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Fixtures

@MainActor
private final class MockExecutionService: ExecutionService {
    var singleRequests: [ExecutionRequest] = []
    var singleTimeouts: [TimeInterval] = []
    var batchRequests: [ExecMultiRequest] = []
    var batchTimeouts: [TimeInterval] = []
    var pingRequests: [PingRequest] = []
    var pingTimeouts: [TimeInterval] = []
    var previewRequests: [ExecPreviewRequest] = []
    var riskRequests: [RiskCheckRequest] = []
    var policyRequests: [String] = []
    var callCount = 0

    var singleHandler: @MainActor (ExecutionRequest) async throws -> ExecResult = { request in
        ExecResult(host: request.host, command: request.command, exitCode: 0,
                   stdout: "ok\n", stderr: "", durationMs: 3)
    }
    var batchHandler: @MainActor (ExecMultiRequest) async throws -> ExecMultiBatchResult = { request in
        ExecMultiBatchResult(results: request.hosts.map {
            ExecMultiResult(host: $0, result: ExecResult(host: $0, command: request.command,
                                                          exitCode: 0, stdout: "ok\n", stderr: "",
                                                          durationMs: 2), error: nil)
        }, totalHosts: request.hosts.count, successful: request.hosts.count, failed: 0)
    }
    var pingHandler: @MainActor (PingRequest) async throws -> [PingResult] = { request in
        request.hosts.map { PingResult(host: $0, reachable: true, latencyMs: 3, error: nil) }
    }
    var previewHandler: @MainActor (ExecPreviewRequest) async throws -> ExecPreview = { request in
        let command = request.command.lowercased()
        let risk = command.contains("blocked") ? "blocked" : (command.contains("risky") ? "high" : "low")
        let hosts = request.hosts ?? request.host.map { [$0] } ?? []
        return ExecPreview(targets: hosts.map {
            ExecPreviewTarget(host: $0, riskLevel: risk, needsForce: risk == "high" || risk == "blocked",
                              blocked: risk == "blocked", timeoutSecs: request.timeoutSecs ?? 60)
        }, overallRisk: risk, requiresApproval: risk == "high")
    }
    var riskHandler: @MainActor (RiskCheckRequest) async throws -> RiskCheckResult = { request in
        let command = request.command.lowercased()
        return RiskCheckResult(riskLevel: command.contains("blocked") ? "blocked"
                               : (command.contains("risky") ? "high" : "low"))
    }
    var policyHandler: @MainActor (String) async throws -> HostPolicySummary = { host in
        HostPolicySummary(host: host, aiAllowed: true, low: "auto", medium: "required", high: "required",
                          policies: ["Approve fixture"])
    }

    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
        callCount += 1
        singleRequests.append(request)
        singleTimeouts.append(timeout)
        return try await singleHandler(request)
    }

    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
        callCount += 1
        batchRequests.append(request)
        batchTimeouts.append(timeout)
        return try await batchHandler(request)
    }

    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] {
        callCount += 1
        pingRequests.append(request)
        pingTimeouts.append(timeout)
        return try await pingHandler(request)
    }

    func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview {
        callCount += 1
        previewRequests.append(request)
        return try await previewHandler(request)
    }

    func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult {
        callCount += 1
        riskRequests.append(request)
        return try await riskHandler(request)
    }

    func hostPolicy(_ host: String) async throws -> HostPolicySummary {
        callCount += 1
        policyRequests.append(host)
        return try await policyHandler(host)
    }

    /// PM16. Defaults to an empty catalog: a workbench test that is not about
    /// local environments should not silently gain selectable targets.
    var environmentCatalog = LocalEnvironmentCatalog.unavailable
    var environmentError: (any Error)?

    func localEnvironments() async throws -> LocalEnvironmentCatalog {
        if let environmentError { throw environmentError }
        return environmentCatalog
    }
}

private func host(_ name: String, group: String? = "default", tags: [String]? = nil) -> Agent2SSHNative.Host {
    Host(name: name, host: "127.0.0.1", user: "tester", port: 22, keyPath: nil,
         jumpHost: nil, proxyId: nil, riskOverride: nil, tags: tags, group: group,
         env: nil, role: nil, owner: nil, initCommand: nil, aiAllowed: true)
}

private func result(_ host: String, exit: Int?, stdout: String = "", stderr: String = "",
                    truncated: Bool = false, dropped: Int = 0, duration: Int = 5) -> ExecResult {
    ExecResult(host: host, command: "cmd", exitCode: exit, stdout: stdout, stderr: stderr,
               durationMs: duration, riskLevel: "low", truncated: truncated, droppedBytes: dropped)
}

@MainActor
private func waitUntil(_ label: String, timeout: Duration = .seconds(3),
                       _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting for \(label)")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func encodeKeys<T: Encodable>(_ value: T) throws -> [String: Any] {
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let data = try encoder.encode(value)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func approval(id: String, host: String, command: String, source: String,
                      requestedAt: Date = Date()) throws -> Approval {
    let data = try JSONSerialization.data(withJSONObject: [
        "id": id, "host": host, "command": command, "risk_level": "medium",
        "requested_at": APITime.string(requestedAt), "ttl_secs": 60, "status": "pending",
        "context": ["source": source, "reason": "fixture"],
    ])
    return try Daemon.decode(Approval.self, from: data)
}

// MARK: - Contracts and request mapping

@MainActor
@Suite("PM03 Execution")
struct ExecutionTests {
    @Test("Request bodies match daemon fields and omit unsupported fields")
    func encodesDaemonContract() throws {
        let single = ExecutionRequest(host: "poc", command: "echo 中文\nline2", force: false,
                                      timeoutSecs: 12, stdin: "输入\n", maxOutputBytes: 4096,
                                      reason: "巡检", changeId: "CHG-1", sideEffect: "只读",
                                      source: "native")
        let singleKeys = try encodeKeys(single)
        #expect(Set(singleKeys.keys) == ["host", "command", "force", "timeout_secs", "stdin",
                                         "max_output_bytes", "reason", "change_id", "side_effect", "source"])
        #expect(singleKeys["force"] as? Bool == false)
        #expect(singleKeys["source"] as? String == "native")
        #expect(singleKeys["stdin"] as? String == "输入\n")

        let minimal: [String: Any] = try encodeKeys(ExecutionRequest(host: "local", command: "pwd"))
        #expect(minimal["source"] as? String == "native")
        #expect(minimal["force"] as? Bool == false)
        #expect(minimal["stdin"] == nil && minimal["timeout_secs"] == nil)

        let multi = ExecMultiRequest(
            hosts: ["a", "b"], command: "uname -a", force: false, timeoutSecs: 20,
            strategy: ExecutionStrategy(concurrency: 2, maxFailures: 1, batchSize: 3,
                                        pauseBetweenBatchesSecs: 0),
            reason: "批量", changeId: "CHG-2", source: "native")
        let multiKeys = try encodeKeys(multi)
        #expect(Set(multiKeys.keys) == ["hosts", "command", "force", "timeout_secs", "strategy",
                                         "reason", "change_id", "source"])
        #expect(multiKeys["stdin"] == nil && multiKeys["max_output_bytes"] == nil
                && multiKeys["side_effect"] == nil)
        let strategy = try #require(multiKeys["strategy"] as? [String: Any])
        #expect(Set(strategy.keys) == ["concurrency", "max_failures", "batch_size",
                                       "pause_between_batches_secs"])
        #expect(strategy["max_failures"] as? Int == 1)
        #expect(strategy["pause_between_batches_secs"] as? Int == 0)

        let pingKeys = try encodeKeys(PingRequest(hosts: ["poc"], timeoutSecs: 7))
        #expect(Set(pingKeys.keys) == ["hosts", "timeout_secs"])
        let previewKeys = try encodeKeys(ExecPreviewRequest(host: "poc", command: "echo hi",
                                                            timeoutSecs: 20))
        #expect(Set(previewKeys.keys) == ["host", "command", "timeout_secs"])
        let batchPreviewKeys = try encodeKeys(ExecPreviewRequest(hosts: ["a", "b"], command: "echo hi"))
        #expect(Set(batchPreviewKeys.keys) == ["hosts", "command"])
        let riskKeys = try encodeKeys(RiskCheckRequest(command: "echo hi"))
        #expect(Set(riskKeys.keys) == ["command"])
    }

    @Test("Selected UTF-8 stdin freezes exact bytes and separates empty from absent")
    func stdinFileAndExactOutputLimit() async throws {
        let model = ExecutionModel(service: MockExecutionService(), hosts: [host("a")])
        model.setSingleCommand("cat")
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("中文\r\nsecond\n\n".utf8)
        try bytes.write(to: file)
        await model.loadStdinFile(file)
        #expect(model.stdinFile?.byteCount == bytes.count)
        model.setOutputLimitUnit(.bytes)
        model.maxOutputBytesText = "17"
        let request = try model.makeSingleRequest()
        #expect(request.stdin.map { Data($0.utf8) } == bytes)
        #expect(request.maxOutputBytes == 17)
        let wire = try encodeKeys(request)
        // JSONSerialization bridges a leading U+FEFF out of the nested
        // NSString on macOS. Inspect the encoder's actual wire bytes as well
        // as the exact UTF-8 bytes recovered by the typed JSON decoder.
        struct StdinWire: Decodable { let stdin: String }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let body = try encoder.encode(request)
        #expect(body.range(of: Data([0xEF, 0xBB, 0xBF])) != nil)
        let decoded = try JSONDecoder().decode(StdinWire.self, from: body)
        #expect(Data(decoded.stdin.utf8) == bytes)
        #expect(wire["max_output_bytes"] as? Int == 17)

        // The file changes after preview. Neither submission entry point may
        // silently use stale data or fall back to typed text.
        try Data("replacement".utf8).write(to: file)
        #expect(model.prepareSingleRequest() == nil)
        #expect(model.stdinFileError != nil)
        #expect(!model.runSingle())

        try Data().write(to: file)
        await model.loadStdinFile(file)
        let empty = try encodeKeys(model.makeSingleRequest())
        #expect(empty["stdin"] as? String == "")
        model.clearStdin()
        let absent = try encodeKeys(model.makeSingleRequest())
        #expect(absent["stdin"] == nil)

        model.setOutputLimitUnit(.mebibytes)
        model.maxOutputMiBText = "2"
        #expect(try model.makeSingleRequest().maxOutputBytes == 2 * 1024 * 1024)
        model.setOutputLimitUnit(.bytes)
        #expect(model.maxOutputBytesText == "2097152")
        model.maxOutputBytesText = "0"
        #expect(!model.canRunSingle)
        model.maxOutputBytesText = "4294967297"
        #expect(!model.canRunSingle)
    }

    @Test("Unreadable and non-UTF-8 files block single submission until cleared")
    func unusableStdinFiles() async throws {
        let model = ExecutionModel(service: MockExecutionService(), hosts: [host("a")])
        model.setSingleCommand("cat")
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        await model.loadStdinFile(file)
        #expect(model.stdinFileError != nil)
        #expect(!model.canRunSingle)
        try Data([0xFF]).write(to: file)
        await model.loadStdinFile(file)
        #expect(model.stdinFileError != nil)
        #expect(!model.canRunSingle)
        model.clearStdin()
        #expect(try model.makeSingleRequest().stdin == nil)
    }

    @Test("Execution request timeouts are not the 8 second default")
    func requestTimeoutsRespectExecution() {
        #expect(ExecutionModel.singleRequestTimeout(5) >= 120)
        #expect(ExecutionModel.singleRequestTimeout(nil) > 60)
        #expect(ExecutionModel.batchRequestTimeout(30, hostCount: 2) >= 600)
        #expect(ExecutionModel.pingRequestTimeout(3) >= 30)
    }

    @Test("Single run sends once, keeps draft and maps nullable exit codes")
    func singleRunDeduplicatesAndMapsResults() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo 中文\n第二行")
        model.stdinText = "stdin 数据\n"
        #expect(try model.makeSingleRequest().stdin == "stdin 数据\n")
        #expect(try model.makeSingleRequest().force == false)

        service.singleHandler = { request in
            try await Task.sleep(for: .milliseconds(30))
            let code: Int? = request.command == "nonzero" ? 7
                : (request.command == "nil-exit" ? nil : 0)
            return ExecResult(host: request.host, command: request.command, exitCode: code,
                              stdout: "", stderr: "", durationMs: 9)
        }
        #expect(model.runSingle() == true)
        #expect(model.runSingle() == false, "second click while active must not send another request")
        try await waitUntil("single request sent") { service.singleRequests.count == 1 }
        #expect(service.singleRequests.count == 1)
        #expect(service.singleTimeouts[0] > 8)
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)
        #expect(model.singleCommand == "echo 中文\n第二行")

        for (command, expected): (String, ExecutionPhase) in [
            ("nonzero", .nonZeroExit(7)),
            ("nil-exit", .noExitCode),
        ] {
            model.setSingleCommand(command)
            #expect(model.runSingle() == true)
            await model.waitForSingleRunToFinish()
            #expect(model.singleRun?.phase == expected, "command \(command)")
        }
        #expect(service.singleRequests.count == 3)

        model.setSingleTarget(.local)
        model.setSingleCommand("pwd")
        #expect(model.runSingle() == true)
        await model.waitForSingleRunToFinish()
        #expect(service.singleRequests.last?.host == "local")
        #expect(service.singleRequests.last?.force == false)
    }

    @Test("Error classifier distinguishes timeout, rejection, unavailable and unknown")
    func classifiesErrors() {
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "command timed out after 2s",
                                                            status: 400, kind: .response))
                == .timedOut("command timed out after 2s"))
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "approval rejected",
                                                            status: 403, kind: .response))
                == .rejected("approval rejected"))
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "approval timed out",
                                                            status: 408, kind: .response))
                == .timedOut("等待审批超时：approval timed out"))
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "command blocked by risk policy",
                                                            status: 400, kind: .response))
                == .rejected("command blocked by risk policy"))
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "execution gate paused",
                                                            status: 423, kind: .response))
                == .rejected("执行已暂停：execution gate paused"))
        #expect(ExecutionModel.classifyFailure(DaemonError(message: "rate limited",
                                                            status: 429, kind: .response))
                == .rejected("执行限额：rate limited"))
        let unavailable = ExecutionModel.classifyFailure(DaemonError(message: "本地服务不可用：未连接",
                                                                      kind: .diagnostic))
        #expect(unavailable == .serviceUnavailable("本地服务不可用：未连接"))
        let unknown = ExecutionModel.classifyFailure(DaemonError(message: "socket lost",
                                                                  kind: .resultUnknown))
        if case .unknown = unknown {} else { Issue.record("expected unknown, got \(unknown)") }
        let shutdown = ExecutionModel.classifyFailure(DaemonError(message: "daemon shutting down",
                                                                   status: 503, kind: .response))
        if case .unknown = shutdown {} else { Issue.record("expected unknown for 503") }
        let failed = ExecutionModel.classifyFailure(DaemonError(message: "could not start process",
                                                                 status: 400, kind: .response))
        #expect(failed == .failed("could not start process"))
    }

    @Test("Failed or unknown single request is never retried automatically")
    func singleFailureNoRetry() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo maybe-executed")
        service.singleHandler = { _ in
            throw DaemonError(message: "The request timed out.", kind: .resultUnknown)
        }
        #expect(model.runSingle() == true)
        await model.waitForSingleRunToFinish()
        if case .unknown = try #require(model.singleRun?.phase) {} else {
            Issue.record("expected unknown")
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(service.singleRequests.count == 1, "unknown result must never auto-retry")
    }

    @Test("Closing the window cancels local wait and reports unknown without retry")
    func closeCancelsAndMarksUnknown() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("sleep 30")
        service.singleHandler = { _ in
            try await Task.sleep(for: .seconds(5))
            return result("a", exit: 0)
        }
        #expect(model.runSingle() == true)
        try await waitUntil("request sent") { service.singleRequests.count == 1 }
        #expect(model.singleRun?.phase == .running)
        model.windowDidClose()
        if case .unknown(let detail) = try #require(model.singleRun?.phase) {
            #expect(detail.contains("窗口已关闭"))
            #expect(detail.contains("未自动重试"))
        } else {
            Issue.record("expected unknown after close")
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(service.singleRequests.count == 1)
        #expect(model.singleRun?.phase != .success)
    }

    @Test("Preview uses debounce, stale response guard and local risk_check route")
    func previewDebouncesAndIsolatesStaleResponses() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b")],
                                   groups: [], previewDebounce: .milliseconds(10))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo one")
        model.setSingleCommand("echo two")
        await model.previewTask?.value
        #expect(!model.singleRisk.checking)
        #expect(service.previewRequests.count == 1, "debounce must coalesce rapid edits")
        #expect(service.previewRequests.last?.host == "a")
        #expect(service.previewRequests.last?.command == "echo two")
        #expect(service.policyRequests.last == "a")
        #expect(model.singleRisk.riskLevel == "low")

        // A stale preview that ignores cancellation must not overwrite a newer target.
        var releaseSlow: CheckedContinuation<Void, Never>?
        service.previewHandler = { request in
            if request.host == "a", request.command == "echo slow" {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    releaseSlow = continuation
                }
                return ExecPreview(targets: [ExecPreviewTarget(host: "a", riskLevel: "high",
                                                               needsForce: true)],
                                   overallRisk: "high", requiresApproval: true)
            }
            return ExecPreview(targets: [ExecPreviewTarget(host: "b", riskLevel: "low")],
                               overallRisk: "low", requiresApproval: false)
        }
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo slow")
        let slowTask = try #require(model.previewTask)
        try await waitUntil("slow preview in flight", timeout: .seconds(20)) { releaseSlow != nil }
        let response = try #require(releaseSlow)
        #expect(service.previewRequests.contains { $0.host == "a" && $0.command == "echo slow" })
        model.setSingleTarget(.host("b"))
        model.setSingleCommand("echo fast")
        await model.previewTask?.value
        #expect(model.singleRisk.riskLevel == "low")
        #expect(model.singleRisk.targets.first?.host == "b")
        response.resume()
        await slowTask.value
        #expect(model.singleRisk.riskLevel == "low", "stale host a preview must be ignored")
        #expect(model.singleRisk.targets.first?.host == "b")

        let previewCount = service.previewRequests.count
        let policyCount = service.policyRequests.count
        model.setSingleTarget(.local)
        model.setSingleCommand("echo 本机")
        await model.previewTask?.value
        #expect(model.singleRisk.riskLevel != nil && model.singleRisk.localTarget)
        #expect(service.previewRequests.count == previewCount, "local must not call /exec/preview")
        #expect(service.policyRequests.count == policyCount)
        #expect(service.riskRequests.last?.command == "echo 本机")
        #expect(service.riskRequests.last?.host == nil)

        model.setMode(.batch)
        model.setBatchSelection(["a", "b"])
        model.setBatchCommand("echo batch")
        await model.previewTask?.value
        #expect(model.batchRisk.riskLevel != nil && !model.batchRisk.checking)
        #expect(service.previewRequests.last?.hosts == ["a", "b"])
        #expect(service.previewRequests.last?.host == nil)
        #expect(service.previewRequests.last?.command == "echo batch")
    }

    /// PM03-R1. The contract cannot tie a card to the request that raised it, so
    /// no approval in the list may change a run's phase. This replaces the old
    /// `approvalObservation` test, which asserted that a same-host, same-source,
    /// recently-created card *was* the run's approval — the behaviour that let
    /// another client's request put this run into `.awaitingApproval`.
    ///
    /// The old test also asserted `approvalDecisionObserved == true` when a card
    /// disappeared. That was the second half of the bug: an unrelated card going
    /// away was read as "this command was approved".
    @Test("PM03-R1: no card in the list can change a run's phase")
    func approvalObservation() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo risky-but-preview-low")
        var continuation: CheckedContinuation<ExecResult, Error>?
        service.singleHandler = { request in
            try await withCheckedThrowingContinuation { cont in
                continuation = cont
            }
        }
        #expect(model.runSingle() == true)
        try await waitUntil("request running") { service.singleRequests.count == 1 }
        #expect(model.singleRun?.phase == .running)

        // Every shape of "somebody else's card" leaves the run alone.
        let cases: [(String, Approval)] = [
            ("same command, other host", try approval(id: "other-host", host: "b",
                                                      command: "echo risky-but-preview-low", source: "native")),
            ("same host, other source", try approval(id: "wrong-source", host: "a",
                                                     command: "echo risky-but-preview-low", source: "mcp")),
            ("same host, same source, other command", try approval(id: "independent-native-client", host: "a",
                                                                  command: "echo unrelated", source: "native")),
            ("same host, same source, same command, other request", try approval(id: "twin", host: "a",
                                                                                command: "echo risky-but-preview-low", source: "native")),
            ("same host, same source, rewritten command", try approval(id: "rewritten", host: "a",
                                                                      command: "some rewritten command", source: "native")),
        ]
        for (label, card) in cases {
            model.observeApprovals([card])
            #expect(model.singleRun?.phase == .running,
                    "一张无关审批不得改变执行状态：\(label)")
            #expect(model.singleRun?.approvalDecisionObserved == false,
                    "无关审批出现时不得记成已收到决定：\(label)")
            // The host-level count is still reported, because that is a fact.
            #expect(model.pendingApprovalCount == 1)
        }

        // Several at once on the same host: still a host-level fact only.
        model.observeApprovals([cases[2].1, cases[3].1])
        #expect(model.singleRun?.phase == .running)
        #expect(model.pendingApprovalCount == 2)
        #expect(model.pendingApprovals(for: "a") == 2)
        #expect(model.pendingApprovals(for: "b") == 0)

        // A card going away is not a decision on this run.
        model.observeApprovals([])
        #expect(model.singleRun?.phase == .running)
        #expect(model.singleRun?.approvalDecisionObserved == false,
                "无关审批消失不得被解释成本次命令已获批准")
        #expect(model.pendingApprovalCount == 0)

        // Only the daemon's own response ends the run.
        continuation?.resume(returning: result("a", exit: 0, stdout: "done\n"))
        continuation = nil
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)
        #expect(model.singleRun?.result?.stdout == "done\n")
    }

    /// The preview's prediction is the only source of `.awaitingApproval`, and it
    /// survives cards appearing and disappearing because it is a statement about
    /// the request, not an observation of the list.
    @Test("PM03-R1: awaitingApproval is the preview prediction and nothing else")
    func approvalPhaseIsOnlyAPrediction() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo gated")
        await model.previewTask?.value
        #expect(model.singleRisk.riskLevel != nil && !model.singleRisk.checking)
        // Make the preview predict an approval, which is what a gated policy does.
        service.previewHandler = { request in
            ExecPreview(targets: (request.hosts ?? request.host.map { [$0] } ?? []).map {
                ExecPreviewTarget(host: $0, riskLevel: "high", needsForce: true,
                                  blocked: false, timeoutSecs: request.timeoutSecs ?? 60)
            }, overallRisk: "high", requiresApproval: true)
        }
        model.setSingleCommand("echo gated-2")
        await model.previewTask?.value
        #expect(model.singleRisk.requiresApproval)

        var continuation: CheckedContinuation<ExecResult, Error>?
        service.singleHandler = { _ in
            try await withCheckedThrowingContinuation { cont in continuation = cont }
        }
        #expect(model.runSingle())
        try await waitUntil("request running") { service.singleRequests.count == 1 }
        // Predicted: the phase says so before any card exists.
        #expect(model.singleRun?.phase == .awaitingApproval)
        #expect(model.singleRun?.predictedApproval == true)
        // Its wording must not claim a confirmed wait.
        #expect(ExecutionPhase.awaitingApproval.title.contains("预计"))
        #expect(ExecutionPhase.awaitingApproval.detail?.contains("无法从协议确认") == true)

        // A card appearing does not confirm it; a card leaving does not clear it.
        model.observeApprovals([try approval(id: "any", host: "a", command: "echo other", source: "native")])
        #expect(model.singleRun?.phase == .awaitingApproval)
        model.observeApprovals([])
        #expect(model.singleRun?.phase == .awaitingApproval,
                "审批列表变化不改变预测状态")
        #expect(model.singleRun?.approvalDecisionObserved == false)

        continuation?.resume(returning: result("a", exit: 0, stdout: "ok\n"))
        continuation = nil
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)
    }

    /// A rejection is the daemon's answer, so it must reach the run through the
    /// response path — not through a card vanishing from the list.
    @Test("PM03-R1: rejection arrives as the response, never as a disappearing card")
    func rejectionComesFromTheResponse() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setSingleTarget(.host("a"))
        model.setSingleCommand("echo deny-me")
        service.singleHandler = { _ in
            // A rejection is an HTTP answer, so `kind` is `.response` — the
            // default `.diagnostic` would be classified as "service unavailable".
            throw DaemonError(message: "approval rejected", status: 403, kind: .response)
        }
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        if case .rejected = try #require(model.singleRun?.phase) {} else {
            Issue.record("expected rejected, got \(String(describing: model.singleRun?.phase))")
        }
        #expect(model.singleRun?.result == nil, "被拒绝时没有执行结果")
        // A card disappearing afterwards must not turn this into a success.
        model.observeApprovals([])
        #expect(model.singleRun?.phase != .success)
        #expect(model.singleRun?.approvalDecisionObserved == false)
    }

    /// Two clients, one host: each run keeps its own state, and neither adopts
    /// the other's card.
    @Test("PM03-R1: two runs on one host do not share approval state")
    func concurrentRunsOnOneHostStaySeparate() async throws {
        let service = MockExecutionService()
        let mine = ExecutionModel(service: service, hosts: [host("a")],
                                  groups: [], previewDebounce: .milliseconds(5))
        let theirs = ExecutionModel(service: service, hosts: [host("a")],
                                    groups: [], previewDebounce: .milliseconds(5))
        var mineCont: CheckedContinuation<ExecResult, Error>?
        var theirsCont: CheckedContinuation<ExecResult, Error>?
        var calls = 0
        service.singleHandler = { _ in
            calls += 1
            let index = calls
            return try await withCheckedThrowingContinuation { cont in
                if index == 1 { mineCont = cont } else { theirsCont = cont }
            }
        }
        for model in [mine, theirs] {
            model.setSingleTarget(.host("a"))
            model.setSingleCommand("echo mine")
            #expect(model.runSingle())
        }
        try await waitUntil("both requests in flight") { calls == 2 }
        #expect(mine.singleRun?.phase == .running)
        #expect(theirs.singleRun?.phase == .running)

        // The other client's card exists on the same host and source label.
        mine.observeApprovals([try approval(id: "theirs", host: "a", command: "echo theirs", source: "native")])
        theirs.observeApprovals([try approval(id: "theirs", host: "a", command: "echo theirs", source: "native")])
        #expect(mine.singleRun?.phase == .running)
        #expect(theirs.singleRun?.phase == .running)

        mineCont?.resume(returning: result("a", exit: 0, stdout: "mine\n"))
        mineCont = nil
        await mine.waitForSingleRunToFinish()
        // One run finishing says nothing about the other.
        #expect(mine.singleRun?.phase == .success)
        #expect(theirs.singleRun?.phase == .running)

        theirsCont?.resume(returning: result("a", exit: 1, stdout: "", stderr: "boom\n"))
        theirsCont = nil
        await theirs.waitForSingleRunToFinish()
        if case .nonZeroExit = try #require(theirs.singleRun?.phase) {} else {
            Issue.record("expected nonZeroExit, got \(String(describing: theirs.singleRun?.phase))")
        }
        #expect(calls == 2, "每次提交只执行一次")
    }

    /// A batch with one host that has an unrelated card must not be marked as
    /// waiting as a whole, and its per-host results stay attributed.
    @Test("PM03-R1: a batch is not polluted by one host's unrelated approval")
    func batchNotPollutedByOneHostsApproval() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setMode(.batch)
        model.setBatchSelection(["a", "b"])
        model.setBatchCommand("echo batch")
        var continuation: CheckedContinuation<ExecMultiBatchResult, Error>?
        service.batchHandler = { _ in
            try await withCheckedThrowingContinuation { cont in continuation = cont }
        }
        #expect(model.runBatch())
        try await waitUntil("batch running") { service.batchRequests.count == 1 }
        #expect(model.batchRun?.phase == .running)

        // Only host a has a card, from another client.
        model.observeApprovals([try approval(id: "other-a", host: "a", command: "echo other", source: "native")])
        #expect(model.batchRun?.phase == .running, "一台主机上的无关审批不得把整批标记为等待")
        #expect(model.pendingApprovals(for: "a") == 1)
        #expect(model.pendingApprovals(for: "b") == 0)
        #expect(model.pendingApprovalCount == 1)

        model.observeApprovals([])
        #expect(model.batchRun?.phase == .running)
        #expect(model.batchRun?.approvalDecisionObserved == false)

        // The real result still lands per host.
        continuation?.resume(returning: ExecMultiBatchResult(
            results: [
                ExecMultiResult(host: "a", result: result("a", exit: 0, stdout: "a-ok\n"), error: nil),
                ExecMultiResult(host: "b", result: nil, error: "unreachable"),
            ], totalHosts: 2, successful: 1, failed: 1))
        continuation = nil
        await model.waitForBatchRunToFinish()
        #expect(model.batchRun?.phase == .batchFinished(successful: 1, failed: 1, skipped: 0))
        #expect(service.batchRequests.count == 1, "审批列表变化不得触发重发")
    }

    @Test("Batch freezes targets and command; result views never re-execute")
    func batchFrozenAndNoReexecution() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setMode(.batch)
        model.setBatchSelection(["a", "b"])
        model.setBatchCommand("printf batch")
        service.batchHandler = { request in
            try await Task.sleep(for: .milliseconds(30))
            return ExecMultiBatchResult(
                results: [
                    ExecMultiResult(host: "b", result: result("b", exit: 2, stdout: "B\n"),
                                    error: nil),
                    ExecMultiResult(host: "a", result: result("a", exit: 0, stdout: "same\n"),
                                    error: nil),
                ],
                totalHosts: 2, successful: 1, failed: 1)
        }
        #expect(model.runBatch() == true)
        #expect(model.runBatch() == false, "double click must send one batch request")
        try await waitUntil("batch request sent") { service.batchRequests.count == 1 }
        #expect(service.batchRequests.count == 1)
        #expect(service.batchTimeouts[0] > 8)
        #expect(service.batchRequests[0].hosts == ["a", "b"])
        #expect(service.batchRequests[0].command == "printf batch")

        // Changing the next-run draft while active must not alter the running snapshot.
        model.setBatchSelection(["b"])
        model.setBatchCommand("next draft")
        await model.waitForBatchRunToFinish()
        #expect(model.batchRun?.targets == ["a", "b"])
        #expect(model.batchRun?.request.command == "printf batch")
        #expect(model.selectedBatchTargets == ["b"])
        #expect(model.batchRun?.phase == .batchFinished(successful: 1, failed: 1, skipped: 0))
        let rows = model.batchRows
        #expect(rows.map(\.host) == ["a", "b"], "rows keep frozen target order, joined by host")
        #expect(rows[0].result?.stdout == "same\n")
        #expect(rows[1].result?.exitCode == 2)
        #expect(!rows[0].isFailure && rows[1].isFailure)

        try await Task.sleep(for: .milliseconds(30)) // let next-draft preview settle
        let callsBefore = service.callCount
        model.setBatchResultTab(.failed)
        model.setBatchResultTab(.compare)
        model.setBatchActiveHost("b")
        model.setBatchBaselineHost("b")
        _ = model.batchComparison
        _ = model.batchRows
        model.setBatchBaselineHost("a")
        _ = model.batchComparison
        #expect(service.callCount == callsBefore, "switching result/diff views must not call daemon")
        #expect(model.batchComparison.comparisons.first { $0.host == "b" }?.status == .multipleDiffs)
    }

    @Test("Only exit zero succeeds; a skipped target is not a second failure")
    func batchTotalsKeepSkippedTargetsSeparate() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b"), host("c")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setMode(.batch)
        model.setBatchSelection(["a", "b", "c"])
        model.setBatchCommand("printf batch")
        service.batchHandler = { _ in
            ExecMultiBatchResult(results: [
                ExecMultiResult(host: "a", result: result("a", exit: 0), error: nil),
                ExecMultiResult(host: "b", result: result("b", exit: 4), error: nil),
            ], totalHosts: 3, successful: 1, failed: 1, skipped: 1, stoppedEarly: true)
        }
        #expect(model.runBatch())
        await model.waitForBatchRunToFinish()
        #expect(model.batchRun?.phase == .batchFinished(successful: 1, failed: 1, skipped: 1))
        #expect(model.batchCommandSuccesses == 1 && model.batchCommandFailures == 1)
        #expect(model.batchRows.filter(\.isFailure).map(\.host) == ["b"])
        #expect(model.batchRows.last?.failureKind == .skipped)
        #expect(service.batchRequests.count == 1)
    }

    @Test("Batch conflict, missing host and multiline request fields")
    func batchRequestValidation() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b"), host("c")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setMode(.batch)
        #expect(model.runBatch() == false)
        #expect(model.batchFormError != nil)
        model.setBatchCommand("echo hi")
        #expect(model.canRunBatch == false)
        model.setBatchSelection(["a", "b"])
        model.batchTimeoutText = "bad"
        #expect(model.canRunBatch == false)
        model.batchTimeoutText = "0"
        #expect(model.canRunBatch == false)
        model.setBatchTimeoutText("15")
        model.concurrencyText = "2"
        model.maxFailuresText = "1"
        model.batchSizeText = "5"
        model.pauseBetweenBatchesText = "0"
        #expect(model.canRunBatch)
        let request = try model.makeBatchRequest()
        #expect(request.hosts == ["a", "b"])
        #expect(request.timeoutSecs == 15)
        #expect(request.strategy == ExecutionStrategy(concurrency: 2, maxFailures: 1,
                                                      batchSize: 5, pauseBetweenBatchesSecs: 0))
        model.setBatchSelection(["a", "b", "a", "b"])
        #expect(model.selectedBatchTargets == ["a", "b"], "selection is deduplicated")
    }

    @Test("Client-side diff classifies errors, exit codes, truncation and grouping")
    func diffEngineAndComparison() throws {
        let same = ExecutionDiffEngine.diff(old: "a\nb\n", new: "a\nb\n")
        #expect(same.identical)
        #expect(same.lines.allSatisfy { $0.kind == .same })
        let changed = ExecutionDiffEngine.diff(old: "a\nb\nc", new: "a\nB\nc")
        #expect(!changed.identical)
        #expect(changed.sameCount == 2 && changed.oldOnlyCount == 1 && changed.newOnlyCount == 1)
        #expect(changed.lines.contains { $0.kind == .removed && $0.text == "b" })
        #expect(changed.lines.contains { $0.kind == .added && $0.text == "B" })
        let largeOld = (0..<700).map(String.init).joined(separator: "\n")
        let largeNew = largeOld.replacingOccurrences(of: "400", with: "changed")
        let large = ExecutionDiffEngine.diff(old: largeOld, new: largeNew)
        #expect(!large.identical && large.approximate)

        let response = ExecMultiBatchResult(results: [
            ExecMultiResult(host: "e", result: nil, error: "connection refused"),
            ExecMultiResult(host: "d", result: result("d", exit: 0, stdout: "other\n"), error: nil),
            ExecMultiResult(host: "c", result: result("c", exit: 3, stdout: "line\n"), error: nil),
            ExecMultiResult(host: "b", result: result("b", exit: 0, stdout: "line\n"), error: nil),
            ExecMultiResult(host: "a", result: result("a", exit: 0, stdout: "line\n"), error: nil),
        ], totalHosts: 5, successful: 2, failed: 3)
        let comparison = ExecutionCompare.compare(targets: ["a", "b", "c", "d", "e", "f"],
                                                  response: response, baseline: "a")
        let status = Dictionary(uniqueKeysWithValues: comparison.comparisons.map { ($0.host, $0.status) })
        #expect(status["a"] == .baseline)
        #expect(status["b"] == .identical)
        #expect(status["c"] == .exitCodeDiffers)
        #expect(status["d"] == .stdoutDiffers)
        #expect(status["e"] == .error)
        #expect(status["f"] == .missing)
        #expect(comparison.groups.first?.hosts == ["a", "b"])
        #expect(comparison.groups.contains { $0.isErrorGroup && $0.hosts == ["e"] })
        #expect(comparison.groups.contains { $0.isErrorGroup && $0.hosts == ["f"] })
        #expect(comparison.comparisons.first { $0.host == "c" }?.exitCodeDiffers == true)
        #expect(comparison.comparisons.first { $0.host == "d" }?.stdoutDiff?.identical == false)
        #expect(comparison.comparisons.first { $0.host == "e" }?.result == nil)

        let truncated = ExecMultiBatchResult(results: [
            ExecMultiResult(host: "x", result: result("x", exit: 0, stdout: "same\n",
                                                      truncated: true, dropped: 12), error: nil),
            ExecMultiResult(host: "y", result: result("y", exit: 0, stdout: "same\n"), error: nil),
        ], totalHosts: 2, successful: 2, failed: 0)
        let cut = ExecutionCompare.compare(targets: ["x", "y"], response: truncated, baseline: "x")
        let y = try #require(cut.comparisons.first { $0.host == "y" })
        #expect(y.status == .sameButTruncated)
        #expect(y.status != .identical, "truncated output must not claim complete equality")
        #expect(cut.differing.contains { $0.host == "y" })
    }

    @Test("Ping runs manually, maps by host, filters anomalies and rechecks")
    func pingFlow() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b"), host("c")],
                                   groups: [], previewDebounce: .milliseconds(5))
        model.setMode(.ping)
        model.setPingSelection(["a", "b"])
        service.pingHandler = { request in
            try await Task.sleep(for: .milliseconds(20))
            return request.hosts.reversed().map { name in
                name == "b" ? PingResult(host: "b", reachable: false, latencyMs: nil,
                                         error: "connection refused")
                    : PingResult(host: name, reachable: true, latencyMs: 12, error: nil)
            }
        }
        #expect(model.runPing() == true)
        #expect(model.runPing() == false, "double click must not ping twice")
        try await waitUntil("ping request sent") { service.pingRequests.count == 1 }
        #expect(service.pingRequests.count == 1)
        await model.waitForPingToFinish()
        #expect(service.pingRequests[0].hosts == ["a", "b"])
        #expect(service.pingTimeouts[0] > 8)
        #expect(model.pingResults["a"]?.reachable == true)
        #expect(model.pingResults["a"]?.latencyMs == 12)
        #expect(model.pingResults["b"]?.reachable == false)
        #expect(model.pingResults["b"]?.error == "connection refused")
        #expect(model.pingPhase == .pingFinished(reachable: 1, total: 2))
        #expect(model.visiblePingHosts == ["a", "b"])
        model.pingProblemsOnly = true
        #expect(model.visiblePingHosts == ["b"])
        model.recheckPing()
        await model.waitForPingToFinish()
        #expect(service.pingRequests.count == 2)
        #expect(service.pingRequests.last?.hosts == ["a", "b"])
        model.recheckPing(host: "a")
        await model.waitForPingToFinish()
        #expect(service.pingRequests.count == 3)
        #expect(service.pingRequests.last?.hosts == ["a"])

        model.setPingTimeoutText("0")
        #expect(model.runPing() == false)
        #expect(service.pingRequests.count == 3, "invalid timeout sends nothing")
        #expect(model.pingFormError != nil)
    }

    @Test("Host filter, selection and source validation")
    func hostFilterAndSelection() {
        let a = host("web-01", group: "prod", tags: ["web", "中文"])
        let b = host("db-01", group: "prod", tags: ["db"])
        let c = host("dev-01", group: "dev", tags: ["web"])
        let hosts = [a, b, c]
        let groups = [
            HostGroup(id: "prod", name: "生产", color: "#f00", sortOrder: 0),
            HostGroup(id: "dev", name: "开发", color: "#0f0", sortOrder: 1),
        ]
        #expect(ExecutionHostFilter.filter(hosts: hosts, groups: groups, query: "web 中文",
                                           group: nil, tag: nil).map(\.name) == ["web-01"])
        #expect(ExecutionHostFilter.filter(hosts: hosts, groups: groups, query: "",
                                           group: "prod", tag: nil).map(\.name) == ["web-01", "db-01"])
        #expect(ExecutionHostFilter.filter(hosts: hosts, groups: groups, query: "",
                                           group: nil, tag: "web").map(\.name) == ["web-01", "dev-01"])
        #expect(ExecutionHostFilter.filter(hosts: hosts, groups: groups, query: "开发",
                                           group: nil, tag: nil).map(\.name) == ["dev-01"])
        #expect(ExecutionHostFilter.sections(hosts: hosts, groups: groups, query: "",
                                             group: nil, tag: nil).map(\.title) == ["生产", "开发"])

        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: hosts, groups: groups,
                                   previewDebounce: .milliseconds(5))
        model.setMode(.batch)
        model.setGroupFilter("prod")
        model.selectFilteredBatchHosts()
        #expect(model.selectedBatchTargets == ["web-01", "db-01"])
        model.setGroupFilter(nil)
        model.setTagFilter("web")
        model.selectFilteredBatchHosts()
        #expect(model.selectedBatchTargets == ["web-01", "db-01", "dev-01"])
        model.sync(hosts: [a], groups: groups)
        #expect(model.selectedBatchTargets == ["web-01"])
        model.setSingleTarget(.host("web-01"))
        model.setSingleCommand("")
        #expect(model.singleValidationError != nil)
        model.setSingleCommand("echo ok")
        #expect(model.singleValidationError == nil)
        #expect(model.singleRun == nil)
    }

    @Test("Launch preselect keeps draft, switches target and never executes")
    func launchPreselectKeepsDraftAndNeverRuns() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("a"), host("b")],
                                   groups: [], previewDebounce: .milliseconds(10))
        model.setSingleCommand("用户草稿")
        // A target-only prefill has no command to lose, so it applies at once.
        model.launchPreselect(host: "b", command: nil)
        #expect(model.mode == .single)
        #expect(model.singleTarget == .host("b"))
        #expect(model.singleCommand == "用户草稿")
        #expect(model.singleRun == nil)
        // A command that would replace the unsent draft is parked for an answer.
        // Applying it without one is the defect the P2 acceptance recorded: the
        // draft disappeared with no way to get it back.
        model.launchPreselect(host: nil, command: "  终端选中文本  ")
        #expect(model.singleTarget == .host("b"))
        #expect(model.singleCommand == "用户草稿", "未确认前不得覆盖草稿")
        let parked = try #require(model.pendingPrefill)
        #expect(parked.needsConfirmation)
        #expect(parked.command == "  终端选中文本  ", "预填文本按原样保留，不做裁剪")
        model.applyPrefill(parked)
        #expect(model.singleCommand == "  终端选中文本  ")
        #expect(model.singleTarget == .host("b"), "仅预填命令时不得改变目标")
        #expect(model.singleRun == nil)
        try await Task.sleep(for: .milliseconds(40))
        #expect(service.singleRequests.isEmpty && service.batchRequests.isEmpty,
                "prefilling must never execute the command")
    }

    @Test("Copy text preserves nullable exit and truncated metadata")
    func copyText() {
        let result = ExecResult(host: "a", command: "echo hi", exitCode: nil,
                                stdout: "out", stderr: "err", durationMs: 12,
                                riskLevel: "low", truncated: true, droppedBytes: 99)
        let text = ExecutionModel.copyText(for: result)
        #expect(text.contains("exit_code: null"))
        #expect(text.contains("truncated: true (dropped 99 bytes)"))
        #expect(text.contains("--- stdout ---\nout"))
        #expect(text.contains("--- stderr ---\nerr"))
        let failedRow = BatchResultRow(host: "b", result: nil, error: "connection refused",
                                       missing: false)
        #expect(ExecutionModel.copyText(for: failedRow).contains("error: connection refused"))
    }
}

@MainActor
struct M12PingTests {
    @Test func frozenRouteRejectsChangedJumpProxyAndRecreatedAlias() throws {
        let workspace = Workspace()
        var endpoint = host("target")
        endpoint.jumpHost = "jump"
        let jump = host("jump")
        endpoint.proxyId = "proxy"
        let proxy = HostProxy(id: "proxy", name: "proxy", protocolName: "socks5",
                              host: "127.0.0.1", port: 1080)
        workspace.seedForTest(hosts: [endpoint, jump], proxies: [proxy])
        let route = try #require(workspace.sharedHostRoute(endpoint.name))
        var inspection = PingInspection(workspace: workspace, routes: [endpoint.name: route], routesBound: true)
        #expect(inspection.hasCurrentRoute(endpoint.name, in: workspace))

        var changed = jump
        changed.port = 2201
        workspace.hosts = [endpoint, changed]
        #expect(!inspection.hasCurrentRoute(endpoint.name, in: workspace))
        #expect(!workspace.navigateToInspectedHost(endpoint.name, openTerminal: false, expectedRoute: route))
        #expect(workspace.hostReveal == nil)
        #expect(workspace.tabs.sessions.isEmpty)

        var movedProxy = proxy
        movedProxy.port = 1081
        workspace.seedForTest(hosts: [endpoint, jump], proxies: [movedProxy])
        #expect(!inspection.hasCurrentRoute(endpoint.name, in: workspace))
        workspace.seedForTest(hosts: [endpoint, jump], proxies: [proxy])
        #expect(inspection.hasCurrentRoute(endpoint.name, in: workspace))
        workspace.hosts.removeAll { $0.name == endpoint.name }
        inspection.invalidateChangedRoutes(in: workspace)
        workspace.hosts.append(endpoint)
        #expect(!inspection.hasCurrentRoute(endpoint.name, in: workspace))
    }

    @Test func staleRowAndLateReplyCannotReplaceTheCurrentRequest() async throws {
        let service = MockExecutionService()
        let model = ExecutionModel(service: service, hosts: [host("target"), host("other")])
        let pending = AsyncStream.makeStream(of: [PingResult].self)
        var oldRequestReturned = false
        service.pingHandler = { request in
            if request.hosts == ["target"] {
                // Deliberately let a cancelled request send a late reply.
                let reply = await Task.detached {
                    var replies = pending.stream.makeAsyncIterator()
                    return await replies.next() ?? []
                }.value
                oldRequestReturned = true
                return reply
            }
            return [PingResult(host: "other", reachable: false, latencyMs: nil, error: "fixture refused"),
                    PingResult(host: "unexpected", reachable: true, latencyMs: 1, error: nil)]
        }
        #expect(model.runPing(hosts: ["target"]))
        let old = try #require(model.pingRunID)
        try await waitUntil("old ping request reached the service") { service.pingRequests.count == 1 }
        model.windowDidClose()
        #expect(model.runPing(hosts: ["other"]))
        model.recheckPing(host: "target", runID: old)
        await model.waitForPingToFinish()
        pending.continuation.yield([PingResult(host: "target", reachable: true, latencyMs: 1, error: nil)])
        pending.continuation.finish()
        try await waitUntil("old ping request returned") { oldRequestReturned }
        model.recheckPing(host: "other", runID: old)
        #expect(!model.pingBusy)
        #expect(service.pingRequests.count == 2)
        #expect(model.pingResults["other"]?.error == "fixture refused")
        #expect(model.pingResults["target"] == nil)
        #expect(model.pingResults["unexpected"] == nil)
        #expect(model.pingPhase == .pingFinished(reachable: 0, total: 1))
    }
}
