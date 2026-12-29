import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct LocalTerminalTests {
    private let instance = UUID()
    private let revision = UUID()

    private func daemon() throws -> Daemon {
        Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory(),
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50123"
        ]))
    }

    private func connected(_ id: UUID, shell: String = "zsh", recording: String? = nil) -> String {
        let value = recording.map { "\"\($0)\"" } ?? "null"
        return """
        {"type":"connected","target_kind":"local","host":"local","shell":"\(shell)",
         "terminal_id":"\(id)","recording_id":\(value)}
        """
    }

    @Test func recordingTargetUsesShellMetadataAndKeepsLegacyAliases() throws {
        func info(_ host: String, shell: String?) throws -> RecordingInfo {
            var row: [String: Any] = ["host": host, "id": UUID().uuidString,
                                      "createdAt": "2026-12-29T09:00:00Z", "durationSeconds": 3,
                                      "sizeBytes": 240, "width": 80, "height": 24]
            row["localShell"] = shell
            return try Daemon.decode(RecordingInfo.self, from: JSONSerialization.data(withJSONObject: row))
        }
        #expect(try info("local", shell: "zsh").targetLabel == L("本机终端") + " · zsh")
        #expect(try info("local:dev", shell: "zsh").targetLabel == L("本机终端") + " · local:dev · zsh")
        #expect(try info("local:dev", shell: nil).targetLabel == "local:dev")
        #expect(try info("local", shell: nil).targetLabel == "local")
        #expect(try info("local", shell: "").targetLabel == "local")
        #expect(try info("other", shell: "zsh").targetLabel == "other")
    }

    @Test func localHandshakeIsBoundAndNeverSentToSSHOrARegistration() throws {
        var health = Health(ok: true, version: "0.6.0", pid: 1, configDir: "/tmp",
                            capabilities: ["terminal.local"], revision: revision, instanceId: instance.uuidString)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:50123")!)
        request.setValue("Bearer test", forHTTPHeaderField: "Authorization")
        let handshake = try Daemon.localTerminalHandshake(request, health: health, revision: revision)
        #expect(handshake.url?.absoluteString == "ws://127.0.0.1:50123/local-terminal?host=local")
        #expect(handshake.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(handshake.value(forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance") == instance.uuidString)
        #expect(handshake.value(forHTTPHeaderField: "X-Agent2SSH-Terminal-Route") == nil)
        #expect(handshake.value(forHTTPHeaderField: "X-Agent2SSH-Container-Target") == nil)
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(request, health: health, revision: UUID())
        }
        var remote = request
        remote.url?.append(path: "remote-workflow/registered")
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(remote, health: health, revision: revision)
        }
        health.instanceId = "not-a-uuid"
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(request, health: health, revision: revision)
        }
        let old = Health(ok: true, version: "0.6.0", pid: 1, configDir: "/tmp",
                         capabilities: ["terminal.bound_route"], revision: revision, instanceId: instance.uuidString)
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(request, health: old, revision: revision)
        }
    }

    @Test func localConnectionBindsRecordingButNeverCreatesSSHFileAttachment() throws {
        let session = TerminalSession(target: .local, number: 1)
        let daemon = try daemon()
        let id = UUID()
        let recording = UUID().uuidString
        let capabilities: Set<String> = ["terminal.local", "sftp.terminal"]
        #expect(session.localEnvironmentID == "local" && session.executionTarget == .local)
        #expect(session.isOpening && !session.isAttached)
        session.handleControl(connected(id, recording: recording), daemon: daemon, revision: revision,
                              capabilities: capabilities)
        #expect(session.isAttached && session.terminalId == id.uuidString)
        #expect(session.recordingId == recording && session.shell == "zsh")
        #expect(session.accessibilityTitle == L("本机") + " · zsh")
        #expect(session.files.sessionID == nil && !session.canUseFiles)
        #expect(session.fileAvailability(serviceAvailable: true, declaresFiles: true, allowsFiles: true) == .localShell)
        session.handleControl(#"{"type":"error","error":"rejected"}"#, daemon: daemon, revision: revision,
                              capabilities: capabilities)
        #expect(session.isAttached && session.error == "rejected" && session.connectionFailure == nil)
        session.handleControl(connected(UUID(), shell: "sh"), daemon: daemon, revision: revision,
                              capabilities: capabilities)
        #expect(session.terminalId == id.uuidString && session.shell == "zsh")
        session.handleControl(#"{"type":"shutdown"}"#, daemon: daemon, revision: revision, capabilities: capabilities)
        #expect(!session.isAttached)
        session.close()
        session.handleControl(connected(UUID()), daemon: daemon, revision: revision, capabilities: capabilities)
        #expect(session.isClosed && session.terminalId == id.uuidString)
    }

    @Test func wrongTargetOrMissingIdentityCannotOpenLocalPane() throws {
        let daemon = try daemon()
        let valid = connected(UUID())
        for frame in [
            valid.replacingOccurrences(of: #""target_kind":"local""#, with: #""target_kind":"ssh""#),
            valid.replacingOccurrences(of: #""host":"local""#, with: #""host":"Local""#),
            connected(UUID(), shell: ""),
            #"{"type":"connected","host":"local","target_kind":"local","shell":"bash"}"#
        ] {
            let pane = TerminalSession(target: .local, number: 1)
            pane.handleControl(frame, daemon: daemon, revision: revision, capabilities: ["terminal.local"])
            #expect(pane.isClosed && pane.terminalId == nil && pane.error != nil)
            #expect(pane.connectionFailure == nil)
        }
    }

    @Test func sameNameDoesNotRetargetSelectionSplitOrRecovery() throws {
        let workspace = Workspace()
        let tabs = workspace.tabs
        let host = Agent2SSHNative.Host(name: "local", host: "192.0.2.1")
        workspace.hosts = [host]
        let ssh = tabs.insert(host)
        workspace.selectLocalTerminalRow()
        #expect(workspace.selected == nil && workspace.localTerminalSelected)
        #expect(workspace.terminal === ssh && workspace.hosts == [host])
        let local = try #require(tabs.openLocal(split: .right))
        let daemon = try daemon()
        local.handleControl(connected(UUID()), daemon: daemon, revision: revision, capabilities: ["terminal.local"])
        #expect(local.recordingId == nil)
        #expect(!local.matches(host) && local.sshHost == nil)
        #expect(ssh.matches(host) && ssh.title == "SSH · local")
        #expect(tabs.existing(for: host) === ssh && ssh.number != local.number)
        #expect(tabs.current === local && tabs.sessions.count == 2)
        #expect(ModuleNavigationScope(workspace, pane: local).host == nil)
        let draft = try #require(tabs.workDraft())
        let encoded = try JSONEncoder().encode(draft)
        let restored = TerminalTabs()
        let decoded = try JSONDecoder().decode(TerminalWorkDraft.self, from: encoded)
        #expect(restored.restoreWorkDraft(decoded))
        let old = try #require(restored.current)
        #expect(old.isLocalShell && old.isClosed && old.terminalId == nil)
        #expect(restored.sessions.first?.sshHost == "local")
        let reopened = try #require(restored.openLocal(reopening: old))
        #expect(reopened.id != old.id && reopened.isOpening && reopened.terminalId == nil)
        #expect(restored.sessions.count == 2 && restored.current === reopened)
        #expect(restored.openLocal(reopening: old) == nil)
        workspace.selectTerminal(ssh)
        #expect(!workspace.localTerminalSelected && workspace.selected == host.name)
        tabs.endAll()
        restored.endAll()
    }

    @Test func auditOpenIsAnOperationAndARealExecWithTheSameTextIsStillReplayable() throws {
        func row(action: String, outcome: String, command: String) throws -> AuditEntry {
            let payload: [String: Any] = [
                "id": UUID().uuidString, "ts": APITime.string(.now), "host": "local",
                "command": command, "duration_ms": 0, "risk_level": "low", "action": action,
                "outcome": outcome, "change_id": UUID().uuidString, "exit_code": 0
            ]
            return try Daemon.decode(AuditEntry.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        let workspace = Workspace()
        workspace.hosts = [Agent2SSHNative.Host(name: "local", host: "192.0.2.1")]
        for outcome in ["success", "error"] {
            let opened = try row(action: "terminal_open", outcome: outcome, command: "terminal_open")
            #expect(opened.terminalOpen && !opened.terminalInput && opened.result == outcome)
            #expect(opened.executionExitCode == nil)
            #expect(!AuditReplay.of(opened).isReplayable)
            #expect(workspace.prepareAuditQuickTerminal(opened) == nil)
        }
        let real = try row(action: "exec", outcome: "success", command: "terminal_open")
        #expect(AuditReplay.of(real).insertableText == "terminal_open")
        #expect(real.executionExitCode == 0)
        let legacy = try row(action: "exec", outcome: "success", command: "terminal command pwd")
        #expect(legacy.terminalInput && !AuditReplay.of(legacy).isReplayable)
    }

    @Test func snippetAndAuditCannotCrossToAReplacementPane() throws {
        let workspace = Workspace()
        let pane = try #require(workspace.tabs.openLocal())
        pane.handleControl(connected(UUID()), daemon: try daemon(), revision: revision, capabilities: ["terminal.local"])
        let snippet = Snippet(name: "test", command: "pwd\n", description: nil)
        let plan = try #require(workspace.planSnippet(snippet, from: .systemMenu, pageDisplayed: true))
        #expect(plan.insertion.text == "pwd" && plan.target == pane.id)
        let audit = workspace.beginAuditInsertion(pane: pane, command: "pwd", entryId: "test")
        pane.close()
        let next = try #require(workspace.tabs.openLocal(reopening: pane))
        #expect(workspace.deliverSnippet(plan, pageDisplayed: true) == .targetClosed)
        #expect(workspace.auditInsertionInvalidity(audit, generation: audit.generation) == .paneGone)
        #expect(next.isOpening && next.terminalId == nil)
        workspace.tabs.endAll()
    }
}
