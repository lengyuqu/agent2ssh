import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM15 / PM17 against a real daemon, real loopback OpenSSH and the real Swift
/// client models, with every request routed through the fixture's recording
/// proxy so request counts, raw write bytes and controllable response delays
/// are measured rather than assumed.
///
/// Requires `AGENT2SSH_PM1517_ROOT` (set by `scripts/pm15-pm17-fixture.py --live`).
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_PM1517_ROOT"] != nil,
                "Run scripts/pm15-pm17-fixture.py --live to create the PM15/PM17 fixture"))
@MainActor
struct PM15PM17LiveTests {
    private struct LiveTimeout: Error, CustomStringConvertible {
        let label: String
        var description: String { "Timed out waiting for \(label)" }
    }

    private var root: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_PM1517_ROOT"]!,
            isDirectory: true)
    }
    private var settings: DaemonSettings { try! DaemonSettings() }
    private var token: String {
        ((try? String(contentsOf: settings.directory.appending(path: "daemon.token"),
                      encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var counterURL: URL { root.appending(path: "pm1517-counter.txt") }

    // MARK: - Harness

    private func waitFor(_ label: String, timeout: Duration = .seconds(20),
                         _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { throw LiveTimeout(label: label) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func withWorkspace(_ body: (Workspace) async throws -> Void) async throws {
        let env = ProcessInfo.processInfo.environment
        let fixtureRoot = root
        let profile = fixtureRoot.appending(path: "profile", directoryHint: .isDirectory)
        try #require(fixtureRoot.path.hasPrefix("/private/tmp/a2s-p2-"))
        try #require(settings.directory.resolvingSymlinksInPath().path
                     == profile.resolvingSymlinksInPath().path)
        try #require(settings.baseURL.host == "127.0.0.1" && settings.baseURL.port != 7722)
        _ = env
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        do {
            try await waitFor("workspace online", timeout: .seconds(30)) {
                workspace.available && workspace.eventStreamOnline
                    && Set(workspace.hosts.map(\.name)).isSuperset(of: ["a", "b"])
            }
            try await body(workspace)
        } catch {
            workspace.stop()
            throw error
        }
        workspace.stop()
        // Give the daemon's registry a moment to observe the closed sockets
        // before the next serialized scenario opens its terminals.
        try? await Task.sleep(for: .milliseconds(250))
    }

    private func openTerminal(in workspace: Workspace, host: String) async throws -> TerminalSession {
        let before = workspace.tabs.sessions.count
        workspace.openTerminal(for: host, newTab: true)
        try await waitFor("terminal \(host) attached", timeout: .seconds(30)) {
            workspace.tabs.sessions.count == before + 1
                && workspace.terminal?.terminalId != nil
                && workspace.terminal?.isClosed == false
        }
        return try #require(workspace.terminal)
    }

    private func resetCounter() {
        try? FileManager.default.removeItem(at: counterURL)
    }

    private func counterLines() -> [String] {
        guard let text = try? String(contentsOf: counterURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map {
            String($0).trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    private func command(marker: String) -> String {
        "printf '\(marker) %s\\n' \"$PS1\" >> '\(counterURL.path)'; printf 'RAN_%s\\n' \"$PS1\""
    }

    private func cleanProxyFlags() {
        for name in ["proxy-hold-next-preview", "proxy-preview-held", "proxy-preview-released",
                     "proxy-release-preview", "proxy-drop-next-run-reply",
                     "proxy-run-reply-dropped", "proxy-drop-next-read-reply",
                     "proxy-read-reply-dropped"] {
            try? FileManager.default.removeItem(at: root.appending(path: name))
        }
    }

    private func touch(_ name: String) throws {
        try Data("1\n".utf8).write(to: root.appending(path: name))
    }

    private func waitForFlag(_ name: String, timeout: Duration = .seconds(20)) async throws {
        let url = root.appending(path: name)
        try await waitFor("proxy flag \(name)", timeout: timeout) {
            FileManager.default.fileExists(atPath: url.path)
        }
    }

    private func proxyEntries() -> [[String: Any]] {
        let url = root.appending(path: "proxy-requests.jsonl")
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    private func proxyCount(method: String, path: String) -> Int {
        proxyEntries().filter {
            ($0["method"] as? String) == method && ($0["path"] as? String) == path
        }.count
    }

    private func proxyWriteBodies(sessionId: String) -> [String] {
        proxyEntries().filter {
            ($0["method"] as? String) == "POST"
                && ($0["path"] as? String) == "/sessions/\(sessionId)/write"
        }.compactMap { $0["body"] as? String }
    }

    private func httpJSON(_ method: String, _ path: String,
                          body: [String: Any]? = nil) async throws -> (Int, Any) {
        var request = URLRequest(url: URL(string: settings.baseURL.absoluteString + path)!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let object: Any = data.isEmpty ? NSNull()
            : (try? JSONSerialization.jsonObject(with: data)) ?? NSNull()
        return (status, object)
    }

    private func auditRows(containing needle: String) async throws -> Int {
        let escaped = needle.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? needle
        let (status, object) = try await httpJSON("GET", "/audit?limit=100&search=\(escaped)")
        #expect(status == 200)
        let rows: [[String: Any]]
        if let array = object as? [[String: Any]] { rows = array }
        else if let dict = object as? [String: Any],
                let entries = dict["entries"] as? [[String: Any]] { rows = entries }
        else { rows = [] }
        return rows.filter { row in
            guard let data = try? JSONSerialization.data(withJSONObject: row),
                  let text = String(data: data, encoding: .utf8) else { return false }
            return text.contains(needle)
        }.count
    }

    private func pendingCards(_ workspace: Workspace, matching text: String) -> [Approval] {
        workspace.approvals.filter { $0.status == "pending" && $0.command.contains(text) }
    }

    /// Decide every approval card this broadcast raises until it settles.
    private func decideApprovals(_ workspace: Workspace, matching text: String,
                                 approve: Bool) async throws -> [String] {
        var decided: [String] = []
        let deadline = ContinuousClock.now + .seconds(25)
        while workspace.broadcast.phase != .finished && ContinuousClock.now < deadline {
            let fresh = pendingCards(workspace, matching: text)
                .filter { !decided.contains($0.id) }
            if fresh.isEmpty {
                try await Task.sleep(for: .milliseconds(30))
                continue
            }
            for card in fresh {
                decided.append(card.id)
                workspace.respond(to: card.id, approve: approve)
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        try await waitFor("broadcast settled after approval decision", timeout: .seconds(20)) {
            workspace.broadcast.phase == .finished
        }
        return decided
    }

    private func lastRunBroadcastBody() -> [String: Any]? {
        guard let last = proxyEntries().last(where: {
            ($0["method"] as? String) == "POST" && ($0["path"] as? String) == "/terminal/broadcast"
        }), let body = last["body"] as? String,
              let data = body.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }

    private func waitForVisible(_ session: TerminalSession, contains token: String,
                                timeout: Duration = .seconds(6)) async throws {
        try await waitFor("terminal shows \(token)", timeout: timeout) {
            session.view.visibleText().contains(token)
        }
    }

    // MARK: - PM17-R1: delayed preview race

    @Test func previewEditedWhileInFlightSendsNothingUntilFreshPreviewIsConfirmed() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let first = try await openTerminal(in: workspace, host: "a")
            let second = try await openTerminal(in: workspace, host: "a")
            workspace.openBroadcast()
            let model = workspace.broadcast
            #expect(model.candidates.count == 2)

            model.command = "echo P2_'RACE_FIRST'"
            try touch("proxy-hold-next-preview")
            let previewRun = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            let pending = Task { await model.previewNow() }
            try await waitForFlag("proxy-preview-held")
            #expect(model.phase == .previewing, "首预览响应应被代理按需暂留")

            // Change the command while FIRST's reply is held.
            model.command = "echo P2_'RACE_SECOND'"
            #expect(model.phase == .selecting)
            #expect(!model.canSubmit)
            try touch("proxy-release-preview")
            try await waitForFlag("proxy-preview-released")
            await pending.value

            #expect(model.preview == nil)
            #expect(!model.canSubmit, "旧响应返回后不得让新命令变为可提交")
            #expect(await model.submit() == nil)

            // Zero formal broadcast POSTs and zero terminal input so far.
            try await Task.sleep(for: .milliseconds(100))
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == previewRun)
            #expect(counterLines().isEmpty)
            for session in [first, second] {
                let screen = session.view.visibleText()
                #expect(!screen.contains("P2_RACE_FIRST"))
                #expect(!screen.contains("P2_RACE_SECOND"))
                #expect(!screen.contains("P2_'RACE_"))
            }

            // Re-preview SECOND and confirm through the production entry.
            resetCounter()
            model.command = command(marker: "P2_RACE_SECOND")
            await model.previewNow()
            #expect(model.phase == .previewed)
            #expect(model.canSubmit)
            let snapshot = try #require(model.confirmableSnapshot)
            #expect(snapshot.command == command(marker: "P2_RACE_SECOND"))
            #expect(snapshot.targets.count == 2)
            #expect(workspace.confirmBroadcast(expectedGeneration: snapshot.generation))
            #expect(!workspace.broadcastPresented, "确认后 Sheet 退出，主窗口与审批侧栏保持可用")
            #expect(model.phase == .submitting)
            try await waitFor("race broadcast result", timeout: .seconds(15)) {
                model.phase == .finished
            }
            let result = try #require(model.result)
            #expect(result.targets.count == 2)
            #expect(result.targets.allSatisfy { $0.sent == true })
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == previewRun + 1)
            try await waitFor("both terminals ran SECOND", timeout: .seconds(8)) {
                first.view.visibleText().contains("RAN_a>")
                    && second.view.visibleText().contains("RAN_a>")
                    && counterLines().count >= 2
            }
            try await Task.sleep(for: .milliseconds(150))
            let lines = counterLines()
            #expect(lines.filter { $0 == "P2_RACE_SECOND a>" }.count == 2)
            #expect(lines.count == 2, "两个目标各恰好执行一次，实际 \(lines)")
        }
    }

    // MARK: - PM17-R2 and real target matrix

    @Test func selectedTargetsRunOnceEachAndUnselectedPaneReceivesNothing() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let a1 = try await openTerminal(in: workspace, host: "a")
            let a2 = try await openTerminal(in: workspace, host: "a")
            let b = try await openTerminal(in: workspace, host: "b")
            let a1ID = try #require(a1.terminalId)
            let a2ID = try #require(a2.terminalId)
            let bID = try #require(b.terminalId)

            // Preview + cancel: all three terminals receive zero input.
            workspace.openBroadcast()
            let model = workspace.broadcast
            #expect(model.candidates.count == 3)
            model.selected = [a1ID, bID]
            #expect(model.selected == [a1ID, bID])
            let cancelToken = "P2_CANCEL_\(UUID().uuidString.prefix(6))"
            model.command = "echo \(cancelToken)"
            let runBaseline = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            let previewBaseline = try await proxyCount(method: "POST", path: "/terminal/broadcast/preview")
            await model.previewNow()
            #expect(model.phase == .previewed)
            #expect(model.canSubmit)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast/preview") == previewBaseline + 1)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline)
            for session in [a1, a2, b] {
                #expect(!session.view.visibleText().contains(cancelToken))
            }
            #expect(counterLines().isEmpty)
            workspace.closeBroadcast()
            #expect(!workspace.broadcastPresented)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline)
            #expect(counterLines().isEmpty)

            // Formal broadcast to A1 and B only; A2 is same host, unselected.
            workspace.openBroadcast()
            let fresh = workspace.broadcast
            #expect(fresh.candidates.count == 3)
            fresh.selected = [a1ID, bID]
            let marker = "A2S_PM17_EXEC"
            fresh.command = command(marker: marker)
            await fresh.previewNow()
            #expect(fresh.phase == .previewed)
            #expect(fresh.canSubmit)
            let previewID = try #require(fresh.preview?.broadcastId)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline)
            for session in [a1, a2, b] {
                #expect(!session.view.visibleText().contains("RAN_a>"))
                #expect(!session.view.visibleText().contains("RAN_b>"))
            }
            #expect(counterLines().isEmpty)

            let snapshot = try #require(fresh.confirmableSnapshot)
            #expect(workspace.confirmBroadcast(expectedGeneration: snapshot.generation))
            try await waitFor("matrix broadcast result", timeout: .seconds(15)) {
                fresh.phase == .finished
            }
            let result = try #require(fresh.result)
            #expect(result.broadcastId != previewID, "预览与正式广播 ID 必须不同")
            #expect(result.targets.count == 2)
            let sentByID = Dictionary(uniqueKeysWithValues: result.targets.map {
                ($0.terminalId, $0.sent == true)
            })
            #expect(sentByID == [a1ID: true, bID: true])
            #expect(fresh.summary.contains("全部已入队 2/2"))
            #expect(fresh.summary.contains("不代表远端已执行"))
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline + 1)

            // Verify the formal request body carries the frozen command and both
            // targets with force=false and all_or_nothing=true.
            let body = try #require(lastRunBroadcastBody())
            #expect(body["command"] as? String == command(marker: marker))
            #expect(body["force"] as? Bool == false)
            #expect(body["all_or_nothing"] as? Bool == true)
            let targets = try #require(body["targets"] as? [[String: Any]])
            #expect(Set(targets.compactMap { $0["terminal_id"] as? String }) == [a1ID, bID])

            try await waitFor("A1 and B executed", timeout: .seconds(8)) {
                a1.view.visibleText().contains("RAN_a>")
                    && b.view.visibleText().contains("RAN_b>")
                    && counterLines().count >= 2
            }
            try await Task.sleep(for: .milliseconds(200))
            let lines = counterLines()
            #expect(lines.filter { $0 == "A2S_PM17_EXEC a>" }.count == 1, "A1=1, A2=0 实际 \(lines)")
            #expect(lines.filter { $0 == "A2S_PM17_EXEC b>" }.count == 1, "B=1 实际 \(lines)")
            #expect(lines.count == 2)
            #expect(a2.view.visibleText().contains("RAN_a>") == false, "未选中的 A2 不得收到输入")
            #expect(a2.view.visibleText().contains("A2S_PM17_EXEC") == false)

            // Audit is tied to the formal broadcast id, never the preview id.
            let formalRows = try await auditRows(containing: result.broadcastId)
            #expect(formalRows == 2, "正式广播 ID 对应两条审计")
            let previewRows = try await auditRows(containing: previewID)
            #expect(previewRows == 0, "预览 ID 不应出现在审计执行记录中")
        }
    }

    @Test func closingOrOpeningPanesInvalidatesTheFrozenPreview() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let first = try await openTerminal(in: workspace, host: "a")
            let second = try await openTerminal(in: workspace, host: "a")
            workspace.openBroadcast()
            let model = workspace.broadcast
            model.command = "echo P2_'TARGET_LIVE'"
            await model.previewNow()
            #expect(model.canSubmit)
            #expect(model.candidates.count == 2)

            let runBaseline = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            workspace.removeTerminal(second)
            try await waitFor("live candidates shrink", timeout: .seconds(5)) {
                workspace.broadcastCandidates().count == 1
            }
            #expect(model.candidates.count == 1, "面板必须改用实时连接集合")
            #expect(model.preview == nil)
            #expect(!model.canSubmit)
            #expect(await model.submit() == nil)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline)
            #expect(counterLines().isEmpty)
            #expect(!first.view.visibleText().contains("P2_TARGET_LIVE"))

            // Reopen the sheet and add a new pane on the same host: the new
            // terminal must not be auto-added to a previously confirmed set,
            // and the live-universe change invalidates the old preview.
            workspace.closeBroadcast()
            workspace.openBroadcast()
            let fresh = workspace.broadcast
            fresh.selected = [try #require(first.terminalId)]
            let third = try await openTerminal(in: workspace, host: "a")
            #expect(third.terminalId != second.terminalId, "同名重连/新开是新的 terminal_id")
            model.syncLive(candidates: workspace.broadcastCandidates(),
                           revision: workspace.hostRevision)
            #expect(fresh.candidates.count == 2)
            #expect(fresh.selected == [try #require(first.terminalId)],
                    "新开的终端不得自动加入已确认目标")
            #expect(!fresh.canSubmit)
            #expect(await fresh.submit() == nil)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline)
        }
    }

    @Test func approvalWaitLongerThanEightSecondsCanBeApprovedFromTheReachableSidebar() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let first = try await openTerminal(in: workspace, host: "a")
            let second = try await openTerminal(in: workspace, host: "a")
            workspace.openBroadcast()
            let model = workspace.broadcast
            let text = "A2S_PM17_APPROVE"
            model.command = command(marker: text)
            await model.previewNow()
            #expect(model.phase == .previewed)
            #expect(model.previewStatusText?.contains("尚未批准") == true)
            #expect(model.canSubmit)

            let snapshot = try #require(model.confirmableSnapshot)
            let start = ContinuousClock.now
            let runBaseline = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            #expect(workspace.confirmBroadcast(expectedGeneration: snapshot.generation))
            #expect(!workspace.broadcastPresented)
            #expect(model.phase == .submitting)

            try await waitFor("approval card pending", timeout: .seconds(10)) {
                !pendingCards(workspace, matching: text).isEmpty
            }
            // Hold the decision for more than the generic 8-second timeout.
            while ContinuousClock.now - start < .seconds(9) {
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(model.phase == .submitting, "等待审批超过 8 秒不得被默认超时截断")
            #expect(model.result == nil)
            #expect(model.submitError == nil)
            #expect(!pendingCards(workspace, matching: text).isEmpty)

            // Re-opening and closing the sheet while waiting must keep the
            // task and not send a new request.
            workspace.openBroadcast()
            #expect(model.phase == .submitting)
            #expect(model.hasRunState)
            workspace.closeBroadcast()
            #expect(model.phase == .submitting)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline + 1)

            let decided = try await decideApprovals(workspace, matching: text, approve: true)
            #expect(!decided.isEmpty)
            let result = try #require(model.result)
            #expect(result.targets.allSatisfy { $0.sent == true })
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBaseline + 1)
            try await waitFor("approved command executed on both", timeout: .seconds(8)) {
                first.view.visibleText().contains("RAN_a>")
                    && second.view.visibleText().contains("RAN_a>")
                    && counterLines().count >= 2
            }
            #expect(counterLines().filter { $0 == "\(text) a>" }.count == 2)
            #expect(try await auditRows(containing: result.broadcastId) == 2)
        }
    }

    @Test func rejectedApprovalTimeoutAndGatePauseEnqueueNothing() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            // Reject
            resetCounter()
            let r1 = try await openTerminal(in: workspace, host: "a")
            let r2 = try await openTerminal(in: workspace, host: "b")
            workspace.openBroadcast()
            let rejectModel = workspace.broadcast
            let rejectText = "A2S_PM17_REJECT"
            rejectModel.command = command(marker: rejectText)
            await rejectModel.previewNow()
            #expect(rejectModel.canSubmit)
            let rejectSnap = try #require(rejectModel.confirmableSnapshot)
            let rejectBase = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            #expect(workspace.confirmBroadcast(expectedGeneration: rejectSnap.generation))
            try await waitFor("reject card pending", timeout: .seconds(10)) {
                !pendingCards(workspace, matching: rejectText).isEmpty
            }
            _ = try await decideApprovals(workspace, matching: rejectText, approve: false)
            let rejected = try #require(rejectModel.result)
            #expect(rejected.targets.allSatisfy {
                $0.authorized == false && $0.sent == false && ($0.error ?? "").contains("rejected")
            })
            #expect(rejectModel.summary.contains("未入队任何终端"))
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == rejectBase + 1)
            #expect(counterLines().isEmpty)
            #expect(!r1.view.visibleText().contains("RAN_a>"))
            #expect(!r2.view.visibleText().contains("RAN_b>"))
            dismissBroadcastResult(workspace)

            // Timeout (policy TTL 2s, never approved, client must still read the
            // daemon's per-target timeout verdict rather than cancel early).
            resetCounter()
            workspace.openBroadcast()
            let timeoutModel = workspace.broadcast
            let timeoutText = "A2S_PM17_TIMEOUT"
            timeoutModel.command = command(marker: timeoutText)
            await timeoutModel.previewNow()
            #expect(timeoutModel.canSubmit)
            let timeoutSnap = try #require(timeoutModel.confirmableSnapshot)
            let timeoutBase = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            #expect(workspace.confirmBroadcast(expectedGeneration: timeoutSnap.generation))
            try await waitFor("timeout broadcast settled", timeout: .seconds(15)) {
                timeoutModel.phase == .finished
            }
            let timedOut = try #require(timeoutModel.result)
            #expect(timedOut.targets.allSatisfy {
                $0.authorized == false && $0.sent == false
                    && ($0.error ?? "").contains("timed out")
            })
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == timeoutBase + 1)
            #expect(counterLines().isEmpty)
            dismissBroadcastResult(workspace)

            // Gate paused after preview: daemon returns per-target refusal in 200.
            resetCounter()
            workspace.openBroadcast()
            let gateModel = workspace.broadcast
            let gateText = "A2S_PM17_GATE"
            gateModel.command = command(marker: gateText)
            await gateModel.previewNow()
            #expect(gateModel.canSubmit)
            workspace.setGate(paused: true, reason: "PM17 gate test")
            try await waitFor("gate paused", timeout: .seconds(10)) { workspace.gate?.paused == true }
            let gateSnap = try #require(gateModel.confirmableSnapshot)
            let gateBase = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            #expect(workspace.confirmBroadcast(expectedGeneration: gateSnap.generation))
            try await waitFor("gated broadcast settled", timeout: .seconds(15)) {
                gateModel.phase == .finished
            }
            let gated = try #require(gateModel.result)
            #expect(gated.targets.allSatisfy {
                $0.authorized == false && $0.sent == false
                    && ($0.error ?? "").contains("execution gate paused")
            })
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == gateBase + 1)
            #expect(counterLines().isEmpty)
            workspace.setGate(paused: false, reason: nil)
            try await waitFor("gate resumed", timeout: .seconds(10)) { workspace.gate?.paused == false }
        }
    }

    @Test func targetDisconnectDuringApprovalProducesRealPartialDeliveryWithoutRetry() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let a1 = try await openTerminal(in: workspace, host: "a")
            let b = try await openTerminal(in: workspace, host: "b")
            workspace.openBroadcast()
            let model = workspace.broadcast
            let text = "A2S_PM17_APPROVE_PARTIAL"
            model.command = command(marker: text)
            await model.previewNow()
            #expect(model.canSubmit)
            let snap = try #require(model.confirmableSnapshot)
            let runBase = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            #expect(workspace.confirmBroadcast(expectedGeneration: snap.generation))
            try await waitFor("partial approval card pending", timeout: .seconds(10)) {
                !pendingCards(workspace, matching: text).isEmpty
            }
            // The second target disconnects while the run is waiting.
            workspace.removeTerminal(b)
            #expect(model.phase == .submitting, "目标失效不得取消已在途的授权请求")
            _ = try await decideApprovals(workspace, matching: text, approve: true)
            let result = try #require(model.result)
            #expect(result.targets.count == 2)
            let a1ID = try #require(a1.terminalId)
            #expect(result.targets.first { $0.terminalId == a1ID }?.sent == true)
            let failed = result.targets.first { $0.terminalId != a1ID }
            #expect(failed?.sent == false)
            #expect(failed?.error?.contains("disconnected") == true)
            #expect(model.summary.contains("部分投递"))
            #expect(model.summary.contains("已入队 1/2"))
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBase + 1)
            try await waitFor("A1 executed once", timeout: .seconds(8)) {
                a1.view.visibleText().contains("RAN_a>") && counterLines().count >= 1
            }
            try await Task.sleep(for: .milliseconds(150))
            #expect(counterLines().filter { $0 == "\(text) a>" }.count == 1)
            #expect(counterLines().count == 1)
            #expect(try await auditRows(containing: result.broadcastId) == 2)
            // No automatic retry after the partial result.
            #expect(await model.submit() == nil)
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBase + 1)
        }
    }

    @Test func droppedRunReplyIsUnknownExecutesOnceAndIsNeverRetried() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            resetCounter()
            let a1 = try await openTerminal(in: workspace, host: "a")
            let b = try await openTerminal(in: workspace, host: "b")
            workspace.openBroadcast()
            let model = workspace.broadcast
            let text = "A2S_PM17_UNKNOWN"
            model.command = command(marker: text)
            await model.previewNow()
            #expect(model.canSubmit)
            let snap = try #require(model.confirmableSnapshot)
            let runBase = try await proxyCount(method: "POST", path: "/terminal/broadcast")
            try touch("proxy-drop-next-run-reply")
            #expect(workspace.confirmBroadcast(expectedGeneration: snap.generation))
            try await waitFor("lost run reply surfaced", timeout: .seconds(15)) {
                model.phase == .finished
            }
            #expect(model.replyLost)
            #expect(model.result == nil)
            #expect(model.submitError?.contains("不会自动重发") == true)
            #expect(model.summary.contains("结果待确认"))
            try await waitForFlag("proxy-run-reply-dropped")
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBase + 1)
            // The daemon did execute it once even though the reply was lost.
            try await waitFor("unknown run executed once", timeout: .seconds(8)) {
                a1.view.visibleText().contains("RAN_a>")
                    && b.view.visibleText().contains("RAN_b>")
                    && counterLines().count >= 2
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(counterLines().count == 2)
            #expect(counterLines().filter { $0 == "\(text) a>" }.count == 1)
            #expect(counterLines().filter { $0 == "\(text) b>" }.count == 1)
            // Re-submitting the finished unknown state cannot resend.
            #expect(await model.submit() == nil)
            dismissBroadcastResult(workspace)
            try await Task.sleep(for: .milliseconds(200))
            #expect(try await proxyCount(method: "POST", path: "/terminal/broadcast") == runBase + 1)
        }
    }

    /// Dismiss a background result exactly as the UI does: open the sheet from
    /// the status banner, then press its close button to reset for a new run.
    private func dismissBroadcastResult(_ workspace: Workspace) {
        if !workspace.broadcastPresented { workspace.openBroadcast() }
        workspace.closeBroadcast()
    }

    // MARK: - PM15: consuming read confirmation and per-line write

    @Test func persistentWriteAddsOneLineEndingAndConsumingReadNeedsExplicitConfirmation() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            _ = workspace
            let store = workspace.sessions
            let (status, opened) = try await httpJSON("POST", "/sessions", body: ["host": "a"])
            #expect(status == 200)
            let sessionID = try #require((opened as? [String: Any])?["id"] as? String)
            store.load()
            try await waitFor("session list loaded", timeout: .seconds(10)) {
                store.persistentLoaded && store.persistent.contains { $0.id == sessionID }
            }
            store.select(sessionID)
            #expect(store.writeEnabled == nil, "写入默认关闭")
            store.enableWrite(sessionID)
            #expect(store.writeEnabled == sessionID)
            #expect(store.readPrompt == nil)
            #expect(store.reads[sessionID] == nil)

            // Production SessionStore.write: raw input is exactly line + "\n".
            resetCounter()
            let line = "printf 'written\\n' >> '\(counterURL.path)'; printf '%s%s\\n' 'FIVE_' 'SENTINEL'"
            let outcome = await store.write(sessionID, line: line)
            guard case .success = outcome else {
                Issue.record("逐行写入失败：\(outcome)")
                return
            }
            let bodies = proxyWriteBodies(sessionId: sessionID)
            #expect(bodies.count == 1, "一次提交只发一次写入请求")
            let requestBody = try #require(bodies.first)
            let bodyObject = try #require(
                try JSONSerialization.jsonObject(with: Data(requestBody.utf8)) as? [String: Any])
            #expect(Set(bodyObject.keys) == ["input", "source"])
            #expect(bodyObject["source"] as? String == "native")
            let rawInput = try #require(bodyObject["input"] as? String)
            #expect(rawInput == line + "\n", "原始输入只有一个行结束符且不修剪命令")
            #expect(rawInput.unicodeScalars.filter { $0 == "\n" }.count == 1)
            #expect(!rawInput.unicodeScalars.contains("\r"))

            try await waitFor("command reached the remote shell") { self.counterLines().contains("written") }
            let (readStatus, firstRead) = try await httpJSON(
                "GET", "/sessions/\(sessionID)/read?timeout_ms=2000")
            #expect(readStatus == 200)
            let firstOutput = try #require((firstRead as? [String: Any])?["output"] as? String)
            #expect(firstOutput.contains("FIVE_SENTINEL"),
                    "一次生产客户端提交即应出现执行输出，无需额外换行")
            #expect(firstOutput.components(separatedBy: "FIVE_SENTINEL").count - 1 == 1,
                    "命令实际执行恰好一次")
            #expect(proxyWriteBodies(sessionId: sessionID).count == 1)

            // Prepare another marker in the shared buffer without reading it.
            store.enableWrite(sessionID)
            let markerCommand = "printf 'STORE_READ_OK\\n' >> '\(counterURL.path)'; printf 'STORE_READ_MARKER\\n'"
            guard case .success = await store.write(sessionID, line: markerCommand) else {
                Issue.record("准备读取标记失败")
                return
            }
            try await waitFor("marker command reached shell", timeout: .seconds(8)) {
                FileManager.default.fileExists(atPath: counterURL.path)
            }
            let readPath = "/sessions/\(sessionID)/read"
            let readBaseline = try await proxyCount(method: "GET", path: readPath)
            // Selection, list refresh, opening the model and SSE activity do not read.
            store.select(sessionID)
            #expect(store.readPrompt == nil)
            store.load()
            try await waitFor("reload finished", timeout: .seconds(10)) { store.persistentLoaded }
            workspace.setGate(paused: true, reason: "PM15 read zero test")
            try await waitFor("gate paused via SSE", timeout: .seconds(10)) { workspace.gate?.paused == true }
            workspace.setGate(paused: false, reason: nil)
            try await waitFor("gate resumed via SSE", timeout: .seconds(10)) { workspace.gate?.paused == false }
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline,
                    "选中/打开/刷新/SSE 更新不得读取")

            // Every terminal row switch clears the confirmation without a GET.
            #expect(store.requestRead(sessionID, host: "a"))
            #expect(store.readPrompt?.sessionId == sessionID)
            #expect(store.readPrompt?.revision == workspace.hostRevision)
            #expect(!store.requestRead(sessionID, host: "a"), "确认框打开时重复点击不得排队")
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline)
            store.cancelReadPrompt()
            #expect(store.readPrompt == nil)
            #expect(!store.confirmReadPrompt())
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline,
                    "默认取消必须零读取")

            #expect(store.requestRead(sessionID, host: "a"))
            store.select("other-session")
            #expect(store.readPrompt == nil, "切换行清除未确认读取")
            #expect(!store.confirmReadPrompt())
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline)
            store.select(sessionID)

            // Confirmed once: exactly one GET and the output is shown.
            #expect(store.requestRead(sessionID, host: "a"))
            #expect(store.confirmReadPrompt())
            #expect(store.readPrompt == nil)
            try await waitFor("first confirmed read result", timeout: .seconds(10)) {
                store.reading == nil && store.reads[sessionID] != nil
            }
            try await waitFor("read GET observed", timeout: .seconds(5)) {
                self.proxyCount(method: "GET", path: readPath) == readBaseline + 1
            }
            let firstResult = try #require(store.reads[sessionID])
            #expect(firstResult.failure == nil)
            #expect(firstResult.output.contains("STORE_READ_MARKER"))
            #expect(firstResult.bytes == firstResult.output.utf8.count)
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline + 1)

            // Second explicit read is a new confirmation and no longer has the
            // consumed marker; it sends exactly one more GET.
            #expect(store.requestRead(sessionID, host: "a"))
            #expect(store.confirmReadPrompt())
            try await waitFor("second confirmed read result", timeout: .seconds(10)) {
                store.reading == nil
                    && self.proxyCount(method: "GET", path: readPath) == readBaseline + 2
            }
            try await Task.sleep(for: .milliseconds(100))
            let secondResult = try #require(store.reads[sessionID])
            #expect(secondResult.failure == nil)
            #expect(!secondResult.output.contains("STORE_READ_MARKER"),
                    "第二次读取不得再出现已被取走的旧标记")
            #expect(try await proxyCount(method: "GET", path: readPath) == readBaseline + 2)

            // Lost read reply: the daemon consumed the buffer, the client says
            // so, and it never automatically reads again.
            store.enableWrite(sessionID)
            guard case .success = await store.write(
                sessionID, line: "printf 'LOST_READ_OK\\n' >> '\(counterURL.path)'; printf 'LOST_READ_OUT\\n'"
            ) else {
                Issue.record("准备丢回复标记失败")
                return
            }
            try await waitFor("lost read marker ready", timeout: .seconds(8)) {
                (try? String(contentsOf: counterURL, encoding: .utf8))?.contains("LOST_READ_OK") == true
            }
            let beforeLost = try await proxyCount(method: "GET", path: readPath)
            try touch("proxy-drop-next-read-reply")
            #expect(store.requestRead(sessionID, host: "a"))
            #expect(store.confirmReadPrompt())
            try await waitFor("lost read reply classified", timeout: .seconds(10)) {
                store.reading == nil && store.reads[sessionID]?.failure != nil
            }
            try await waitForFlag("proxy-read-reply-dropped")
            let lost = try #require(store.reads[sessionID])
            #expect(lost.consumedUnknown == true)
            #expect(lost.failure != nil)
            #expect(try await proxyCount(method: "GET", path: readPath) == beforeLost + 1)
            try await Task.sleep(for: .milliseconds(800))
            #expect(try await proxyCount(method: "GET", path: readPath) == beforeLost + 1,
                    "读取回复丢失后不得自动重读")
            #expect(store.readPrompt == nil)

            // Clearing the interaction drops write permission and prompts.
            store.enableWrite(sessionID)
            #expect(store.requestRead(sessionID, host: "a"))
            store.clearSessionInteraction()
            #expect(store.writeEnabled == nil)
            #expect(store.readPrompt == nil)
            let blocked = await store.write(sessionID, line: "echo SHOULD_NOT_WRITE")
            guard case .failure(.notPermitted) = blocked else {
                Issue.record("清除授权后写入必须被拒绝，实际 \(blocked)")
                return
            }
            #expect(try await proxyCount(method: "GET", path: readPath) == beforeLost + 1)

            // Closing one session clears its own state and leaves another alive.
            let (status2, opened2) = try await httpJSON("POST", "/sessions", body: ["host": "a"])
            #expect(status2 == 200)
            let secondID = try #require((opened2 as? [String: Any])?["id"] as? String)
            store.load()
            try await waitFor("two sessions listed", timeout: .seconds(10)) {
                store.persistent.contains { $0.id == sessionID }
                    && store.persistent.contains { $0.id == secondID }
            }
            store.select(secondID)
            store.enableWrite(secondID)
            #expect(store.requestRead(secondID, host: "a"))
            let secondReadsBefore = try await proxyCount(method: "GET",
                                                         path: "/sessions/\(secondID)/read")
            let closed = await store.close(persistent: secondID)
            guard case .success = closed else {
                Issue.record("关闭会话失败：\(closed)")
                return
            }
            #expect(store.writeEnabled == nil)
            #expect(store.readPrompt == nil)
            #expect(store.reads[secondID] == nil)
            #expect(store.persistent.contains { $0.id == sessionID }, "关闭一个会话不影响另一个")
            #expect(try await proxyCount(method: "GET", path: "/sessions/\(secondID)/read")
                    == secondReadsBefore, "未确认读取在关闭时被清除，不产生 GET")
            store.load()
            try await waitFor("remaining session still listed", timeout: .seconds(10)) {
                store.persistent.contains { $0.id == sessionID }
                    && !store.persistent.contains { $0.id == secondID }
            }
            _ = try? await httpJSON("DELETE", "/sessions/\(sessionID)")
        }
    }

    @Test func residentDetailReplacesSnapshotsAndStopsPollingOnLeave() async throws {
        try await withWorkspace { workspace in
            cleanProxyFlags()
            let store = workspace.sessions
            let (status, opened) = try await httpJSON("POST", "/resident-sessions", body: ["host": "local"])
            #expect(status == 200)
            let residentID = try #require((opened as? [String: Any])?["id"] as? String)
            let (execStatus, _) = try await httpJSON(
                "POST", "/resident-sessions/\(residentID)/exec",
                body: ["command": "(sleep 0.4; echo P2_LIVE_RESIDENT) & echo started"])
            #expect(execStatus == 200)
            let path = "/resident-sessions/\(residentID)"
            let before = try await proxyCount(method: "GET", path: path)
            store.openDetail(residentID)
            try await waitFor("resident detail shows delayed marker", timeout: .seconds(10)) {
                store.residentDetail?.output.contains("P2_LIVE_RESIDENT") == true
            }
            let firstOutput = try #require(store.residentDetail?.output)
            #expect(firstOutput.components(separatedBy: "P2_LIVE_RESIDENT").count - 1 == 1)
            try await waitFor("resident polling second snapshot", timeout: .seconds(8)) {
                self.proxyCount(method: "GET", path: path) >= before + 2
            }
            let secondOutput = try #require(store.residentDetail?.output)
            #expect(secondOutput == firstOutput, "无新内容时滚动快照应一致，不得重复追加")
            #expect(secondOutput.components(separatedBy: "P2_LIVE_RESIDENT").count - 1 == 1)

            store.closeDetail()
            let stoppedAt = try await proxyCount(method: "GET", path: path)
            #expect(store.residentDetail == nil)
            #expect(!store.residentPolling)
            try await Task.sleep(for: .milliseconds(2600))
            #expect(try await proxyCount(method: "GET", path: path) == stoppedAt,
                    "离开详情后轮询必须停止")
            _ = try? await httpJSON("DELETE", "/resident-sessions/\(residentID)")
        }
    }
}

extension PM15PM17LiveTests {
    private func prepared(_ operation: SessionOperation, store: SessionStore) async throws -> UUID {
        try #require(store.prepare(operation))
        try await waitFor("read-only session preview") { store.operationPrompt?.checking == false }
        let prompt = try #require(store.operationPrompt)
        try #require(prompt.failure == nil, "\(String(describing: prompt.failure))")
        return prompt.id
    }

    private func submit(_ operation: SessionOperation, store: SessionStore) async throws -> SessionOperationResponse {
        let id = try await prepared(operation, store: store)
        try #require(store.confirmOperation(id))
        #expect(!store.confirmOperation(id))
        try await waitFor("confirmed session operation") {
            store.operationInFlight == nil && store.operationResults[operation.target] != nil
        }
        return try #require(store.operationResults[operation.target])
    }

    private func loadSessions(_ store: SessionStore) async throws {
        store.load()
        try await waitFor("both session lists ready") {
            store.persistentLoaded && store.residentLoaded && !store.persistentLoading && !store.residentLoading
        }
    }

    @Test func mac5SessionWorkflowCreatesHandlesAndReleasesRealPTy() async throws {
        try await withWorkspace { workspace in
            let store = workspace.sessions
            try await loadSessions(store)
            let open = SessionOperation.openPersistent(host: "a")
            let baseline = proxyCount(method: "POST", path: "/sessions")
            let cancelled = try await prepared(open, store: store)
            store.cancelOperation()
            #expect(!store.confirmOperation(cancelled))
            #expect(proxyCount(method: "POST", path: "/sessions") == baseline)

            let reply = try await submit(open, store: store)
            guard case .persistentOpened(let session) = reply else {
                Issue.record("PTY open failed: \(reply)")
                return
            }
            let path = SessionStore.sessionPath(session.id)
            let reads = proxyCount(method: "GET", path: path + "/read")
            store.select(session.id)
            store.enableWrite(session.id)
            let line = "printf '%s%s\\n' 'M5_PTY_' 'ACTUAL'"
            let write = SessionOperation.writePersistent(session, line: line)
            let oldTarget = try await prepared(write, store: store)
            store.select("another-session")
            #expect(!store.confirmOperation(oldTarget))
            #expect(proxyCount(method: "POST", path: path + "/write") == 0)
            store.select(session.id)
            store.enableWrite(session.id)
            #expect(try await submit(write, store: store) == .inputAccepted)
            #expect(proxyCount(method: "POST", path: "/sessions") == baseline + 1)
            #expect(proxyCount(method: "GET", path: path + "/read") == reads)
            let bytes = try #require(proxyWriteBodies(sessionId: session.id).last?.data(using: .utf8))
            let body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: String])
            #expect(body == ["source": "native", "input": line + "\n"])
            try #require(store.requestRead(session.id, host: session.host))
            try #require(store.confirmReadPrompt())
            try await waitFor("PTY output consumed") { store.reads[session.id] != nil }
            #expect(store.reads[session.id]?.output.contains("M5_PTY_ACTUAL") == true)
            #expect(proxyCount(method: "GET", path: path + "/read") == reads + 1)

            // Once the remote shell has exited, the list still only reports
            // slot identity. A later write reports the actual disconnection.
            #expect(try await submit(.writePersistent(session, line: "exit"), store: store) == .inputAccepted)
            try await Task.sleep(for: .milliseconds(400))
            guard case .failure(let disconnected) = try await submit(write, store: store) else {
                Issue.record("Disconnected PTY accepted more input")
                return
            }
            #expect(disconnected.text.localizedCaseInsensitiveContains("session"))
            guard case .success = await store.close(persistent: session.id) else {
                Issue.record("PTY slot was not released")
                return
            }
            #expect(proxyCount(method: "DELETE", path: path) == 1)
            try await loadSessions(store)
            #expect(!store.persistent.contains(session))
        }
    }

    @Test func mac5SessionWorkflowRestoresNamedShellStateAndReportsProcessDeath() async throws {
        try await withWorkspace { workspace in
            let store = workspace.sessions
            try await loadSessions(store)
            let preset = """
            [[environment]]
            id = "mac5"
            base = "sh"
            cwd = "\(root.path)"
            env = { M5_ORIGINAL = "profile" }
            """
            try preset.write(to: settings.directory.appending(path: "environments.toml"), atomically: true, encoding: .utf8)
            await workspace.refreshLocalEnvironments()
            #expect(workspace.localEnvironments.isUsable(id: "local:mac5"))
            let open = ResidentSessionOpenBody(host: "local:mac5", reason: "native fixture", changeId: "M5-04")
            let outcome = try await submit(.openResident(open), store: store)
            guard case .residentOpened(let shell) = outcome else {
                Issue.record("Named resident shell open failed: \(outcome)")
                return
            }
            let id = shell.id
            #expect(shell.host == open.host)
            #expect(!shell.label.isEmpty)
            store.openDetail(id)
            try await waitFor("resident shell detail") { store.residentDetail?.id == id }
            let row = try #require(store.resident.first(where: { $0.id == id }))
            func exec(_ command: String, timeout: Int = 5) async throws -> SessionOperationResponse {
                try await submit(.execResident(row, .init(command: command, timeoutSecs: timeout,
                                                           reason: "fixture", changeId: "M5-04")), store: store)
            }
            guard case .executed(let setup) = try await exec("printf '%s\\n' \"$M5_ORIGINAL\"; cd /; export M5_CONTINUITY=present") else {
                Issue.record("Resident setup command failed")
                return
            }
            #expect(setup.exitedZero && setup.stdout.contains("profile"))
            store.closeDetail()
            try await loadSessions(store)
            #expect(store.resident.contains(where: { $0.id == id }))
            store.openDetail(id)
            try await waitFor("resident shell visible after reopening") { store.residentDetail?.id == id }
            guard case .executed(let continued) = try await exec("pwd; printf '%s\\n' \"$M5_CONTINUITY\"; false") else {
                Issue.record("Continuation command failed")
                return
            }
            #expect(continued.exitCode == 1)
            #expect(continued.stdout == "/\npresent\n")
            let (status, result) = try await httpJSON("POST", "/local-exec", body: [
                "host": "local:mac5", "command": "pwd; printf '%s\\n' \"${M5_CONTINUITY-unset}\"",
            ])
            #expect(status == 200)
            let once = try #require((result as? [String: Any])?["stdout"] as? String)
            #expect(once.hasSuffix("\nunset\n") && once.contains(root.lastPathComponent))

            guard case .failure(let timedOut) = try await exec("sleep 6", timeout: 1) else {
                Issue.record("Resident session should time out")
                return
            }
            #expect(timedOut.text.contains("timed out"))
            try await waitFor("timeout killed the shell") { store.residentDetail?.dead == true }
            #expect(!store.prepare(.execResident(row, .init(command: "echo NEVER", timeoutSecs: 3,
                                                            reason: nil, changeId: nil))))
            guard case .success = await store.close(resident: id) else {
                Issue.record("Dead shell should be closable")
                return
            }
            #expect(store.selectedResidentId == nil)
            #expect(!store.resident.contains(where: { $0.id == id }))
        }
    }

    @Test func mac5SessionWorkflowApprovalRejectionAndPauseExecuteNothing() async throws {
        try await withWorkspace { workspace in
            let store = workspace.sessions
            try await loadSessions(store)
            let rules = settings.directory.appending(path: "approval_policies.toml")
            let original = try String(contentsOf: rules, encoding: .utf8)
            defer { try? original.write(to: rules, atomically: true, encoding: .utf8) }
            try (original + """

            [[policies]]
            name = "M5 resident marker"
            hosts = ["local"]
            command_pattern = "*M5_APPR_MARKER*"
            requires_approval = true
            ttl_secs = 12
            """).write(to: rules, atomically: true, encoding: .utf8)
            let outcome = try await submit(.openResident(.init(host: "local", reason: nil, changeId: nil)), store: store)
            guard case .residentOpened(let shell) = outcome else {
                Issue.record("Approval fixture failed to open shell: \(outcome)")
                return
            }
            store.openDetail(shell.id)
            try await waitFor("approval fixture shell ready") { store.residentDetail?.id == shell.id }
            let row = try #require(store.resident.first(where: { $0.id == shell.id }))
            let marker = root.appending(path: "resident-approval-marker")
            let command = "printf 'M5_APPR_MARKER\\n' >> '\(marker.path)'"
            let run = SessionOperation.execResident(row, .init(command: command, timeoutSecs: 3,
                                                                reason: "execution fixture", changeId: "M5-04"))
            let request = try await prepared(run, store: store)
            try #require(store.confirmOperation(request))
            try await waitFor("resident approval card") { workspace.approvals.contains { $0.command == command } }
            let card = try #require(workspace.approvals.first(where: { $0.command == command }))
            #expect(card.host == shell.host)
            #expect(card.context?.source == "native")
            #expect(card.context?.changeId == "M5-04")
            #expect(!store.prepare(run), "in-flight approval may not queue another run")
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            store.closeDetail()
            workspace.respond(to: card.id, approve: false)
            try await waitFor("rejection delivered to store") { store.operationInFlight == nil }
            guard case .failure(let rejected)? = store.operationResults[run.target] else {
                Issue.record("A rejected resident command must return a failure")
                return
            }
            #expect(rejected.text.contains("rejected"))
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            store.openDetail(shell.id)
            try await waitFor("resident shell reselected") { store.residentDetail?.id == shell.id }
            let pausedRequest = try await prepared(run, store: store)
            workspace.setGate(paused: true, reason: "M5-04 isolated test")
            try await waitFor("gate paused") { workspace.gate?.paused == true }
            try #require(store.confirmOperation(pausedRequest))
            try await waitFor("gate refused") { store.operationResults[run.target] == .failure(.gatePaused) }
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            workspace.setGate(paused: false, reason: nil)
            try await waitFor("gate resumed") { workspace.gate?.paused == false }
            #expect((try await submit(run, store: store)) == .failure(.failed(L("审批已超时，操作未执行。"))))
            #expect(!FileManager.default.fileExists(atPath: marker.path))

            let approvedCommand = "printf 'M5_APPR_MARKER_APPROVED\\n' >> '\(marker.path)'"
            let approveRun = SessionOperation.execResident(row, .init(command: approvedCommand, timeoutSecs: 3,
                                                                        reason: nil, changeId: nil))
            let approveRequest = try await prepared(approveRun, store: store)
            try #require(store.confirmOperation(approveRequest))
            try await waitFor("fresh resident approval card") {
                workspace.approvals.contains { $0.command == approvedCommand && ($0.expiresAt ?? .distantPast) > .now }
            }
            let newCard = try #require(workspace.approvals.first { $0.command == approvedCommand })
            try #require(workspace.respond(to: newCard.id, approve: true))
            try await waitFor("approved resident command completed") { store.operationInFlight == nil }
            guard case .executed(let approved)? = store.operationResults[approveRun.target], approved.exitedZero else {
                Issue.record("The approved command must report exit code zero: \(String(describing: store.operationResults[approveRun.target]))")
                return
            }
            #expect(try String(contentsOf: marker, encoding: .utf8) == "M5_APPR_MARKER_APPROVED\n")

            let long = SessionOperation.execResident(row, .init(command: "echo M5_RUNNING; sleep 15",
                                                                 timeoutSecs: 25, reason: nil, changeId: nil))
            let longRequest = try await prepared(long, store: store)
            try #require(store.confirmOperation(longRequest))
            try await waitFor("running resident command available in a read-only snapshot") {
                store.residentDetail?.output.contains("M5_RUNNING") == true
            }
            #expect(store.mayCloseResident(shell.id))
            #expect(!store.mayCloseResident("another-shell"))
            guard case .success = await store.close(resident: shell.id) else {
                Issue.record("Explicit close should interrupt this running shell")
                return
            }
            try await waitFor("close cancelled the running command") { store.operationInFlight == nil }
            guard case .failure(let cancelled)? = store.operationResults[long.target] else {
                Issue.record("The interrupted run should report cancellation")
                return
            }
            #expect(cancelled.text.contains("cancelled"))
        }
    }

    @Test func mac5SessionWorkflowLostResponsesAndLegacyMutationsNeverReplay() async throws {
        try await withWorkspace { workspace in
            let store = workspace.sessions
            try await loadSessions(store)
            let before = Set(store.persistent.map(\.id))
            let operation = SessionOperation.openPersistent(host: "a")
            let count = proxyCount(method: "POST", path: "/sessions")
            try Data("/sessions\n".utf8).write(to: root.appending(path: "proxy-drop-session-reply"))
            #expect(try await submit(operation, store: store) == .failure(.resultUnknown))
            #expect(!store.prepare(operation))
            try await loadSessions(store)
            let opened = store.persistent.filter { !before.contains($0.id) }
            #expect(opened.count == 1)
            #expect(proxyCount(method: "POST", path: "/sessions") == count + 1)
            let session = try #require(opened.first)
            store.select(session.id)
            store.enableWrite(session.id)
            let location = SessionStore.sessionPath(session.id, suffix: "/write")
            let marker = root.appending(path: "resident-lost-marker")
            let write = SessionOperation.writePersistent(session, line: "printf 'once\\n' >> '\(marker.path)'")
            try Data((location + "\n").utf8).write(to: root.appending(path: "proxy-drop-session-reply"))
            #expect(try await submit(write, store: store) == .failure(.resultUnknown))
            #expect(!store.prepare(write))
            try await waitFor("lost-reply command reached the PTY") { FileManager.default.fileExists(atPath: marker.path) }
            #expect(try String(contentsOf: marker, encoding: .utf8) == "once\n")
            #expect(proxyCount(method: "POST", path: location) == 1)
            store.acknowledgeUnknown(operation.target)
            try Data("/sessions\n".utf8).write(to: root.appending(path: "proxy-legacy-session-route"))
            #expect(try await submit(operation, store: store) == .failure(.routeMissing))
            #expect(!store.prepare(operation))
            try await loadSessions(store)
            #expect(store.persistent.contains(session))
            #expect(store.persistentError == nil)
            #expect(proxyCount(method: "POST", path: "/sessions") == count + 2)
            _ = await store.close(persistent: session.id)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_RESIDENT_IDLE_TTL_SECS"] == "1",
                   "Run the fixture with --resident-ttl 1"))
    func mac5SessionExpiryEvictsEvenWhileReadOnlyDetailIsVisible() async throws {
        try await withWorkspace { workspace in
            let store = workspace.sessions
            try await loadSessions(store)
            let open = SessionOperation.openResident(.init(host: "local", reason: nil, changeId: nil))
            guard case .residentOpened(let shell) = try await submit(open, store: store) else {
                Issue.record("Expiry fixture could not create a resident shell")
                return
            }
            store.openDetail(shell.id)
            try await waitFor("expiry fixture shell visible") { store.residentDetail?.id == shell.id }
            try await waitFor("daemon 60-second sweep evicts idle shell", timeout: .seconds(75)) {
                store.residentDetailError == .gone
            }
            #expect(store.residentDetailStale)
            try await loadSessions(store)
            #expect(!store.resident.contains(where: { $0.id == shell.id }))
            #expect(store.selectedResidentId == nil)
        }
    }
}
