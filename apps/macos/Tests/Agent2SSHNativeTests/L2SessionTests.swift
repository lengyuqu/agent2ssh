import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct L2SessionTests {
    private let revision = UUID()
    private let instance = UUID()
    private let capabilities: Set<String> = ["terminal.local", "terminal.local.environments", "sftp.terminal"]

    private func daemon() throws -> Daemon {
        Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory() + UUID().uuidString,
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50123"
        ]))
    }

    private func connected(_ id: String, terminal: UUID = UUID()) -> String {
        """
        {"type":"connected","target_kind":"local","host":"\(id)","shell":"zsh",
         "terminal_id":"\(terminal)","fingerprint_sha256":null}
        """
    }

    private func accept(_ pane: TerminalSession, _ frame: String) throws {
        pane.handleControl(frame, daemon: try daemon(), revision: revision, capabilities: capabilities)
    }

    @Test func catalogRequiresExplicitInteractiveSupportWithoutBreakingExec() throws {
        let json = """
        {"environments":[
          {"id":"local:dev","valid":true,"available":true,"terminal_available":true,"source":"user"},
          {"id":"local:old","valid":true},
          {"id":"local:exec","valid":true,"available":true,"terminal_available":false,"terminal_problem":"exec only"},
          {"id":"local:missing","available":true,"terminal_available":true},
          {"id":"local:off","valid":true,"terminal_available":true},
          {"id":"local:bad","valid":false,"available":true,"terminal_available":true},
          {"id":"local:cmd","valid":true,"available":true,"terminal_available":true}
        ],"shells":[{"name":"custom","path":"/opt/bin/custom","family":"sh"}]}
        """
        let response = try Daemon.decode(LocalEnvironmentsResponse.self, from: Data(json.utf8))
        let rows = response.environments
        #expect(rows.filter(\.terminalSelectable).map(\.id) == ["local:dev"])
        #expect(rows.dropFirst().allSatisfy { $0.terminalDisabledReason != nil })
        #expect(rows[0].terminalDisabledReason == nil && rows[1].isSelectable && rows[2].isSelectable)
        #expect(rows[2].terminalDisabledReason == "exec only")
        let catalog = LocalEnvironmentCatalog(rows: rows, inventory: response)
        #expect(catalog.environment(id: "local:custom") == nil)
        #expect(AuditTargetMapping.of(host: "local:dev", hosts: [], environments: catalog).target == .namedEnvironment("local:dev"))
        #expect(AuditTargetMapping.of(host: "local:gone", hosts: [], environments: catalog).target == nil)
    }

    @Test func localPathDraftMatchesTheShellAndNeverSubmits() {
        let path = "/tmp/it's a [项目]"
        #expect(FilePath.localInsertion(path, shell: "zsh", changeDirectory: true) == #"cd '/tmp/it'\''s a [项目]'"#)
        #expect(FilePath.localInsertion(path, shell: "pwsh", changeDirectory: true)
                == "Set-Location -LiteralPath '/tmp/it''s a [项目]'")
        #expect(FilePath.localInsertion(path + "\n", shell: "sh", changeDirectory: false) == nil)
    }

    @Test func explicitDirectoryRequiresCapabilityAndNeverEntersTheURL() throws {
        let folder = "/tmp/开发 空间/it's here"
        var request = URLRequest(url: URL(string: "http://127.0.0.1:50123")!)
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        func handshake(_ caps: Set<String>, _ path: String) throws -> URLRequest {
            let health = Health(ok: true, version: "0.7.0", pid: 1, configDir: NSTemporaryDirectory(),
                                capabilities: Array(caps), revision: revision, instanceId: instance.uuidString)
            return try Daemon.localTerminalHandshake(request, health: health, revision: revision,
                                                      environmentID: "local:dev", startDirectory: path)
        }
        let newer = capabilities.union(["terminal.local.start_directory"])
        #expect(throws: (any Error).self) { try handshake(capabilities, folder) }
        #expect(throws: (any Error).self) { try handshake(newer, "../folder") }
        let result = try handshake(newer, folder)
        #expect(result.url?.query == "host=local%3Adev")
        #expect(result.value(forHTTPHeaderField: "X-Agent2SSH-Local-Directory") == Data(folder.utf8).base64EncodedString())
        let pane = TerminalSession(target: .namedEnvironment("local:dev"), number: 1)
        try accept(pane, connected("local:dev").replacingOccurrences(of: "null}", with: "null,\"start_directory\":\"/tmp\"}"))
        #expect(pane.initialLocalDirectory?.path == "/tmp" && pane.localDirectoryHint == nil)
        let dir = FileManager.default.temporaryDirectory
        pane.receiveOutput(Data("\u{1b}]7;\(dir.absoluteString)\u{7}".utf8))
        #expect(pane.initialLocalDirectory?.path == dir.path)
        pane.close()
        #expect(pane.initialLocalDirectory == nil)
    }

    @Test func namedHandshakeBindsInstanceAndEncodesOnlyOneFullID() throws {
        let health = Health(ok: true, version: "0.7.0", pid: 1, configDir: NSTemporaryDirectory(),
                            capabilities: Array(capabilities), revision: revision, instanceId: instance.uuidString)
        let old = Health(ok: true, version: "0.7.0", pid: 1, configDir: NSTemporaryDirectory(),
                         capabilities: ["terminal.local"], revision: revision, instanceId: instance.uuidString)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:50123")!)
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        let result = try Daemon.localTerminalHandshake(request, health: health, revision: revision, environmentID: "local:py-ml")
        #expect(result.url?.absoluteString == "ws://127.0.0.1:50123/local-terminal?host=local%3Apy-ml")
        #expect(result.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(result.value(forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance") == instance.uuidString)
        #expect(try Daemon.localTerminalHandshake(request, health: old, revision: revision).url?.query == "host=local")
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(request, health: old, revision: revision, environmentID: "local:zsh")
        }
        for id in ["", "local:", "local::x", "local:Dev", "local:cmd", "local:wsl", "local:dash",
                   "local:docker", "local:docker:db", "local:zsh&host=local", "local%3Adev", "local:-x"] {
            #expect(throws: DaemonError.self) {
                try Daemon.localTerminalHandshake(request, health: health, revision: revision, environmentID: id)
            }
        }
        for key in ["X-Agent2SSH-Terminal-Route", "X-Agent2SSH-Container-Target", "X-Agent2SSH-Workflow-Instance"] {
            var stale = request
            stale.setValue(UUID().uuidString, forHTTPHeaderField: key)
            #expect(throws: DaemonError.self) {
                try Daemon.localTerminalHandshake(stale, health: health, revision: revision, environmentID: "local:sh")
            }
        }
        request.url = URL(string: "http://127.0.0.1:50123/?host=local")
        #expect(throws: DaemonError.self) {
            try Daemon.localTerminalHandshake(request, health: health, revision: revision, environmentID: "local:sh")
        }
    }

    @Test func failedInitializationOrWrongTargetCannotAcceptLateConnected() throws {
        let valid = connected("local:dev")
        for frame in [
            #"{"type":"error","error":"initialization failed"}"#, connected("local"), connected("local:other"),
            valid.replacingOccurrences(of: "null", with: #""ssh-key""#),
            valid.replacingOccurrences(of: "zsh", with: "/bin/zsh")
        ] {
            let pane = TerminalSession(target: .namedEnvironment("local:dev"), number: 1)
            try accept(pane, frame)
            try accept(pane, valid)
            #expect(pane.isClosed && pane.error != nil && pane.terminalId == nil && pane.shell == nil)
        }
        let ssh = TerminalSession(profile: Host(name: "local:dev", host: "example.test"), number: 1)
        try accept(ssh, valid)
        #expect(ssh.isClosed && ssh.terminalId == nil && ssh.files.sessionID == nil)
    }

    @Test func sameShellAndSameAliasRemainDistinctAcrossSplitAndRecovery() throws {
        let tabs = TerminalTabs()
        tabs.viewport = CGSize(width: 1600, height: 900)
        let profile = Agent2SSHNative.Host(name: "local:dev", host: "example.test")
        let ssh = tabs.insert(profile)
        let first = try #require(tabs.openLocal(environmentID: "local:dev"))
        try accept(first, connected(first.host))
        let second = try #require(tabs.openLocal(split: .right))
        try accept(second, connected(second.host))
        let other = try #require(tabs.openLocal(environmentID: "local:qa", split: .below))
        try accept(other, connected(other.host))
        let container = TerminalSession(target: .container(profile), number: 1)
        #expect(!container.isLocalShell && container.sshHost == nil && container.localEnvironmentID == nil)
        #expect(ssh.localEnvironmentID == nil && ssh.displayHost == "SSH · local:dev")
        #expect(ssh.executionTarget == .unselected && tabs.existing(for: profile) === ssh)
        #expect(first.localEnvironmentID == "local:dev" && first.executionTarget == .namedEnvironment("local:dev"))
        #expect(first.terminalId != second.terminalId && first.number != second.number)
        #expect(second.host == first.host && second.title != first.title && second.files !== first.files)
        #expect(first.shell == other.shell && first.displayHost != other.displayHost)
        #expect(other.displayHost.contains("local:qa") && other.files.sessionID == nil)
        let draft = try #require(tabs.workDraft())
        let body = try JSONEncoder().encode(draft)
        #expect(!String(decoding: body, as: UTF8.self).contains("zsh"))
        let restored = TerminalTabs()
        #expect(try restored.restoreWorkDraft(JSONDecoder().decode(TerminalWorkDraft.self, from: body)))
        #expect(restored.sessions.allSatisfy { $0.isClosed && $0.terminalId == nil })
        #expect(restored.sessions.first?.sshHost == "local:dev")
        let old = try #require(restored.current)
        #expect(old.localEnvironmentID == "local:qa")
        #expect(restored.openLocal(environmentID: "local", reopening: old) == nil)
        let reopened = try #require(restored.openLocal(reopening: old))
        #expect(reopened.isOpening && reopened.id != old.id && reopened.localEnvironmentID == "local:qa")
        var invalid = draft
        invalid.tabs[1].panes[0].host = "local:"
        #expect(throws: FileDraftRecoveryError.self) { try invalid.validate() }
        invalid = draft
        invalid.tabs[1].panes[0].route = "ssh"
        #expect(throws: FileDraftRecoveryError.self) { try invalid.validate() }
        container.close()
        tabs.endAll()
        restored.endAll()
    }

    @Test func broadcastSnippetAndAuditFreezeOnlyTheConnectedPane() throws {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: capabilities, recoveryIdentity: (NSTemporaryDirectory(), instance.uuidString))
        let pane = try #require(workspace.tabs.openLocal(environmentID: "local:dev"))
        let terminal = UUID()
        #expect(workspace.broadcastCandidates().isEmpty)
        let text = try #require(SnippetInsertion.prepare("pwd"))
        #expect(pane.insertSnippet(text, pageDisplayed: true) == .notConnected)
        try accept(pane, connected(pane.host, terminal: terminal))
        let plan = try #require(workspace.planSnippet(Snippet(name: "test", command: "pwd", description: nil),
                                                      from: .systemMenu, pageDisplayed: true))
        let audit = workspace.beginAuditInsertion(pane: pane, command: "pwd", entryId: "fixture")
        #expect(audit.host == "local:dev" && audit.terminalId == terminal.uuidString)
        #expect(plan.target == pane.id && plan.host?.contains("local:dev") == true)
        let next = try #require(workspace.tabs.openLocal(environmentID: "local:qa", split: .right))
        let candidate = try #require(workspace.broadcastCandidates().first)
        #expect(candidate.host == "local:dev" && candidate.tabTitle.contains("local:dev"))
        #expect(candidate.terminalId == terminal.uuidString && next.isOpening)
        #expect(workspace.deliverSnippet(plan, pageDisplayed: true) == .targetChanged)
        pane.close()
        #expect(workspace.broadcastCandidates().isEmpty)
        #expect(workspace.auditInsertionInvalidity(audit, generation: audit.generation) == .paneClosed)
        workspace.tabs.endAll()
    }

    @Test func directoryReportsAreLocalCurrentAndRevocable() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appending(path: "L2 中 \(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: dir) }
        let path = dir.path(percentEncoded: true)
        let pane = TerminalSession(target: .namedEnvironment("local:dev"), number: 1)
        func send(_ text: String) { pane.receiveOutput(Data(text.utf8)) }
        send("\u{1b}]7;file://\(path)\u{7}")
        try accept(pane, connected(pane.host))
        #expect(pane.localDirectoryHint == nil)
        send("\u{1b}]7;file://localhost")
        send("\(path)\u{1b}")
        #expect(pane.localDirectoryHint == nil)
        send("\\")
        #expect(pane.localDirectoryHint?.path == dir.path)
        send("\u{1b}]7;file://remote.invalid\(path)\u{7}")
        #expect(pane.localDirectoryHint == nil && pane.cwd == dir.path(percentEncoded: false))
        for invalid in ["file://localhost:\(path)", "https://localhost\(path)", "file:///%GG",
                        "file://localhost\(path)?query", "file://user@localhost\(path)", "file://\(path)missing"] {
            send("\u{1b}]7;file://\(path)\u{7}")
            #expect(pane.localDirectoryHint?.path == dir.path)
            send("\u{1b}]7;\(invalid)\u{7}")
            #expect(pane.localDirectoryHint == nil)
        }
        send("\u{1b}]7;file://\(ProcessInfo.processInfo.hostName)\(path)\u{7}")
        #expect(pane.localDirectoryHint?.path == dir.path)
        try files.removeItem(at: dir)
        #expect(pane.localDirectoryHint == nil)
        send("\u{1b}]7;file:///tmp\u{7}")
        pane.close()
        #expect(pane.localDirectoryHint == nil)
        let ssh = TerminalSession(profile: Host(name: "local:dev", host: "example.test"), number: 1)
        try accept(ssh, #"{"type":"connected","terminal_id":"ssh"}"#)
        ssh.receiveOutput(Data("\u{1b}]7;file:///tmp\u{7}".utf8))
        #expect(ssh.cwd == "/tmp" && ssh.localDirectoryHint == nil)
        ssh.close()
    }
}
