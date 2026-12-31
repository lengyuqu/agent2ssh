import Darwin
import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite(.serialized)
struct HostPrivilegeLiveTests {
    private nonisolated static let environment = ProcessInfo.processInfo.environment
    private nonisolated static let candidate = environment["AGENT2SSH_AUTH13_DAEMON_BIN"]
    private nonisolated static let legacy = environment["AGENT2SSH_AUTH13_LEGACY_DAEMON_BIN"]
    private static let login = "auth13-fixture-login-password"
    private static let passphrase = "auth13-fixture-key-passphrase"
    private static let firstSu = "auth13-fixture-first-su"
    private static let secondSu = "auth13-fixture-second-su"

    @Test(.enabled(if: candidate != nil, "Requires the AUTH-13 daemon binary"))
    func liveWorkspaceWritesDualCredentialsAndReconcilesTheOriginalInstance() async throws {
        let fixture = try TestDaemon(path: #require(Self.candidate))
        defer { fixture.close() }
        try await fixture.start()
        let workspace = try await fixture.workspace()
        defer { workspace.stop() }
        let scope = try #require(workspace.privilegeHostScope)
        let adapter = try #require(workspace.privilegeHostAdapter)
        #expect(adapter is LocalHostPrivilegeAdapter)
        try await assertOrdinaryService(workspace, fixture: fixture, advertisesProtocol: true)

        let keepOnly = Host(name: "keep-only", host: "fixture.invalid", group: "default")
        try await adapter.write(HostWrite(original: nil, profile: keepOnly, password: nil, passphrase: nil),
                                plan: .create(.keep), replacement: nil, in: scope)
        #expect(try await adapter.state(for: keepOnly, in: scope).suPassword == .notConfigured)

        let profile = Host(name: "dual-credentials", host: "fixture.invalid", user: "fixture",
                           keyPath: "/auth13-fixture/id_ed25519", group: "default")
        let create = HostWrite(original: nil, profile: profile, password: Self.login, passphrase: Self.passphrase)
        try await adapter.write(create, plan: .create(.replace), replacement: .init(value: Self.firstSu), in: scope)
        let initial = try #require(try await workspace.reloadEditedHost(profile.name, revision: scope.revision))
        #expect(initial.keyPath == profile.keyPath)
        let first = try await adapter.state(for: initial, in: scope)
        #expect(first.suPassword == .configured)
        let initialRefs = try fixture.storedReferences(for: initial.name)
        #expect(initialRefs.login != nil && initialRefs.passphrase != nil && initialRefs.su != nil)

        await #expect(throws: HostPrivilegeWriteIssue.conflict) {
            try await adapter.write(create, plan: .create(.keep), replacement: nil, in: scope)
        }
        var edited = initial
        edited.role = "keep both credentials"
        let keep = HostWrite(original: initial, profile: edited, password: nil, passphrase: nil)
        try await adapter.write(keep, plan: update(.keep, from: first), replacement: nil, in: scope)
        let current = try #require(try await workspace.reloadEditedHost(initial.name, revision: scope.revision))
        #expect(current.role == edited.role)
        #expect(try fixture.storedReferences(for: current.name) == initialRefs)
        let kept = try await adapter.state(for: current, in: scope)

        // Credential-only replacement leaves the redacted profile unchanged.
        // Two clients offering the same revision can therefore only win once
        // because the credential revision participates in every update.
        let writer = HostWrite(original: current, profile: current, password: nil, passphrase: nil)
        let writerOne = Task { @MainActor in
            await replace(adapter, write: writer, state: kept, value: Self.secondSu, scope: scope)
        }
        let writerTwo = Task { @MainActor in
            await replace(adapter, write: writer, state: kept, value: Self.secondSu, scope: scope)
        }
        let results = await [writerOne.value, writerTwo.value]
        #expect(results.filter { $0 == nil }.count == 1)
        #expect(results.filter { $0 == .conflict }.count == 1)
        await #expect(throws: HostPrivilegeWriteIssue.conflict) {
            try await adapter.write(writer, plan: update(.keep, from: kept), replacement: nil, in: scope)
        }
        let replaced = try await adapter.state(for: current, in: scope)
        #expect(replaced.suPassword == .configured)
        #expect(replaced.revision != kept.revision)
        let replacedRefs = try fixture.storedReferences(for: current.name)
        #expect(replacedRefs.login == initialRefs.login && replacedRefs.passphrase == initialRefs.passphrase)
        #expect(replacedRefs.su != nil && replacedRefs.su != initialRefs.su)

        var renamed = current
        renamed.name = "renamed-credentials"
        try await adapter.write(HostWrite(original: current, profile: renamed, password: nil, passphrase: nil),
                                plan: update(.keep, from: replaced), replacement: nil, in: scope)
        #expect(try await workspace.reloadEditedHost(current.name, revision: scope.revision) == nil)
        let renamedHost = try #require(try await workspace.reloadEditedHost(renamed.name, revision: scope.revision))
        let moved = try await adapter.state(for: renamedHost, in: scope)
        #expect(moved.suPassword == .configured)
        let renamedRefs = try fixture.storedReferences(for: renamedHost.name)
        #expect(renamedRefs.login != nil && renamedRefs.passphrase != nil && renamedRefs.su != nil)
        await #expect(throws: HostPrivilegeWriteIssue.conflict) {
            try await adapter.write(writer, plan: update(.clear, from: replaced), replacement: nil, in: scope)
        }
        var retargeted = renamedHost
        retargeted.host = "new.fixture.invalid"
        try await adapter.write(HostWrite(original: renamedHost, profile: retargeted, password: nil, passphrase: nil),
                                plan: update(.keep, from: moved), replacement: nil, in: scope)
        let finalHost = try #require(try await workspace.reloadEditedHost(retargeted.name, revision: scope.revision))
        let priorBinding = try await adapter.state(for: finalHost, in: scope)
        #expect(priorBinding.suPassword == .unavailable)
        var draft = HostDraft(finalHost)
        draft.suPasswordChange = .clear
        let clear = try #require(draft.privilegeWrite(for: priorBinding))
        try await adapter.write(draft.write, plan: clear.0, replacement: clear.1, in: scope)
        let finalWrite = HostWrite(original: finalHost, profile: finalHost, password: nil, passphrase: nil)
        #expect(try await adapter.state(for: finalHost, in: scope).suPassword == .notConfigured)
        let afterClear = try fixture.storedReferences(for: finalHost.name)
        #expect(afterClear.login == renamedRefs.login && afterClear.passphrase == renamedRefs.passphrase)
        #expect(afterClear.su == nil)

        // Simulate selecting the registered-service workspace while this
        // window still holds the real local daemon's scope and adapter.
        let remote = Workspace()
        remote.seedForTest(capabilities: [PrivilegeCapability.hosts, "hosts.write", "remote.workflow.private_management"],
                           recoveryIdentity: ("fixture", UUID().uuidString))
        remote.seedRegisteredPresentationForTest(alias: "registered-fixture", workflow: workspace.remoteWorkflow,
                                                 settingsAllowed: true, trustedTransport: true)
        #expect(remote.privilegeHostScope == nil)
        #expect(workspace.privilegeHostScope == nil)
        await #expect(throws: HostPrivilegeWriteIssue.rejected) {
            try await adapter.write(finalWrite, plan: update(.keep, from: moved), replacement: nil, in: scope)
        }
        workspace.remoteWorkflow.seedActiveForTest(nil)

        fixture.stop()
        await #expect(throws: HostPrivilegeWriteIssue.rejected) {
            try await adapter.write(finalWrite, plan: update(.keep, from: moved), replacement: nil, in: scope)
        }
        try await fixture.start()
        let rebound = try await fixture.workspace()
        defer { rebound.stop() }
        let reboundScope = try #require(rebound.privilegeHostScope)
        #expect(reboundScope.daemonInstanceID != scope.daemonInstanceID)
        let reboundAdapter = try #require(rebound.privilegeHostAdapter)
        await #expect(throws: HostPrivilegeWriteIssue.rejected) {
            _ = try await reboundAdapter.state(for: finalHost, in: scope)
        }
        #expect(try await reboundAdapter.state(for: finalHost, in: reboundScope).suPassword == .notConfigured)
        try fixture.assertNoCredentialMaterialOnDisk([Self.login, Self.passphrase, Self.firstSu, Self.secondSu])
    }

    @Test(.enabled(if: legacy != nil, "Requires the actual pre-AUTH-13 daemon"))
    func actualLegacyDaemonKeepsOrdinaryHostEditsAndCommands() async throws {
        let fixture = try TestDaemon(path: #require(Self.legacy))
        defer { fixture.close() }
        try await fixture.start()
        let workspace = try await fixture.workspace()
        defer { workspace.stop() }
        #expect(workspace.privilegeHostScope == nil)
        #expect(workspace.canWriteHosts)
        let profile = Host(name: "legacy-host", host: "old.fixture.invalid", group: "default")
        try await workspace.writeHost(HostWrite(original: nil, profile: profile, password: nil, passphrase: nil),
                                      revision: workspace.hostRevision)
        let saved = try #require(try await workspace.reloadEditedHost(profile.name, revision: workspace.hostRevision))
        var edited = saved
        edited.role = "legacy keep"
        try await workspace.writeHost(HostWrite(original: saved, profile: edited, password: nil, passphrase: nil),
                                      revision: workspace.hostRevision)
        #expect(try await workspace.reloadEditedHost(saved.name, revision: workspace.hostRevision)?.role == edited.role)
        try await assertOrdinaryService(workspace, fixture: fixture, advertisesProtocol: false)
    }

    @Test(.enabled(if: candidate != nil, "Requires the AUTH-13 daemon binary"))
    func droppedWriteReplyCanOnlyBeReconciledByReadingTheCommittedHost() async throws {
        let fixture = try TestDaemon(path: #require(Self.candidate))
        defer { fixture.close() }
        try await fixture.start()
        let direct = try await fixture.workspace()
        defer { direct.stop() }
        let directScope = try #require(direct.privilegeHostScope)
        let initial = Host(name: "lost-write", host: "fixture.invalid", group: "default")
        let originalWrite = HostWrite(original: nil, profile: initial, password: nil, passphrase: nil)
        try await #require(direct.privilegeHostAdapter)
            .write(originalWrite, plan: .create(.keep), replacement: nil, in: directScope)
        let profile = try #require(try await direct.reloadEditedHost(initial.name, revision: directScope.revision))
        let fault = try await fixture.dropWriteReplies()
        let workspace = try await fixture.workspace(address: fault.address)
        defer { workspace.stop() }
        let scope = try #require(workspace.privilegeHostScope)
        let adapter = try #require(workspace.privilegeHostAdapter)
        let original = try await adapter.state(for: profile, in: scope)
        let replacement = HostWrite(original: profile, profile: profile, password: nil, passphrase: nil)
        let replaced = await workspace.saveHostPrivilege(replacement, plan: update(.replace, from: original),
                                                         replacement: .init(value: Self.firstSu), in: scope)
        guard case .unconfirmed(let observations) = replaced else {
            Issue.record("A committed su-only edit with a lost reply must stay unconfirmed")
            return
        }
        #expect(observations == [.init(host: profile.name, profilePresent: true, suPassword: .configured)])
        #expect(try String(contentsOf: fault.receipts, encoding: .utf8) == "200\n")

        let configured = try await adapter.state(for: profile, in: scope)
        var renamed = profile
        renamed.name = "lost-write-renamed"
        let rename = HostWrite(original: profile, profile: renamed, password: nil, passphrase: nil)
        let renameResult = await workspace.saveHostPrivilege(rename, plan: update(.keep, from: configured),
                                                             replacement: nil, in: scope)
        guard case .unconfirmed(let aliases) = renameResult else {
            Issue.record("A committed rename with a 503 reply must stay unconfirmed")
            return
        }
        #expect(aliases == [.init(host: profile.name, profilePresent: false, suPassword: nil),
                            .init(host: renamed.name, profilePresent: true, suPassword: .configured)])
        #expect(try String(contentsOf: fault.receipts, encoding: .utf8) == "200\n200\n")

        let current = try #require(try await direct.reloadEditedHost(renamed.name, revision: directScope.revision))
        let currentState = try await adapter.state(for: current, in: scope)
        let keep = HostWrite(original: current, profile: current, password: nil, passphrase: nil)
        let stale = await workspace.saveHostPrivilege(keep, plan: update(.keep, from: currentState),
                                                      replacement: nil, in: scope)
        guard case .refused(.bindingChanged) = stale else {
            Issue.record("The daemon's instance-mismatch reply must stay separate from a host revision conflict")
            return
        }
        #expect(try String(contentsOf: fault.receipts, encoding: .utf8) == "200\n200\n409\n")
        try fixture.assertNoCredentialMaterialOnDisk([Self.firstSu])
    }

    private func assertOrdinaryService(_ workspace: Workspace, fixture: TestDaemon, advertisesProtocol: Bool) async throws {
        let health = try await fixture.health()
        #expect(health.supports(PrivilegeCapability.execute) == advertisesProtocol)
        #expect(health.privilegeMethods == (advertisesProtocol ? ["sudo", "su"] : nil))
        #expect(!health.supports(PrivilegeCapability.prompts))
        #expect(!health.supports("terminal.credential_use.v1"))
        #expect(workspace.privilegeTaskScope == nil)
        let (daemon, revision) = try workspace.managementService(true, revision: workspace.hostRevision)
        let result = try await daemon.post(ExecResult.self, "/local-exec",
                                           body: ExecutionRequest(host: "local", command: "printf auth13-local"),
                                           revision: revision)
        #expect(result.host == "local")
        #expect(result.exitCode == 0)
        #expect(result.stdout == "auth13-local")
    }

    private func update(_ action: HostPrivilegeUpdate.Action, from state: HostPrivilegeState) -> HostPrivilegeWritePlan {
        .update(.init(expectedRevision: state.revision, suPassword: action))
    }

    private func replace(_ adapter: any HostPrivilegeAdapter, write: HostWrite, state: HostPrivilegeState,
                         value: String, scope: PrivilegeDesktopScope) async -> HostPrivilegeWriteIssue? {
        do {
            try await adapter.write(write, plan: update(.replace, from: state), replacement: .init(value: value), in: scope)
            return nil
        } catch {
            return error
        }
    }

    @Test(.enabled(if: environment["AGENT2SSH_HM_MAC_LIVE"] == "1", "Requires a host-context daemon"))
    func hostContextLivePreservesDraftsAndSharesHistoryAcrossClients() async throws {
        let fixture = try TestDaemon(path: #require(Self.candidate))
        defer { fixture.close() }
        try await fixture.start()
        let setup = try await fixture.workspace()
        defer { setup.stop() }
        let privilege = try #require(setup.privilegeHostAdapter)
        let scope = try #require(setup.privilegeHostScope)
        for (name, user) in [("shared-a", "fixture-a"), ("shared-b", "fixture-b")] {
            let host = Host(name: name, host: "fixture.invalid", user: user)
            try await privilege.write(.init(original: nil, profile: host, password: nil, passphrase: nil),
                                      plan: .create(.keep), replacement: nil, in: scope)
        }

        let first = try await fixture.workspace()
        defer { first.stop() }
        let second = try await fixture.workspace()
        defer { second.stop() }
        let firstScope = try #require(first.hostContextScope)
        let secondScope = try #require(second.hostContextScope)
        let a = try #require(first.hostContextAPI(for: firstScope))
        let b = try #require(second.hostContextAPI(for: secondScope))
        let names = ["shared-a", "shared-b"]
        let summaries = try await a.summaries(names)
        #expect(Set(summaries.hosts.map(\.host)) == Set(names))
        #expect(summaries.hosts.allSatisfy { $0.profile?.sudo == .unknown && $0.memory?.count == 0 })

        let model = HostContextModel(host: names[0], api: a)
        await model.load(.profile)
        let base = try #require(model.profileDraft?.base)
        let binding = try #require(model.binding)
        model.profileDraft?.su = .available
        let competing = try await b.patch(.init(host: names[0], binding: binding, expectedRevision: base.revision,
                                               requestId: "mac-competing-profile", patch: .init(sudo: .available, su: nil)))
        let receipt = try await a.receipt(names[0], operation: .profilePatch, requestId: "mac-competing-profile")
        #expect(receipt.revision == competing.receipt.revision)
        await model.saveProfile()
        #expect(model.issue?.code == "revision_conflict")
        #expect(model.profileDraft?.su == .available)
        await model.refresh(.profile)
        #expect(model.currentProfile?.sudo == .available)
        model.adoptProfileRevision()
        await model.saveProfile()
        let sharedProfile = try await b.info(names[0])
        #expect(sharedProfile.profile?.sudo == .available && sharedProfile.profile?.su == .available)
        let other = try await b.info(names[1])
        #expect(other.binding != binding)
        #expect(other.profile?.su == .unknown)

        let body = "# 共享记忆\n\n合成第一行\n合成第二行\n"
        model.newEntry()
        model.draft?.content = .init(title: "实测条目", body: body, tags: ["fixture"])
        await model.writeMemory(.create)
        let entry = try #require(model.draft?.entry)
        let crossRead = try await b.read(names[0], binding: binding, entryId: entry.entryId)
        #expect(crossRead.body == body)
        let unrelated = try await b.search(names[1], binding: other.binding, query: "", archived: false, cursor: nil)
        #expect(unrelated.entries.isEmpty)

        let draftBody = body + "本地新增内容\n"
        model.draft?.content.body = draftBody
        _ = try await b.write(.init(action: .replace, host: names[0], binding: binding,
            requestId: "mac-competing-memory", entry: entry,
            content: .init(title: entry.title, body: body, category: "service-update", tags: entry.tags)))
        await model.writeMemory(.replace)
        #expect(model.issue?.code == "revision_conflict")
        #expect(model.draft?.content.body == draftBody)
        await model.refresh(.memory)
        #expect(model.currentEntry?.category == "service-update")
        #expect(model.draft?.content.body == draftBody)
        model.adoptEntryRevision()
        #expect(model.draft?.content.category == "service-update")
        await model.writeMemory(.replace)
        #expect(model.draft?.entry?.body == draftBody)
        let saved = try #require(model.draft?.entry)
        let remotelyUpdated = try await b.write(.init(action: .replace, host: names[0], binding: binding,
            requestId: "mac-refresh-clean-memory", entry: saved,
            content: .init(title: saved.title, body: draftBody, category: "clean-refresh", tags: saved.tags)))
        await model.refresh(.memory)
        #expect(model.draft?.entry?.revision == remotelyUpdated.revision)
        #expect(model.draft?.content.category == "clean-refresh")
        #expect(model.draft?.dirty == false)

        await model.togglePin()
        #expect(model.draft?.entry?.pinned == true)
        await model.togglePin()
        #expect(model.draft?.entry?.pinned == false)
        await model.readHistory()
        #expect((model.history?.count ?? 0) >= 3)
        await model.readVersion(entry.revision)
        #expect(model.historical?.body == body)

        await model.writeMemory(.archive)
        #expect(model.draft?.entry?.archived == true)
        await model.readVersion(entry.revision)
        await model.writeMemory(.restore)
        let restored = try await b.read(names[0], binding: binding, entryId: entry.entryId)
        #expect(!restored.archived && restored.body == body && restored.revision != entry.revision)
    }

    @MainActor
    private final class TestDaemon {
        struct StoredReferences: Equatable {
            let login: String?
            let passphrase: String?
            let su: String?
        }

        private static let master = "auth13-fixture-master-password"
        let root: URL
        let address: String
        let executable: URL
        let cli: String
        private let http = Daemon.session(requestTimeout: 2, resourceTimeout: 3)
        private var process: Process?
        private var proxy: Process?
        private var healthURL: URL { URL(string: "http://\(address)/health")! }

        init(path: String) throws {
            try #require(path.hasPrefix("/"))
            let binary = URL(fileURLWithPath: path)
            let helper = environment["AGENT2SSH_AUTH13_CLI_BIN"] ?? binary.deletingLastPathComponent()
                .appending(path: "agent2ssh").path
            try #require(FileManager.default.isExecutableFile(atPath: binary.path))
            try #require(helper.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: helper))
            executable = binary
            cli = helper
            address = "127.0.0.1:\(try Self.loopbackPort())"
            // The daemon publishes a Unix socket under the profile. Darwin's
            // sockaddr_un cannot store SwiftPM's long default temporary path.
            var template = Array("/private/tmp/a2s13.XXXXXX".utf8CString)
            guard mkdtemp(&template) != nil else {
                throw DaemonError(message: "Could not create an isolated AUTH-13 profile.")
            }
            root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        }

        func start() async throws {
            let shim = root.appending(path: "bin", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let security = shim.appending(path: "security")
            try "#!/bin/sh\nexit 1\n".write(to: security, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: security.path)
            let fixtureHome = root.appending(path: "user", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: fixtureHome, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let log = root.appending(path: "daemon-output.log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let output = try FileHandle(forWritingTo: log)
            defer { try? output.close() }
            let child = Process()
            child.executableURL = executable
            child.environment = [
                "PATH": "\(shim.path):/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME": fixtureHome.path,
                "CFFIXED_USER_HOME": fixtureHome.path,
                "AGENT2SSH_CONFIG_DIR": root.path,
                "AGENT2SSH_DAEMON_ADDR": address,
                "AGENT2SSH_AUTO_UNLOCK": "0",
                "AGENT2SSH_MASTER_PASSWORD": Self.master,
                "AGENT2SSH_LOCAL_SHELL": "/bin/sh",
            ]
            child.currentDirectoryURL = root
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = output
            child.standardError = output
            try child.run()
            process = child
            let deadline = ContinuousClock.now + .seconds(15)
            repeat {
                if let probe = try? await health(), probe.ok, probe.pid == Int(child.processIdentifier) { return }
                if !child.isRunning {
                    let diagnostic = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                    let safeDiagnostic = [Self.master, login, passphrase, firstSu, secondSu].reduce(diagnostic) {
                        $0.replacingOccurrences(of: $1, with: "<redacted>")
                    }
                    throw DaemonError(message: "Temporary daemon exited (\(child.terminationStatus)): \(safeDiagnostic.prefix(600))")
                }
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            throw DaemonError(message: "The AUTH-13 test daemon did not become ready.")
        }

        func health() async throws -> Health {
            let (data, response) = try await http.data(from: healthURL)
            try Daemon.check(response)
            return try Daemon.decode(Health.self, from: data)
        }

        func workspace(address: String? = nil) async throws -> Workspace {
            let settings = try DaemonSettings(environment: [
                "AGENT2SSH_CONFIG_DIR": root.path, "AGENT2SSH_DAEMON_ADDR": address ?? self.address, "AGENT2SSH_NATIVE_CLI": cli,
            ])
            let workspace = Workspace(daemon: Daemon(settings: settings))
            await workspace.rediscoverDaemon()
            try #require(workspace.available, Comment(rawValue: workspace.lifecycleError ?? "Daemon was not discovered"))
            return workspace
        }

        // Inject transport failures and an instance mismatch around real HTTP
        // handlers. Only upstream write status codes are kept.
        func dropWriteReplies() async throws -> (address: String, receipts: URL) {
            let port = try #require(URL(string: "http://\(address)")?.port)
            let activePort = root.appending(path: "proxy-port")
            let receipts = root.appending(path: "proxy-write-statuses")
            let script = root.appending(path: "drop-replies.py")
            try """
            from http.client import HTTPConnection
            from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
            from pathlib import Path
            import sys

            target, port_file, receipts = sys.argv[1:]
            receipt_file = Path(receipts)

            class Handler(BaseHTTPRequestHandler):
                def log_message(self, *args): pass

                def forward(self):
                    if self.path == "/events/stream":
                        self.send_error(503)
                        return
                    body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                    headers = dict(self.headers)
                    is_write = self.command == "PUT" and self.path == "/desktop/host-privileges"
                    previous_writes = receipt_file.read_text().count("\\n") if is_write and receipt_file.exists() else 0
                    if is_write and previous_writes == 2:
                        headers = {k: v for k, v in headers.items() if k.lower() != "x-agent2ssh-workflow-instance"}
                        headers["X-Agent2SSH-Workflow-Instance"] = "00000000-0000-0000-0000-000000000000"
                    upstream = HTTPConnection("127.0.0.1", int(target), timeout=5)
                    try:
                        upstream.request(self.command, self.path, body, headers)
                        reply = upstream.getresponse()
                        data = reply.read()
                        if is_write:
                            with receipt_file.open("a") as sink:
                                sink.write(str(reply.status) + "\\n")
                            if previous_writes < 2:
                                if previous_writes == 1:
                                    self.send_error(503)
                                self.close_connection = True
                                return
                        self.send_response(reply.status)
                        for key, value in reply.getheaders():
                            if key.lower() not in ("connection", "transfer-encoding", "content-length"):
                                self.send_header(key, value)
                        self.send_header("Content-Length", str(len(data)))
                        self.end_headers()
                        self.wfile.write(data)
                    finally:
                        upstream.close()

                do_GET = do_POST = do_PUT = forward

            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            output = Path(port_file)
            pending = output.with_suffix(".tmp")
            pending.write_text(str(server.server_address[1]))
            pending.rename(output)
            server.serve_forever()
            """.write(to: script, atomically: true, encoding: .utf8)
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-I", "-B", script.path, String(port), activePort.path, receipts.path]
            child.currentDirectoryURL = root
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            proxy = child
            let deadline = ContinuousClock.now + .seconds(10)
            repeat {
                if let port = try? String(contentsOf: activePort, encoding: .utf8), UInt16(port) != nil {
                    return ("127.0.0.1:\(port)", receipts)
                }
                try #require(child.isRunning, "The loopback drop-reply fixture exited before binding")
                try await Task.sleep(for: .milliseconds(50))
            } while ContinuousClock.now < deadline
            throw DaemonError(message: "The loopback drop-reply fixture did not become ready.")
        }

        func stop() {
            guard let process else { return }
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            self.process = nil
        }

        func close() {
            if let proxy {
                if proxy.isRunning { proxy.terminate() }
                proxy.waitUntilExit()
            }
            stop()
            http.invalidateAndCancel()
            try? FileManager.default.removeItem(at: root)
        }

        func storedReferences(for name: String) throws -> StoredReferences {
            let data = try Data(contentsOf: root.appending(path: "hosts.json"))
            let file = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let hosts = try #require(file["hosts"] as? [[String: Any]])
            let host = try #require(hosts.first { $0["name"] as? String == name })
            func tagged(_ value: Any?) -> String? {
                guard let text = value as? String, text.hasPrefix("$agent2ssh-secret$:") else { return nil }
                return text
            }
            let record = host["su_password"] as? [String: Any]
            let binding = record?["credential"] as? [String: Any]
            return StoredReferences(login: tagged(host["password"]), passphrase: tagged(host["passphrase"]),
                                    su: tagged(binding?["reference"]))
        }

        func assertNoCredentialMaterialOnDisk(_ values: [String]) throws {
            let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
            let markers = (values + [Self.master]).map { Data($0.utf8) }
            for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                let data = try Data(contentsOf: file)
                let containsSecret = markers.contains { data.range(of: $0) != nil }
                #expect(!containsSecret, "Credential bytes in \(file.lastPathComponent)")
            }
        }

        private static func loopbackPort() throws -> UInt16 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            try #require(fd >= 0)
            defer { Darwin.close(fd) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            try withUnsafeMutablePointer(to: &address) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try #require(bind(fd, $0, length) == 0)
                    try #require(getsockname(fd, $0, &length) == 0)
                }
            }
            return UInt16(bigEndian: address.sin_port)
        }
    }
}
