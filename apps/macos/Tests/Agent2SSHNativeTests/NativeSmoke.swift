import AppKit
import Darwin
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/smoke.py to create the isolated OpenSSH fixture"))
struct NativeSmoke {
    @Test @MainActor func terminalAndApprovalRoundTrip() async throws {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true).appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "Smoke test requires an isolated fixture profile.") }

        _ = NSApplication.shared
        let workspace = Workspace()
        let viewer = Workspace()
        workspace.start()
        viewer.start()
        defer {
            workspace.stop()
            viewer.stop()
        }
        try await wait("SSE ready and host loaded", workspace: workspace) {
            workspace.eventStreamOnline && workspace.hosts.map(\.id) == ["poc"]
        }

        try await wait("second client ready", workspace: viewer) {
            viewer.eventStreamOnline && viewer.hosts.map(\.id) == ["poc"]
        }

        let api = try FixtureAPI(settings: settings)
        let original = try await api.health()
        let attach = Daemon(settings: settings)
        let existing = try await attach.prepare(allowStart: true)
        #expect(existing.pid == original.pid)
        await attach.cancel()

        let wrongProfile = URL(fileURLWithPath: root).appending(path: "wrong-profile")
        try FileManager.default.createDirectory(at: wrongProfile, withIntermediateDirectories: true)
        var wrongEnvironment = environment
        wrongEnvironment["AGENT2SSH_CONFIG_DIR"] = wrongProfile.path
        let wrongDaemon = Daemon(settings: try DaemonSettings(environment: wrongEnvironment))
        await #expect(throws: DaemonError.self) { try await wrongDaemon.prepare(allowStart: true) }
        #expect(!FileManager.default.fileExists(atPath: wrongProfile.appending(path: "daemon.pid").path))
        await wrongDaemon.cancel()

        workspace.selected = "poc"
        workspace.retain("poc", connect: true)
        try await wait("retained SSH connection", workspace: workspace) {
            workspace.connections.contains { $0.host == "poc" && $0.connected && $0.healthy }
        }

        workspace.openTerminal(for: "poc")
        let terminal = try #require(workspace.terminal)
        let window = NSWindow(contentRect: terminal.view.frame, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentView = terminal.view
        defer { window.orderOut(nil) }
        try await wait("SSH shell prompt", workspace: workspace) { screen(terminal).contains("poc>") }
        let selection = NSRange(location: 0, length: 0)
        let noReplacement = NSRange(location: NSNotFound, length: 0)
        type(into: terminal, "printf '\\n%s native\\n' '")
        terminal.view.setMarkedText("cancelled", selectedRange: selection, replacementRange: noReplacement)
        #expect(terminal.view.hasMarkedText())
        terminal.view.unmarkText()
        #expect(!terminal.view.hasMarkedText())
        terminal.view.setMarkedText("composing", selectedRange: selection, replacementRange: noReplacement)
        terminal.view.insertText("中文", replacementRange: noReplacement)
        #expect(!terminal.view.hasMarkedText())
        type(into: terminal, "'")
        terminal.view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await wait("only committed text reaches the SSH shell", workspace: workspace) {
            screen(terminal).split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == "中文 native"
            }
        }

        let originalSize = terminal.view.terminalDimensions
        window.setContentSize(NSSize(width: 890, height: 540))
        try await wait("Ghostty resize", workspace: workspace) {
            terminal.view.terminalDimensions != originalSize
        }
        let newSize = terminal.view.terminalDimensions
        type(into: terminal, "stty size\r")
        try await wait("remote PTY resize", workspace: workspace) {
            screen(terminal).split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == "\(newSize.rows) \(newSize.cols)"
            }
        }

        let allow = Task { try await api.exec("echo A2S_POC_ALLOW") }
        defer { allow.cancel() }
        let approved = try await pending("echo A2S_POC_ALLOW", workspace)
        workspace.respond(to: approved.id, approve: true)
        workspace.respond(to: approved.id, approve: true)
        let (allowedStatus, allowed) = try await allow.value
        #expect(allowedStatus == 200)
        #expect(allowed.exitCode == 0)
        #expect(allowed.stdout?.trimmingCharacters(in: .newlines) == "A2S_POC_ALLOW")

        let deny = Task { try await api.exec("echo A2S_POC_DENY") }
        defer { deny.cancel() }
        let rejected = try await pending("echo A2S_POC_DENY", workspace)
        workspace.respond(to: rejected.id, approve: false)
        let (deniedStatus, denied) = try await deny.value
        #expect((400..<500).contains(deniedStatus))
        #expect(denied.error?.localizedCaseInsensitiveContains("reject") == true)
        #expect(denied.stdout == nil)

        let otherClient = Task { try await api.exec("echo A2S_POC_OTHER_CLIENT") }
        defer { otherClient.cancel() }
        let raced = try await pending("echo A2S_POC_OTHER_CLIENT", workspace)
        try await api.approve(raced.id)
        workspace.respond(to: raced.id, approve: false)
        let (otherStatus, otherResult) = try await otherClient.value
        #expect(otherStatus == 200)
        #expect(otherResult.stdout?.trimmingCharacters(in: .newlines) == "A2S_POC_OTHER_CLIENT")
        try await wait("stale decision reconciles with other client", workspace: workspace) {
            workspace.approvalFeedback.issues.contains {
                $0.origin.matches(raced) && $0.detail?.contains("HTTP 400") == true
            } && !workspace.approvals.contains { $0.id == raced.id }
        }

        type(into: terminal, "echo A2S_POC_WS_DENY\r")
        let terminalApproval = try await pending("echo A2S_POC_WS_DENY", workspace)
        workspace.respond(to: terminalApproval.id, approve: false)
        try await wait("WS rejection control frame", workspace: workspace) {
            terminal.error?.localizedCaseInsensitiveContains("reject") == true
        }
        #expect(!terminal.isClosed)
        #expect(!screen(terminal).contains("A2S_POC_WS_DENY"))

        type(into: terminal, "echo A2S_POC_WS_ALLOW\r")
        let allowedTerminal = try await pending("echo A2S_POC_WS_ALLOW", workspace)
        workspace.respond(to: allowedTerminal.id, approve: true)
        try await wait("approved terminal command output", workspace: workspace) {
            screen(terminal).split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces) == "A2S_POC_WS_ALLOW"
            }
        }

        workspace.queryAudit(AuditQuery(host: "poc", search: "A2S_POC_WS_ALLOW"))
        try await wait("audited terminal input without a shell exit status", workspace: workspace) {
            workspace.review.audit.contains {
                $0.command == "terminal command echo A2S_POC_WS_ALLOW" && $0.result == "terminal_input"
                    && $0.exitCode == nil && $0.decision == "approved" && $0.decidedBy == "human"
            }
        }
        workspace.queryAudit(AuditQuery(host: "poc", search: "A2S_POC_DENY", decision: "rejected"))
        try await wait("audited rejection shows no execution", workspace: workspace) {
            workspace.review.audit.contains { $0.result == "not_executed" && $0.executionExitCode == nil && $0.decidedBy == "human" }
        }
        let audit = try await api.audit()
        #expect(audit.filter { $0.command == "echo A2S_POC_ALLOW" && $0.exitCode == 0 }.count == 1)
        #expect(!audit.contains { $0.command == "echo A2S_POC_DENY" && $0.exitCode == 0 })

        type(into: terminal, "exit\r")
        try await wait("PTY closes on shell exit", workspace: workspace) { terminal.isClosed }
        workspace.retain("poc", connect: false)
        try await wait("retained SSH released", workspace: workspace) {
            !workspace.connections.contains { $0.host == "poc" && $0.connected }
                && !workspace.connectionRequests.contains("poc")
        }
        workspace.openTerminal(for: "poc")
        let reopened = try #require(workspace.terminal)
        try await wait("direct terminal without retained SSH", workspace: workspace) { screen(reopened).contains("poc>") }
        // Two shells on one host must retain their own environment and output.
        type(into: reopened, "export TAB_MARK=first; sleep 0.5; echo DONE_$TAB_MARK\r")
        workspace.openTerminal(for: "poc", newTab: true)
        let second = try #require(workspace.terminal)
        try #require(second !== reopened)
        try await wait("parallel PTY on the same alias", workspace: workspace) {
            screen(second).contains("poc>") && screen(reopened).contains("DONE_first")
        }
        #expect(second.terminalId != reopened.terminalId)
        #expect(reopened.hasNewOutput)
        type(into: reopened, "export TAB_MARK=WRONG\r")
        type(into: second, "export TAB_MARK=second; echo DONE_$TAB_MARK\r")
        try await wait("second tab owns its input", workspace: workspace) { screen(second).contains("DONE_second") }
        #expect(!screen(second).contains("DONE_first"))
        workspace.selectTerminal(reopened)
        #expect(!reopened.hasNewOutput)
        type(into: reopened, "echo STILL_$TAB_MARK\r")
        try await wait("original shell survived the switch", workspace: workspace) { screen(reopened).contains("STILL_first") }
        #expect(!screen(reopened).contains("WRONG") && !screen(reopened).contains("DONE_second"))
        workspace.removeTerminal(second)
        #expect(workspace.terminal === reopened && !reopened.isClosed && second.isClosed)

        var other = try #require(workspace.hosts.first)
        other.name = "poc-tabs"
        try await workspace.writeHost(HostWrite(original: nil, profile: other, password: nil, passphrase: nil),
                                      revision: workspace.hostRevision)
        workspace.openTerminal(for: other.name)
        let alternate = try #require(workspace.terminal)
        try await wait("second alias shell", workspace: workspace) { screen(alternate).contains("poc>") }
        workspace.openTerminal(for: "poc")
        #expect(workspace.terminal === reopened && !alternate.isClosed && !alternate.visible)
        #expect(workspace.tabs.live.count == 2)
        print("Tab smoke: distinct same-host PTYs, background output, isolated input, tab close, second alias and original shell reuse")
        let splitTab = try #require(workspace.tabs.currentTab)
        window.contentView = NSHostingView(rootView: TerminalSplitView(
            tab: splitTab, workspace: workspace,
            layout: testLayoutPreferences()))
        window.setContentSize(NSSize(width: 890, height: 540))
        try await wait("original terminal mounted in a split-capable view", workspace: workspace) {
            reopened.view.window === window
        }
        workspace.selectTerminal(reopened)
        type(into: reopened, "sleep 0.5; printf 'BACKGROUND_%s\\n' \"$TAB_MARK\"\r")
        reopened.view.setMarkedText("cancelled-on-pane-switch", selectedRange: selection, replacementRange: noReplacement)
        #expect(reopened.view.hasMarkedText())
        workspace.splitTerminal(.right)
        let right = try #require(workspace.terminal)
        try #require(right !== reopened)
        #expect(!reopened.view.hasMarkedText())
        workspace.splitTerminal(.below, host: other.name)
        let below = try #require(workspace.terminal)
        try #require(below !== right)
        try await wait("two splits attached and background pane still outputting", workspace: workspace) {
            right.terminalId != nil && below.terminalId != nil && screen(reopened).contains("BACKGROUND_first")
        }
        #expect(Set([reopened.terminalId, right.terminalId, below.terminalId]).count == 3)
        #expect(workspace.tabs.currentTab === splitTab && splitTab.sessions.count == 3)

        try await wait("nested split sizes issued", workspace: workspace) {
            right.view.window === window && below.view.window === window
                && reopened.view.bounds.height > right.view.bounds.height
                && abs(right.view.bounds.height - below.view.bounds.height) <= 1
        }
        type(into: right, "export TAB_MARK=WRONG\r")
        workspace.tabs.displayed = false
        type(into: below, "export TAB_MARK=HIDDEN\r")
        workspace.tabs.displayed = true
        type(into: below, "export TAB_MARK=lower; stty size; echo OK_$TAB_MARK\r")
        let lowerSize = below.view.terminalDimensions
        try await wait("nested pane receives its own input and PTY size", workspace: workspace) {
            screen(below).contains("OK_lower") && screen(below).contains("\(lowerSize.rows) \(lowerSize.cols)")
        }
        #expect(!screen(below).contains("HIDDEN") && !screen(right).contains("WRONG"))

        let point = right.view.convert(NSPoint(x: 30, y: 30), to: nil)
        let mouseDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 0, clickCount: 1, pressure: 1))
        right.view.mouseDown(with: mouseDown)
        #expect(workspace.terminal === right && right.visible && !below.visible)
        #expect(window.firstResponder === right.view)
        let mouseUp = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: window.windowNumber, context: nil,
                                                      eventNumber: 1, clickCount: 1, pressure: 0))
        right.view.mouseUp(with: mouseUp)
        type(into: right, "exit\r")
        try await wait("shell exit closes one pane", workspace: workspace) { right.isClosed }
        workspace.openTerminal(for: right.host, reopening: right)
        let replacement = try #require(workspace.terminal)
        try await wait("pane reconnect has a different PTY", workspace: workspace) { replacement.terminalId != nil }
        #expect(replacement.terminalId != right.terminalId)
        #expect(splitTab.sessions.map(\.id) == [reopened.id, replacement.id, below.id])
        workspace.removeTerminal(replacement)
        #expect(workspace.terminal === below && !below.isClosed)
        workspace.selectTerminal(reopened)
        type(into: reopened, "echo RECOVERED_$TAB_MARK\r")
        try await wait("surviving PTY and shell state", workspace: workspace) { screen(reopened).contains("RECOVERED_first") }
        var failedHost = other
        failedHost.name = "poc-split-missing-key"
        failedHost.keyPath = root + "/missing-fixture-key"
        try await workspace.writeHost(HostWrite(original: nil, profile: failedHost, password: nil, passphrase: nil),
                                      revision: workspace.hostRevision)
        workspace.splitTerminal(.below, host: failedHost.name)
        let failedPane = try #require(workspace.terminal)
        try #require(failedPane !== reopened)
        try await wait("failed target only closes its pane", workspace: workspace) { failedPane.isClosed }
        #expect(failedPane.error != nil && !reopened.isClosed && !below.isClosed)
        type(into: reopened, "echo SHOULD_NOT_REACH_A_SIBLING\r")
        workspace.selectTerminal(reopened)
        type(into: reopened, "echo AFTER_FAILED_SPLIT_$TAB_MARK\r")
        try await wait("original shell ignores input while the failed pane is active", workspace: workspace) {
            screen(reopened).contains("AFTER_FAILED_SPLIT_first")
        }
        #expect(!screen(reopened).contains("SHOULD_NOT_REACH_A_SIBLING"))
        workspace.removeTerminal(failedPane)
        print("Split smoke: isolated PTYs, focus and composition, background output, nested resize, single-pane reconnect, close and failed target")
        try #require(URL(fileURLWithPath: original.configDir).resolvingSymlinksInPath().path
            == fixtureProfile.resolvingSymlinksInPath().path)
        let pid = try #require(Int32(exactly: original.pid))
        try #require(kill(pid, SIGTERM) == 0)
        try await wait("daemon outage invalidates terminal and actions", workspace: workspace) {
            !workspace.available && reopened.isClosed && alternate.isClosed && below.isClosed
                && !FileManager.default.fileExists(atPath: settings.directory.appending(path: "daemon.pid").path)
        }
        workspace.retry()
        try await wait("manual refresh starts a fresh daemon and SSE", workspace: workspace) {
            workspace.available && workspace.eventStreamOnline
        }
        let recovered = try await api.health()
        #expect(recovered.pid != original.pid)
        #expect(reopened.isClosed)
        #expect(workspace.approvals.isEmpty)

        print("Native smoke: cold start/attach, second client, retained SSH, direct terminal, IME callbacks, PTY resize, SSE approve/reject, audit, shell exit and reconnect")
    }

    @MainActor
    private func screen(_ terminal: TerminalSession) -> String {
        terminal.view.visibleText()
    }

    @MainActor
    private func type(into terminal: TerminalSession, _ text: String) {
        terminal.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    @MainActor
    private func pending(_ command: String, _ workspace: Workspace) async throws -> Approval {
        try await wait(command, workspace: workspace) {
            workspace.approvals.contains { $0.command == command }
        }
        return try #require(workspace.approvals.first { $0.command == command })
    }

    @MainActor
    private func wait(_ name: String, workspace: Workspace, until: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !until() {
            guard ContinuousClock.now < deadline else {
                let status = [workspace.status, workspace.eventError, workspace.refreshError, workspace.actionError,
                              workspace.terminal?.error].compactMap { $0 }.joined(separator: " / ")
                throw DaemonError(message: "Timed out waiting for \(name) (\(status))")
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}

private struct FixtureAPI: Sendable {
    let baseURL: URL
    let token: String

    init(settings: DaemonSettings, origin: URL? = nil) throws {
        baseURL = origin ?? settings.baseURL
        token = try String(contentsOf: settings.directory.appending(path: "daemon.token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func request(_ path: String) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        return request
    }

    func health() async throws -> Health {
        let (data, response) = try await URLSession.shared.data(from: baseURL.appending(path: "health"))
        try Daemon.check(response, data: data)
        return try Daemon.decode(Health.self, from: data)
    }

    func exec(_ command: String, host: String = "poc") async throws -> (Int, ExecResponse) {
        var request = request("exec")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["host": host, "command": command])
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, try Daemon.decode(ExecResponse.self, from: data))
    }

    func approve(_ id: String) async throws {
        var request = request("approvals/\(id)/approve")
        request.httpMethod = "POST"
        let (data, response) = try await URLSession.shared.data(for: request)
        try Daemon.check(response, data: data)
    }

    func audit() async throws -> [AuditMarker] {
        let (data, response) = try await URLSession.shared.data(for: request("audit"))
        try Daemon.check(response, data: data)
        return try Daemon.decode([AuditMarker].self, from: data)
    }
}

private struct ExecResponse: Decodable {
    let exitCode: Int?
    let stdout: String?
    let error: String?
}

private struct AuditMarker: Decodable {
    let command: String
    let exitCode: Int?
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ORIGIN"] != nil,
                "Run scripts/smoke.py --faults to create the isolated fault proxy"))
struct ReviewSmoke {
    @Test @MainActor func reconcileEventGapAndDroppedMutationReply() async throws {
        let env = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: env)
        let root = URL(fileURLWithPath: try #require(env["AGENT2SSH_NATIVE_SMOKE_ROOT"]), isDirectory: true)
        let originAddress = try #require(env["AGENT2SSH_NATIVE_SMOKE_ORIGIN"])
        let origin = try #require(URL(string: originAddress))
        try #require(root.path.hasPrefix("/private/tmp/a2sn-") && origin.host == "127.0.0.1" && origin.port != 7722)
        try #require(settings.directory.resolvingSymlinksInPath() == root.appending(path: "profile", directoryHint: .isDirectory).resolvingSymlinksInPath())
        let api = try FixtureAPI(settings: settings, origin: origin)
        let health = try await api.health()
        for (flag, diagnostic) in [("foreign-listener", "HTTP 418"), ("old-version", "0.5.9")] {
            let marker = root.appending(path: flag)
            try Data().write(to: marker)
            let daemon = Daemon(settings: settings)
            do {
                _ = try await daemon.prepare(allowStart: true)
                Issue.record("Unexpectedly bound to the fixture for \(flag)")
            } catch {
                #expect(error.localizedDescription.contains(diagnostic))
            }
            await daemon.cancel()
            try FileManager.default.removeItem(at: marker)
            #expect(try await api.health().pid == health.pid)
        }
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("online before SSE interruption") { workspace.eventStreamOnline && workspace.gate != nil }
        let hold = root.appending(path: "hold-events")
        try Data().write(to: hold)
        try await wait("stream offline while reads remain available") { !workspace.eventStreamOnline && workspace.available }
        let request = Task { try await api.exec("echo A2S_POC_DURING_GAP") }
        defer { request.cancel() }
        try await Task.sleep(for: .milliseconds(500))
        #expect(!workspace.eventStreamOnline)
        #expect(!workspace.review.activity.contains {
            if case let .event(event) = $0 { return event.eventType == "approval_requested" }
            return false
        })
        try FileManager.default.removeItem(at: hold)
        try await wait("reconnected with a single approval snapshot") {
            workspace.eventStreamOnline && workspace.approvals.count == 1
        }
        let gapApproval = try #require(workspace.approvals.first)
        #expect(gapApproval.command == "echo A2S_POC_DURING_GAP")
        #expect(workspace.review.activity.contains { if case .gap = $0 { true } else { false } })
        workspace.respond(to: gapApproval.id, approve: true)
        workspace.respond(to: gapApproval.id, approve: true)
        let (status, result) = try await request.value
        #expect(status == 200 && result.exitCode == 0)
        #expect(result.stdout?.trimmingCharacters(in: .newlines) == "A2S_POC_DURING_GAP")

        try Data().write(to: root.appending(path: "drop-gate-reply"))
        workspace.setGate(paused: true, reason: "fixture + 中文")
        try await wait("unknown result and confirmed paused snapshot") {
            workspace.actionError?.contains("结果待确认") == true && workspace.gate?.paused == true && !workspace.gateChanging
        }
        #expect(workspace.gate?.reason == "fixture + 中文")
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-gate-reply").path))
        #expect(try String(contentsOf: root.appending(path: "gate-requests"), encoding: .utf8) == "pause\n")
        let (pausedStatus, pausedResponse) = try await api.exec("echo A2S_GATE_BLOCKED")
        #expect(pausedStatus == 423)
        #expect(pausedResponse.error?.localizedCaseInsensitiveContains("paused") == true)
        #expect(pausedResponse.stdout == nil)
        var connect = api.request("connections/poc/connect")
        connect.httpMethod = "POST"
        let (connectionData, connectionResponse) = try await URLSession.shared.data(for: connect)
        #expect((connectionResponse as? HTTPURLResponse)?.statusCode == 423)
        #expect(try Daemon.decode(ExecResponse.self, from: connectionData).error?.contains("paused") == true)
        workspace.setGate(paused: false, reason: nil)
        try await wait("confirmed resumed snapshot") { workspace.gate?.paused == false && !workspace.gateChanging }
        let (manualStatus, manualResponse) = try await api.exec("echo A2S_MANUAL_BLOCKED", host: "poc-manual")
        #expect(manualStatus == 400)
        #expect(manualResponse.error?.contains("restricted to human operators") == true)
        #expect(manualResponse.stdout == nil)
        let (resumedStatus, resumedResponse) = try await api.exec("echo A2S_GATE_RESUMED")
        #expect(resumedStatus == 200)
        #expect(resumedResponse.stdout?.trimmingCharacters(in: .newlines) == "A2S_GATE_RESUMED")

        let expiry = Task { try await api.exec("echo A2S_POC_EXPIRES") }
        defer { expiry.cancel() }
        try await wait("pending approval to expire") {
            workspace.approvals.contains { $0.command == "echo A2S_POC_EXPIRES" }
        }
        let (expiredStatus, expiredResponse) = try await expiry.value
        #expect(expiredStatus == 408)
        #expect(expiredResponse.stdout == nil)
        #expect(expiredResponse.error?.localizedCaseInsensitiveContains("timed out") == true)
        workspace.refreshApprovals()
        try await wait("resolved timed out snapshot") {
            workspace.review.resolved.contains { $0.command == "echo A2S_POC_EXPIRES" && $0.status == "timed_out" }
        }

        workspace.queryAudit(AuditQuery(host: "poc", search: "A2S_POC_DURING_GAP", decision: "approved"))
        try await wait("filtered audit returns the approving execution once") {
            !workspace.review.auditLoading && workspace.review.audit.count == 1
        }
        let audit = try #require(workspace.review.audit.first)
        #expect(audit.decision == "approved" && audit.executionExitCode == 0)
        let limit = """
        enabled = true
        window_secs = 60
        default_source_per_minute = 1
        default_host_per_minute = 0
        default_tag_per_minute = 0
        """
        try Data(limit.utf8).write(to: settings.directory.appending(path: "execution_limits.toml"), options: .atomic)
        let (limitedStatus, limitedResponse) = try await api.exec("echo A2S_RATE_BLOCKED")
        #expect(limitedStatus == 429)
        #expect(limitedResponse.error?.contains("execution limit exceeded") == true)
        #expect(limitedResponse.stdout == nil)
        try await wait("rate refusal reaches the activity feed") {
            workspace.review.activity.contains {
                if case let .event(event) = $0 { return event.eventType == "limit_rejected" && event.data?.limit == 1 }
                return false
            }
        }
        let hostAlias = "a/b + lost-response"
        var draft = HostDraft(nil)
        draft.profile.name = hostAlias
        draft.profile.host = "127.0.0.1"
        try Data().write(to: root.appending(path: "drop-host-reply"))
        do {
            try await workspace.writeHost(draft.write, revision: workspace.hostRevision)
            Issue.record("The dropped host reply was reported as a successful write.")
        } catch let error as DaemonError {
            #expect(error.kind == .resultUnknown)
            #expect(error.message.contains(hostAlias))
        }
        try await wait("lost PUT response reconciled by alias") {
            workspace.hosts.filter { $0.name == hostAlias }.count == 1
        }
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-host-reply").path))
        #expect(try String(contentsOf: root.appending(path: "host-writes"), encoding: .utf8) == "put\n")
        print("Host smoke: dropped successful PUT /hosts reconciled by alias, exactly one write")
        for (fault, write) in [
            ("key-generate", ManagedKey.Write.generate(.init(name: "lost-generated", comment: nil, algorithm: nil))),
            ("key-import", ManagedKey.Write.copy(.init(sourcePath: root.appending(path: "client").path, name: "lost-copied"))),
        ] {
            try Data().write(to: root.appending(path: "drop-\(fault)"))
            do {
                _ = try await workspace.writeKey(write, revision: workspace.hostRevision)
                Issue.record("The dropped key reply was reported as a successful write.")
            } catch let error as DaemonError {
                #expect(error.kind == .resultUnknown)
                #expect(error.message.contains(write.name))
            }
            let keys = try await workspace.managedKeys(revision: workspace.hostRevision)
            #expect(keys.filter { $0.name == write.name }.count == 1)
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-\(fault)").path))
            #expect(try String(contentsOf: root.appending(path: "\(fault)-requests"), encoding: .utf8) == "write\n")
        }
        for (fault, change) in [
            ("cache-put", Workspace.PassphraseChange.remember(host: "poc", value: UUID().uuidString)),
            ("cache-evict", Workspace.PassphraseChange.forget(host: "poc")),
            ("cache-clear", Workspace.PassphraseChange.clear),
        ] {
            try Data().write(to: root.appending(path: "drop-\(fault)"))
            do {
                try await workspace.changePassphrase(change, revision: workspace.hostRevision)
                Issue.record("The dropped cache reply was reported as a successful write.")
            } catch let error as DaemonError {
                #expect(error.kind == .resultUnknown)
            }
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-\(fault)").path))
            #expect(try String(contentsOf: root.appending(path: "\(fault)-requests"), encoding: .utf8) == "write\n")
        }
        print("Key smoke: dropped generation, copy and all three cache replies remained unknown, with one write each")
        try Data().write(to: root.appending(path: "drop-key-delete"))
        do {
            try await workspace.removeKey("lost-generated", revision: workspace.hostRevision)
            Issue.record("The dropped key deletion reply was reported as a successful write.")
        } catch let error as DaemonError {
            #expect(error.kind == .resultUnknown)
            #expect(error.message.contains("列表中没有「lost-generated」"))
        }
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-key-delete").path))
        #expect(try String(contentsOf: root.appending(path: "key-delete-requests"), encoding: .utf8) == "write\n")
        try await wait("initialized credential view") { workspace.credentials.status?.intent == .initialize }
        workspace.credentials.unlock(.initialize, password: UUID().uuidString)
        try await wait("unlocked credential view") {
            workspace.credentials.status?.unlocked == true && !workspace.credentials.unlocking
        }
        let store = settings.directory.appending(path: "secrets.enc")
        let before = try Data(contentsOf: store)
        try Data().write(to: root.appending(path: "drop-master-change"))
        workspace.credentials.changePassword(UUID().uuidString)
        try await wait("password change outcome reconciled as unknown") {
            workspace.credentials.unlockMessage?.contains("改密结果待确认") == true
                && !workspace.credentials.unlocking
        }
        #expect(workspace.credentials.status?.unlocked == true)
        #expect(try Data(contentsOf: store) != before)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "dropped-master-change").path))
        #expect(try String(contentsOf: root.appending(path: "master-change-requests"), encoding: .utf8) == "write\n")
        print("Management smoke: lost delete reply checked by key name, lost password change remained unknown; each write occurred once")
        print("Review smoke: lost SSE approval recovered once, lost successful write reply reconciled with one POST, gate pause/resume, manual-only policy, live rate limit, approval timeout and filtered audit")
    }

    @MainActor
    private func wait(_ name: String, _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(12)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out waiting for \(name)") }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
