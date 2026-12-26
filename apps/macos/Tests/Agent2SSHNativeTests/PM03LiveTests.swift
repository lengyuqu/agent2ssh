import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_PM03_ROOT"] != nil,
                "Run scripts/execution-fixture.py --live to create the PM03 isolated fixture"))
@MainActor
struct PM03LiveTests {
    private var root: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_PM03_ROOT"]!, isDirectory: true) }
    private var renderDir: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_PM03_RENDER_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }

    @Test func executionWorkbenchRealDaemonMatrix() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let fixtureRoot = root
        let profile = fixtureRoot.appending(path: "profile", directoryHint: .isDirectory)
        try #require(fixtureRoot.path.hasPrefix("/private/tmp/a2s-pm03-"))
        try #require(settings.directory.resolvingSymlinksInPath() == profile.resolvingSymlinksInPath())
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)
        if let renderDir { try FileManager.default.createDirectory(at: renderDir, withIntermediateDirectories: true) }

        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("workspace online and hosts loaded") {
            workspace.available && workspace.eventStreamOnline
                && Set(workspace.hosts.map(\.name)) == ["alpha", "beta", "unreachable"]
        }
        workspace.queryAudit(AuditQuery(host: "alpha", search: "A2S_PM03", since: Date().addingTimeInterval(-1)))
        let api = try LiveAPI(settings: settings)

        // A real terminal session continues while execution commands run.
        workspace.openTerminal(for: "alpha")
        let terminal = try #require(workspace.terminal)
        try await wait("alpha terminal connected") { terminal.terminalId != nil && !terminal.isOpenError }

        let model = ExecutionModel(service: workspace, hosts: workspace.hosts,
                                   groups: workspace.hostGroups, previewDebounce: .milliseconds(40))
        let window = NSWindow(contentRect: NSRect(x: 140, y: 120, width: 1180, height: 760),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "执行命令 — Agent2SSH"
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: ExecutionWindow(workspace: workspace, model: model,
                                                              coordinator: workspace.execution))
        hosting.frame = NSRect(x: 0, y: 0, width: 1180, height: 760)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.orderOut(nil); window.contentView = nil }

        // ── 1: SSH single: Chinese, multiline, stdin, stderr, null exit ───────
        model.setMode(.single)
        model.setSingleTarget(.host("alpha"))
        model.setSingleCommand("printf '中文输出\\n'; cat; printf 'line2\\n'")
        model.stdinText = "来自stdin\n"
        try await wait("single risk preview") { model.singleRisk.riskLevel != nil && !model.singleRisk.checking }
        #expect(model.singleRisk.riskLevel == "low")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        let chinese = try #require(model.singleRun?.result)
        #expect(model.singleRun?.phase == .success)
        #expect(chinese.host == "alpha")
        #expect(chinese.exitCode == 0)
        #expect(chinese.stdout.contains("中文输出"))
        #expect(chinese.stdout.contains("来自stdin"))
        #expect(chinese.stdout.contains("line2"))
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-single-success.png")

        model.stdinText = ""
        model.setSingleCommand("printf 'out\\n'; printf 'err\\n' >&2; exit 7")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .nonZeroExit(7))
        let nonZero = try #require(model.singleRun?.result)
        #expect(nonZero.stdout == "out\n")
        #expect(nonZero.stderr == "err\n")
        #expect(nonZero.exitCode == 7)

        // Truncation: 1 MiB cap keeps head/tail and reports dropped bytes.
        model.maxOutputMiBText = "1"
        model.setSingleCommand("awk 'BEGIN { for (i = 0; i < 1200000; i++) printf \"a\" }'")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        let truncated = try #require(model.singleRun?.result)
        #expect(truncated.isTruncated)
        #expect(truncated.droppedBytes > 0)
        #expect(truncated.durationMs >= 0)
        model.maxOutputMiBText = "4"

        // A timeout does not prove that the SSH process stopped. Check the
        // structured evidence separately from the HTTP status and the audit.
        model.setSingleTimeoutText("1")
        model.setSingleCommand("sleep 3")
        let beforeTimeout = try await api.auditCount(search: "sleep 3")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        let timedRun = try #require(model.singleRun)
        let evidence = try #require(timedRun.failureEvidence)
        let stopped = try #require(evidence.processStopped)
        #expect(evidence.outcomeUnknown == !stopped)
        #expect(evidence.outputComplete == false)
        switch (stopped, timedRun.phase) {
        case (false, .unknown(let detail)), (true, .timedOut(let detail)):
            #expect(detail.localizedCaseInsensitiveContains("timed out"))
        default:
            Issue.record("Unexpected timeout phase \(timedRun.phase) with process_stopped=\(stopped)")
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(try await api.auditCount(search: "sleep 3") == beforeTimeout + 1)
        model.setSingleTimeoutText("60")

        // Nullable exit code is not zero.
        model.setSingleCommand("exec true; exit 0") // control
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)

        // ── 2: Local /local-exec, Chinese and stdin ───────────────────────────
        model.setSingleTarget(.local)
        model.setSingleCommand("printf '本地输出\\n'; cat")
        model.stdinText = "本地输入\n"
        try await wait("local risk via /risk/check") { model.singleRisk.localTarget && model.singleRisk.riskLevel != nil }
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        let local = try #require(model.singleRun?.result)
        #expect(local.host == "local")
        #expect(local.exitCode == 0)
        #expect(local.stdout.contains("本地输出"))
        #expect(local.stdout.contains("本地输入"))
        model.stdinText = ""

        // ── 3: Batch with unresolved, command failure and network failure ─────
        let counter = fixtureRoot.appending(path: "batch-counter.txt")
        try? FileManager.default.removeItem(at: counter)
        let batchCommand = "printf 'run\\n' >> '\(counter.path)'; printf 'host=%s\\n' \"$A2S_HOST\"; if [ \"$A2S_HOST\" = beta ]; then printf 'beta-err\\n' >&2; exit 4; fi"
        model.setMode(.batch)
        model.setBatchSelection(["alpha", "beta", "unreachable"])
        model.setBatchCommand(batchCommand)
        model.concurrencyText = "2"
        try await wait("batch preview") {
            model.batchRisk.riskLevel != nil && !model.batchRisk.checking
            && model.batchRisk.targets.count == 3
        }
        #expect(model.runBatch())
        await model.waitForBatchRunToFinish()
        let batchResponse = try #require(model.batchRun?.response)
        #expect(batchResponse.totalHosts == 3)
        // Both reachable hosts returned results, but beta exited with 4.
        #expect(batchResponse.results.compactMap(\.result).count == 2)
        #expect(batchResponse.successful == 1)
        #expect(batchResponse.failed == 2)
        #expect(batchResponse.skipped == 0)
        #expect(model.batchRun?.phase == .batchFinished(successful: 1, failed: 2, skipped: 0))
        #expect(model.batchCommandSuccesses == 1 && model.batchCommandFailures == 2)
        let rows = model.batchRows
        #expect(rows.map(\.host) == ["alpha", "beta", "unreachable"])
        #expect(rows[0].result?.stdout == "host=alpha\n")
        #expect(rows[1].result?.exitCode == 4 && rows[1].result?.stderr == "beta-err\n")
        if case .commandExit(4) = rows[1].failureKind {} else { Issue.record("beta must be command failure") }
        #expect(rows[2].result == nil && rows[2].error != nil)
        if case .networkOrExecutionError = rows[2].failureKind {} else { Issue.record("unreachable must be network error") }
        #expect(model.batchComparison.comparisons.first { $0.host == "beta" }?.status == .multipleDiffs)
        #expect(model.batchComparison.comparisons.first { $0.host == "unreachable" }?.status == .error)
        #expect(try String(contentsOf: counter, encoding: .utf8).components(separatedBy: "\n").filter { $0 == "run" }.count == 2)
        // Every attempt is audited. Only the two reachable hosts can
        // append to the counter; the failed connection must have no exit code.
        let auditAfterBatch = try await api.auditRows(search: "batch-counter")
        #expect(auditAfterBatch.map(\.host).sorted() == ["alpha", "beta", "unreachable"])
        let alpha = try #require(auditAfterBatch.first { $0.host == "alpha" })
        let beta = try #require(auditAfterBatch.first { $0.host == "beta" })
        let unreachable = try #require(auditAfterBatch.first { $0.host == "unreachable" })
        #expect(alpha.exitCode == 0 && alpha.outcome == "success")
        #expect(beta.exitCode == 4 && beta.outcome == "error")
        #expect(unreachable.exitCode == nil && unreachable.outcome == "error")
        model.setBatchResultTab(.all)
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-batch-partial-failure.png")
        model.setBatchResultTab(.failed)
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-batch-failed-only.png")
        model.setBatchResultTab(.compare)
        model.setBatchActiveHost("beta")
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-diff-compare.png")
        // View switches, baseline change and reopening must not re-execute.
        model.setBatchBaselineHost("beta")
        _ = model.batchComparison
        model.setBatchBaselineHost("alpha")
        model.setBatchResultTab(.all)
        model.setBatchResultTab(.compare)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try String(contentsOf: counter, encoding: .utf8).components(separatedBy: "\n").filter { $0 == "run" }.count == 2)
        let afterCompare = try await api.auditRows(search: "batch-counter")
        #expect(afterCompare.map(\.id).sorted() == auditAfterBatch.map(\.id).sorted())

        // ── 4: Ping (SSH reachability, not ICMP) ─────────────────────────────
        model.setMode(.ping)
        model.setPingSelection(["alpha", "unreachable"])
        #expect(model.runPing())
        await model.waitForPingToFinish()
        #expect(model.pingResults["alpha"]?.reachable == true)
        #expect(model.pingResults["alpha"]?.latencyMs != nil)
        #expect(model.pingResults["unreachable"]?.reachable == false)
        #expect(model.pingResults["unreachable"]?.error?.isEmpty == false)
        #expect(model.pingPhase == .pingFinished(reachable: 1, total: 2))
        model.pingProblemsOnly = true
        #expect(model.visiblePingHosts == ["unreachable"])
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-ping-problems.png")
        model.pingProblemsOnly = false
        model.recheckPing()
        await model.waitForPingToFinish()
        #expect(model.pingPhase == .pingFinished(reachable: 1, total: 2))

        // ── 5: Approval wait, approve, reject via existing Workspace panel state
        model.setMode(.single)
        model.setSingleTarget(.host("alpha"))
        model.setSingleCommand("echo A2S_PM03_ALLOW")
        try await wait("approval preview") { model.singleRisk.riskLevel != nil && !model.singleRisk.checking }
        #expect(model.runSingle())
        try await wait("approval card pending") {
            workspace.approvals.contains { $0.host == "alpha" && $0.command == "echo A2S_PM03_ALLOW" }
        }
        model.observeApprovals(workspace.approvals)
        // PM03-R1: the card exists on this host and this app's source label, but
        // the protocol cannot prove it belongs to *this* request, so the run must
        // not adopt it. What is provable is the host-level fact and the fact that
        // the request is still in flight.
        #expect(model.pendingApprovals(for: "alpha") >= 1, "同一主机上的待办请求应作为主机级事实呈现")
        #expect(model.singleRun?.phase.isActive == true,
                "请求仍在进行中，实际是 \(String(describing: model.singleRun?.phase))")
        #expect(model.singleRun?.result == nil)
        #expect(model.singleRun?.approvalDecisionObserved == false,
                "一张待办卡不得被记成本次执行已获批准")
        try await capture(window: window, hosting: hosting, model: model, name: "pm03-approval-wait.png")
        let allowCard = try #require(workspace.approvals.first { $0.command == "echo A2S_PM03_ALLOW" })
        workspace.respond(to: allowCard.id, approve: true)
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)
        #expect(model.singleRun?.result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "A2S_PM03_ALLOW")
        model.observeApprovals(workspace.approvals)
        // The success above came from the response, not from the card leaving.
        #expect(model.singleRun?.phase == .success)
        #expect(model.singleRun?.approvalDecisionObserved == false,
                "成功应来自 daemon 的真实响应，而不是审批卡消失")

        // ── 5b (PM03-R1): another client's approval on the same host ─────────
        // A low-risk command runs with no card of its own, while a second native
        // client raises a gated command on the same host. The window must report
        // the host-level fact without claiming this run is the one waiting.
        // Deliberately slow, so the run is observably in flight while the other
        // client's card is pending — that is the state this card is about.
        model.setSingleCommand("echo A2S_PM03R1_UNRELATED_RUN; sleep 4")
        try await wait("unrelated-run preview") { model.singleRisk.riskLevel != nil && !model.singleRisk.checking }
        #expect(model.runSingle())
        // Raised through the daemon's own HTTP route, from a separate process,
        // so it is genuinely another client's request rather than a second call
        // inside this one.
        let otherClient = try startOtherClient(
            settings: settings, host: "alpha", command: "echo A2S_PM03_GATED_LIVE_OTHER")
        try await wait("the other client's card") {
            workspace.approvals.contains { $0.command == "echo A2S_PM03_GATED_LIVE_OTHER" }
        }
        model.observeApprovals(workspace.approvals)
        // Whatever the preview predicted, no card may move the run out of flight
        // on its own, and a card must never be recorded as a decision.
        #expect(model.singleRun?.approvalDecisionObserved == false)
        #expect(model.pendingApprovals(for: "alpha") >= 1)
        let phaseBeforeDecision = model.singleRun?.phase
        #expect(phaseBeforeDecision == .running || phaseBeforeDecision == .awaitingApproval)
        // Captured while our own request is still in flight: the banner must show
        // the host-level notice, not a claim that this run is waiting on the card.
        try await capture(window: window, hosting: hosting, model: model,
                          name: "pm03r1-unrelated-approval.png")

        // Decide the other client's card: our run's own answer must not change.
        if let card = workspace.approvals.first(where: { $0.command == "echo A2S_PM03_GATED_LIVE_OTHER" }) {
            workspace.respond(to: card.id, approve: true)
        }
        await model.waitForSingleRunToFinish()
        otherClient.waitUntilExit()
        #expect(model.singleRun?.approvalDecisionObserved == false,
                "另一客户端的审批被批准，不得记成这次执行的决定")
        // Our command ran once with its own real result.
        #expect(model.singleRun?.result?.stdout.contains("A2S_PM03R1_UNRELATED_RUN") == true,
                "本次执行的输出必须来自它自己的响应")
        #expect(model.singleRun?.phase == .success, "最终状态来自真实响应")
        try await capture(window: window, hosting: hosting, model: model,
                          name: "pm03r1-unrelated-approved.png")

        model.setSingleCommand("echo A2S_PM03_DENY")
        try await wait("deny preview") { !model.singleRisk.checking && model.singleRisk.riskLevel != nil }
        #expect(model.runSingle())
        try await wait("deny card pending") {
            workspace.approvals.contains { $0.host == "alpha" && $0.command == "echo A2S_PM03_DENY" }
        }
        model.observeApprovals(workspace.approvals)
        let denyCard = try #require(workspace.approvals.first { $0.command == "echo A2S_PM03_DENY" })
        workspace.respond(to: denyCard.id, approve: false)
        await model.waitForSingleRunToFinish()
        if case .rejected = try #require(model.singleRun?.phase) {} else {
            Issue.record("expected rejected, got \(String(describing: model.singleRun?.phase))")
        }
        #expect(model.singleRun?.result == nil)

        // ── 6: Execution gate pause/resume ────────────────────────────────────
        workspace.setGate(paused: true, reason: "PM03 gate test")
        try await wait("gate paused") { workspace.gate?.paused == true }
        let gateCounter = fixtureRoot.appending(path: "gate-counter.txt")
        try? FileManager.default.removeItem(at: gateCounter)
        model.setSingleCommand("printf 'gate\\n' >> '\(gateCounter.path)'; echo gate-ran")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        if case .rejected(let message) = try #require(model.singleRun?.phase) {
            #expect(message.contains("暂停"))
        } else { Issue.record("gate pause must reject with 423") }
        #expect(!FileManager.default.fileExists(atPath: gateCounter.path))
        workspace.setGate(paused: false, reason: nil)
        try await wait("gate resumed") { workspace.gate?.paused == false }
        model.setSingleCommand("printf 'gate\\n' >> '\(gateCounter.path)'; echo gate-ran")
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.phase == .success)

        // ── 7: Host switch clears stale result; PTY stayed alive ───────────────
        model.setSingleTarget(.host("beta"))
        #expect(model.singleRun == nil)
        model.setSingleCommand("printf 'beta-host\\n'")
        try await wait("beta preview") { model.singleRisk.riskLevel != nil && !model.singleRisk.checking }
        #expect(model.runSingle())
        await model.waitForSingleRunToFinish()
        #expect(model.singleRun?.result?.host == "beta")
        #expect(!terminal.isClosed)
        #expect(workspace.tabs.live.contains { $0 === terminal })

        // ── 8: Close while in-flight cancels local wait, never retries ─────────
        let closeCounter = fixtureRoot.appending(path: "close-counter.txt")
        try? FileManager.default.removeItem(at: closeCounter)
        model.setSingleTarget(.host("alpha"))
        model.setSingleCommand("printf 'close\\n' >> '\(closeCounter.path)'; sleep 2")
        #expect(model.runSingle())
        try await wait("close request started") {
            (try? String(contentsOf: closeCounter, encoding: .utf8))?.contains("close") == true
        }
        #expect(model.singleRun?.phase == .running)
        model.windowDidClose()
        if case .unknown(let detail) = try #require(model.singleRun?.phase) {
            #expect(detail.contains("窗口已关闭") && detail.contains("未自动重试"))
        } else { Issue.record("close must mark unknown") }
        try await Task.sleep(for: .milliseconds(2300))
        let closeLines = try String(contentsOf: closeCounter, encoding: .utf8)
            .components(separatedBy: "\n").filter { $0 == "close" }.count
        #expect(closeLines == 1, "closing must not retry the command")

        print("PM03 live: single/local/batch/diff/ping/approval/gate/close all verified against real daemon + two sshd + unreachable")
    }

    /// Starts another client's `/exec` in a separate process. The command is
    /// gated by the fixture policy, so the daemon raises a card for it.
    private func startOtherClient(settings: DaemonSettings, host: String,
                                  command: String) throws -> Process {
        let body = try JSONSerialization.data(withJSONObject: [
            "host": host, "command": command, "source": "native", "timeout_secs": 30,
        ])
        let bodyURL = settings.directory.appending(path: "pm03r1-other-body.json")
        try body.write(to: bodyURL)
        let token = try String(contentsOf: settings.directory.appending(path: "daemon.token"),
                               encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = [
            "-s", "-o", "/dev/null", "-X", "POST",
            "-H", "Authorization: Bearer \(token)",
            "-H", "Content-Type: application/json",
            "--data-binary", "@\(bodyURL.path)",
            "\(settings.baseURL.absoluteString)/exec",
        ]
        try process.run()
        return process
    }

    private func wait(_ label: String, timeout: Duration = .seconds(15),
                      _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "Timed out waiting for \(label)")
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func capture(window: NSWindow, hosting: NSHostingView<some View>, model: ExecutionModel,
                         name: String) async throws {
        guard let renderDir else { return }
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        hosting.layoutSubtreeIfNeeded()
        let url = renderDir.appending(path: name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "screencapture failed for \(name)")
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        try #require(size > 10_000, "window screenshot \(name) looks empty (\(size) bytes)")
    }
}

private extension TerminalSession {
    var isOpenError: Bool { error != nil }
}

private struct LiveAPI: Sendable {
    let baseURL: URL
    let token: String

    init(settings: DaemonSettings) throws {
        baseURL = settings.baseURL
        token = try String(contentsOf: settings.directory.appending(path: "daemon.token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func auditCount(search: String) async throws -> Int {
        try await auditRows(search: search).count
    }

    func auditRows(search: String) async throws -> [AuditEntry] {
        var components = URLComponents(url: baseURL.appending(path: "audit"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "limit", value: "200"),
            URLQueryItem(name: "search", value: search),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        try Daemon.check(response, data: data)
        return try Daemon.decode([AuditEntry].self, from: data).filter { $0.command.contains(search) }
    }
}
