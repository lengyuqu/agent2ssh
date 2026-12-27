import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite("Remote daemon panel")
struct RemoteDaemonPanelTests {
    @Test func catalogAndDiagnosticsProjectOnlyDisplayFields() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        #expect(fixture.calls.isEmpty)
        await model.read(.catalog)
        #expect(model.localService?.alias == "localhost")
        #expect(model.remoteServices.map(\.alias) == ["west", "east"])
        #expect(model.remoteServices.first?.origin == "https://west.example:9944")
        #expect(model.service == nil)
        #expect(model.hostProfiles == nil)

        model.selectService("west")
        #expect(fixture.calls.count == 1)
        await model.read(.summary)
        await model.read(.diagnostics)
        await model.read(.hosts)
        #expect(fixture.calls == [
            ["daemon", "list", "--json"],
            ["daemon", "view", "--json"],
            ["doctor", "--daemon=west", "--json"],
            ["--daemon=west", "host", "list", "--json"],
        ])
        #expect(model.summary?.hostCount == 2)
        let diagnostic = try #require(model.diagnostics)
        #expect(diagnostic.checks.first?.status == .warning)
        #expect(!String(describing: diagnostic).contains("PRIVATE"))
        #expect(model.hostProfiles?.map(\.name) == ["same-host"])
        #expect(model.host == nil)
    }

    @Test func versionNavigationAndCheckUseStructuredHelperOutcome() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        await model.locateVersion(alias: "missing")
        #expect(model.service == nil)
        #expect(model.versionLocationError != nil)
        await model.locateVersion(alias: "west")
        #expect(model.service?.alias == "west")
        #expect(model.versionLocationError == nil)
        #expect(fixture.calls.last == ["daemon", "list", "--json"])

        await model.read(.hosts)
        model.selectHost("same-host")
        model.command = "printf confirmed"
        model.preview()
        #expect(model.pending != nil)
        await model.read(.version)
        #expect(fixture.calls.last == ["daemon", "version-check", "--alias=west", "--json"])
        let report = try #require(model.service?.versionCompatibility)
        #expect(report.outcome == .majorMismatch)
        #expect(report.localVersion == "0.6.0" && report.remoteVersion == "2.0.0")
        #expect(!report.difference.isEmpty && !report.nextStep.isEmpty)
        #expect(model.pending == nil)
        #expect(model.host?.name == "same-host")
        #expect(!model.canPreview)
        #expect(fixture.execCalls.isEmpty)
    }

    @Test func confirmsOnceWithExactArgumentsAndRetainsPreviousTarget() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        try await fixture.prepare()
        model.command = "--literal 'a b'\nprintf \"%s\" \"confirmed\""
        model.preview()
        let plan = try #require(model.pending)
        #expect(fixture.execCalls.isEmpty)
        let first = Task { await model.confirm(plan.id) }
        await model.confirm(plan.id)
        await first.value
        #expect(fixture.execCalls == [[
            "--daemon=west", "exec", "--json", "--max-output-bytes", "65536",
            "--", "same-host", plan.command,
        ]])
        let receipt = try #require(model.receipt)
        #expect(receipt.result.status == .completed(7))
        #expect(receipt.result.stdout == "confirmed")
        #expect(receipt.result.stderr == "password=[REDACTED]")
        #expect(!receipt.result.truncated)
        model.selectService("east")
        #expect(model.hostProfiles == nil)
        #expect(model.receipt?.plan.service.alias == "west")
        #expect(model.receipt?.plan.host.host == "192.0.2.10")
    }

    @Test func editingTheRegistryInvalidatesConfirmationAndRequiresRefresh() async throws {
        let fixture = try Fixture()
        try await fixture.prepare()
        let model = fixture.model
        model.preview()
        let plan = try #require(model.pending)
        let callCount = fixture.calls.count
        try fixture.replaceRegistry()
        await model.confirm(plan.id)
        #expect(model.error == .configurationChanged)
        #expect(model.pending == nil)
        #expect(model.service == nil)
        #expect(fixture.calls.count == callCount)
        #expect(fixture.execCalls.isEmpty)
        await model.read(.catalog)
        #expect(model.loaded)
        #expect(model.host == nil)
    }

    @Test func changingTheRemoteHostRouteRefusesOldConfirmation() async throws {
        let fixture = try Fixture()
        try await fixture.prepare()
        fixture.cliStub.hostAddress = "192.0.2.99"
        let model = fixture.model
        model.preview()
        let plan = try #require(model.pending)
        await model.confirm(plan.id)
        #expect(model.error == .targetChanged)
        #expect(model.host == nil)
        #expect(fixture.execCalls.isEmpty)
    }

    @Test func commandEditDuringTargetRecheckInvalidatesConsumedPlan() async throws {
        let fixture = try Fixture()
        try await fixture.prepare()
        let model = fixture.model
        model.preview()
        let plan = try #require(model.pending)
        let release = DispatchSemaphore(value: 0)
        fixture.cliStub.hostReplyWait = release
        let confirmation = Task { await model.confirm(plan.id) }
        while !model.checking { await Task.yield() }
        model.command = "printf changed"
        release.signal()
        await confirmation.value
        #expect(model.error == .targetChanged)
        #expect(model.host?.name == "same-host")
        #expect(fixture.execCalls.isEmpty)
    }

    @Test func responseLossLeavesOutcomeUnknownWithoutFallbackOrRetry() async throws {
        let fixture = try Fixture()
        try await fixture.prepare()
        let model = fixture.model
        model.preview()
        let plan = try #require(model.pending)
        fixture.cliStub.execTimeout = true
        await model.confirm(plan.id)
        await model.confirm(plan.id)
        #expect(model.receipt?.result.status == .unknown)
        #expect(model.receipt?.plan.service.alias == "west")
        #expect(fixture.execCalls.count == 1)
        #expect(fixture.execCalls.first?.first == "--daemon=west")
    }

    @Test func knownRefusalsAndPartialTimeoutOutputStayBoundToTheRequest() async throws {
        let fixture = try Fixture()
        try await fixture.prepare()
        let model = fixture.model
        let stderr = #"Remote daemon error: {"error":"command rejected by approver"}"#
        fixture.cliStub.execResult = Stub.result(1, "", stderr)
        model.preview()
        await model.confirm(try #require(model.pending).id)
        #expect(model.receipt?.result.status == .refused(.approvalRejected))

        fixture.cliStub.execResult = Stub.result(1, """
            {"ok":false,"error":{"code":"tool_error","message":"command 'printf test' is denied by pattern 'PRIVATE'"}}
            """)
        model.preview()
        await model.confirm(try #require(model.pending).id)
        #expect(model.receipt?.result.status == .refused(.scope))

        fixture.cliStub.execResult = Stub.result(1, "", """
            Remote daemon error: {"error":"timed out","timed_out":true,"process_stopped":false,"partial_stdout":"prefix","partial_stderr":"token=SYNTHETIC"}
            """)
        model.preview()
        await model.confirm(try #require(model.pending).id)
        #expect(model.receipt?.result.status == .unknown)
        #expect(model.receipt?.result.stdout == "prefix")
        #expect(model.receipt?.result.stderr == "token=[REDACTED]")
        #expect(fixture.execCalls.count == 3)
    }

    @Test func unsupportedCLIAndEmptyRegistryHaveDistinctRecoverableStates() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        fixture.cliStub.catalogResult = Stub.result(2, "", "error: unrecognized subcommand")
        await model.read(.catalog)
        #expect(model.error == .unsupportedCLI)
        #expect(!model.loaded)
        fixture.cliStub.catalogResult = Stub.result(0, """
            [{"alias":"localhost","url":"http://127.0.0.1:9876","connected":false}]
            """)
        await model.read(.catalog)
        #expect(model.error == nil)
        #expect(model.loaded)
        #expect(model.remoteServices.isEmpty)
        #expect(model.localService?.connected == false)
    }

    @Test func localAndIncompatibleServicesCannotBeSubmitted() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        await model.read(.catalog)
        model.selectService("localhost")
        await model.read(.hosts)
        #expect(fixture.calls.count == 1)
        model.selectService("east")
        await model.read(.hosts)
        model.selectHost("same-host")
        model.command = "printf noop"
        model.preview()
        #expect(model.pending == nil)
        #expect(fixture.execCalls.isEmpty)
    }

    @Test func helperDrainsBothPipesAndEnforcesDeadline() throws {
        let runner = RemoteDaemonProcessRunner.live
        let shell = URL(fileURLWithPath: "/bin/sh")
        let script = "printf out; /usr/bin/head -c 100000 /dev/zero >&2; exit 4"
        let result = try runner.run(shell, ["-c", script], [:], 5)
        #expect(result.exitStatus == 4)
        #expect(result.stdout == Data("out".utf8))
        #expect(result.stderr.count == 100_000)
        #expect(throws: RemoteDaemonIssue.timedOut) {
            try runner.run(URL(fileURLWithPath: "/bin/sleep"), ["5"], [:], 0.05)
        }
    }

    private final class Fixture {
        let root: URL
        let registry: URL
        let cliStub = Stub()
        let model: RemoteDaemonPanelStore

        var calls: [[String]] { cliStub.calls }
        var execCalls: [[String]] { calls.filter { $0.dropFirst().first == "exec" } }

        @MainActor
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/b-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            registry = root.appending(path: "remotes.toml")
            try Data("probe-1".utf8).write(to: registry)
            let env = ["AGENT2SSH_CONFIG_DIR": root.path, "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:9876",
                       "AGENT2SSH_NATIVE_CLI": "/bin/echo"]
            let stub = cliStub
            let runner = RemoteDaemonProcessRunner { _, args, _, _ in try stub.respond(args) }
            model = RemoteDaemonPanelStore(cli: .init(settings: try DaemonSettings(environment: env),
                                                     environment: env, runner: runner))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @MainActor
        func prepare() async throws {
            await model.read(.catalog)
            model.selectService("west")
            await model.read(.hosts)
            model.selectHost("same-host")
            model.command = "printf confirmed"
            try #require(model.canPreview)
        }

        func replaceRegistry() throws { try Data("probe-2".utf8).write(to: registry, options: .atomic) }
    }

    private final class Stub: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        private var storedHostAddress = "192.0.2.10"
        private var storedHostReplyWait: DispatchSemaphore?
        private var storedExecTimeout = false
        private var storedExecResult = result(0, """
            {"host":"same-host","command":"printf confirmed","exit_code":7,"stdout":"confirmed",
             "stderr":"password=SYNTHETIC","truncated":false}
            """)
        private var storedCatalogResult = result(0, """
            [{"alias":"localhost","url":"http://127.0.0.1:9876","connected":true},
             {"alias":"west","url":"https://user:PRIVATE@west.example:9944/path?token=PRIVATE#PRIVATE",
              "connected":true,"version_compatibility":{"local_version":"0.6.0","remote_version":"0.6.0","compatible":true}},
             {"alias":"east","url":"https://east.example","connected":true,
              "version_compatibility":{"local_version":"0.6.0","remote_version":"2.0.0","compatible":false}}]
            """)

        var calls: [[String]] { lock.withLock { recorded } }
        var hostAddress: String {
            get { lock.withLock { storedHostAddress } }
            set { lock.withLock { storedHostAddress = newValue } }
        }
        var hostReplyWait: DispatchSemaphore? {
            get { lock.withLock { storedHostReplyWait } }
            set { lock.withLock { storedHostReplyWait = newValue } }
        }
        var execTimeout: Bool {
            get { lock.withLock { storedExecTimeout } }
            set { lock.withLock { storedExecTimeout = newValue } }
        }
        var execResult: RemoteDaemonProcessResult {
            get { lock.withLock { storedExecResult } }
            set { lock.withLock { storedExecResult = newValue } }
        }
        var catalogResult: RemoteDaemonProcessResult {
            get { lock.withLock { storedCatalogResult } }
            set { lock.withLock { storedCatalogResult = newValue } }
        }

        static func result(_ status: Int32, _ stdout: String, _ stderr: String = "") -> RemoteDaemonProcessResult {
            RemoteDaemonProcessResult(exitStatus: status, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
        }

        func respond(_ args: [String]) throws -> RemoteDaemonProcessResult {
            lock.withLock { recorded.append(args) }
            if args == ["daemon", "list", "--json"] { return catalogResult }
            if args == ["daemon", "view", "--json"] {
                return Self.result(0, #"{"daemons":[{"alias":"west","connected":true,"host_count":2}]}"#)
            }
            if args == ["daemon", "version-check", "--alias=west", "--json"] {
                return Self.result(0, """
                    {"local_version":"0.6.0","remote_version":"2.0.0","compatible":false,
                     "status":"major_mismatch","message":"Major version mismatch"}
                    """)
            }
            if args.first == "doctor" {
                return Self.result(0, """
                    {"alias":"west","url":"https://user:PRIVATE@west.example:9944/path",
                     "overall_status":"warning","checks":[{"name":"TLS handshake","status":"warning",
                     "message":"Bearer PRIVATE","details":"PRIVATE"}]}
                    """)
            }
            if args.dropFirst().first == "host" {
                _ = hostReplyWait?.wait(timeout: .now() + .seconds(3))
                return Self.result(0, """
                    [{"name":"same-host","host":"\(hostAddress)","user":"fixture","port":22},
                     {"name":"local:docker:fixture","host":"192.0.2.3"}]
                    """)
            }
            if args.dropFirst().first == "exec" {
                if execTimeout { throw RemoteDaemonIssue.timedOut }
                return execResult
            }
            throw RemoteDaemonIssue.unsupportedCLI
        }
    }
}
