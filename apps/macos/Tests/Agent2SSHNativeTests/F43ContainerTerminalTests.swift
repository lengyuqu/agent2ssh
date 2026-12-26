import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Shared fixtures

private final class BagRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [[String]] = []

    func append(_ value: [String]) {
        lock.lock(); defer { lock.unlock() }
        storage.append(value)
    }

    var values: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

private func bagTarget(
    id: String = "docker_exec:local:run111",
    platform: String = "docker",
    context: String = "local",
    containerID: String = "run111",
    containerName: String = "web",
    image: String = "nginx:latest",
    status: String = "Up 2 hours",
    execArgs: [String] = ["exec", "-it", "run111", "/bin/sh"],
    execBinary: String = "/usr/local/bin/docker",
    namespace: String? = nil,
    instanceID: String? = nil
) -> ContainerDiscoveryTarget {
    ContainerDiscoveryTarget(id: id, platform: platform, context: context,
                             containerId: containerID, containerName: containerName,
                             image: image, status: status, execArgs: execArgs,
                             execBinary: execBinary, namespace: namespace, instanceId: instanceID)
}

@MainActor
private final class FakeBagContainerService: ContainerService {
    var runtimesResponse = ContainerRuntimesResponse(
        runtimes: [ContainerRuntimeInfo(runtime: "docker", displayName: "Docker",
                                        binary: "/usr/local/bin/docker", supported: true,
                                        available: true, selected: true, unsupportedReason: nil,
                                        serviceRunning: nil, startCommand: nil)],
        selected: "docker", reason: nil)
    var containersResponse = ContainersResponse(containers: [bagTarget()], reason: nil)
    var calls: [String] = []

    func containerRuntimes() async throws -> ContainerRuntimesResponse {
        calls.append("runtimes")
        return runtimesResponse
    }

    func containers(includeStopped: Bool, runtime: String?) async throws -> ContainersResponse {
        calls.append("containers")
        return containersResponse
    }

    func startContainerService(runtime: String?) async throws -> ContainerServiceStart {
        calls.append("start")
        return ContainerServiceStart(runtime: runtime ?? "docker", displayName: "Docker",
                                     started: true, startCommand: nil)
    }
}

@MainActor
private final class FakeBagLauncher: ContainerTerminalLaunching {
    var requests: [ContainerTerminalRequest] = []
    var outcomes: [Result<ContainerTerminalReceipt, ContainerTerminalFailure>] = []
    var delayMs = 0

    func openInTerminal(_ request: ContainerTerminalRequest) async
        -> Result<ContainerTerminalReceipt, ContainerTerminalFailure> {
        requests.append(request)
        if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
        if !outcomes.isEmpty { return outcomes.removeFirst() }
        return .success(ContainerTerminalReceipt(
            code: "launch_requested",
            message: "Requested the system terminal to open the container."))
    }
}

@MainActor
private func waitForBag(_ timeout: Duration = .seconds(2),
                        _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { throw DaemonError(message: "wait timed out") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
private func readyBagStore(service: FakeBagContainerService = FakeBagContainerService(),
                           launcher: FakeBagLauncher) async -> ContainerStore {
    let store = ContainerStore()
    store.bind(service, revision: UUID(), capabilities: ["containers.discover"])
    store.bindLauncher(launcher)
    await store.loadIfNeeded()
    return store
}

private func bagTempExecutable() throws -> (directory: URL, file: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "a2s-f43-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let file = directory.appending(path: "agent2ssh")
    FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n".utf8))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return (directory, file)
}

private func JSONProcess(_ text: String, status: Int32 = 0,
                         stderr: String = "") -> ContainerTerminalProcessResult {
    ContainerTerminalProcessResult(terminationStatus: status,
                                   stdout: Data(text.utf8), stderr: Data(stderr.utf8))
}

// MARK: - Request snapshot and local validation

@Suite @MainActor struct F43ContainerTerminalRequestTests {
    @Test func capturesEveryIdentityFieldAndExecArgv() {
        let target = bagTarget(
            id: "kubectl_exec:prod:payments:api-7f9c:app",
            platform: "k8s", context: "prod", containerID: "api-7f9c",
            containerName: "api-7f9c/app", image: "app:1", status: "Running",
            execArgs: ["--context", "prod", "exec", "-n", "payments", "-it",
                       "api-7f9c", "-c", "app", "--", "/bin/sh"],
            execBinary: "/usr/local/bin/kubectl", namespace: "payments", instanceID: "uid-1")
        let request = ContainerTerminalRequest(target: target)
        #expect(request.platform == "k8s")
        #expect(request.context == "prod")
        #expect(request.targetID == target.id)
        #expect(request.containerID == "api-7f9c")
        #expect(request.containerName == "api-7f9c/app")
        #expect(request.namespace == "payments")
        #expect(request.instanceID == "uid-1")
        #expect(request.execBinary == "/usr/local/bin/kubectl")
        #expect(request.execArgs == target.execArgs)
        #expect(request.validationIssue == nil)
    }

    @Test func rejectsShapesThatWouldNeedGuessing() {
        // Kubernetes without an exact namespace must not fall back to default.
        let k8s = bagTarget(
            id: "kubectl_exec:prod:payments:api-7f9c:app", platform: "k8s",
            context: "prod", containerID: "api-7f9c", containerName: "api-7f9c/app",
            status: "Running",
            execArgs: ["--context", "prod", "exec", "-n", "payments", "-it",
                       "api-7f9c", "-c", "app", "--", "/bin/sh"],
            execBinary: "/usr/local/bin/kubectl", namespace: nil, instanceID: "uid")
        #expect(ContainerTerminalRequest(target: k8s).validationIssue?.contains("namespace") == true)
        let emptyNamespace = bagTarget(
            id: k8s.id, platform: "k8s", context: "prod", containerID: "api-7f9c",
            containerName: "api-7f9c/app", status: "Running", execArgs: k8s.execArgs,
            execBinary: k8s.execBinary, namespace: "", instanceID: "uid")
        #expect(ContainerTerminalRequest(target: emptyNamespace).validationIssue != nil)

        // Unknown platform, missing stable fields, wrong platform prefix.
        #expect(ContainerTerminalRequest(target: bagTarget(platform: "podman")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(id: "")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(context: "")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(context: " local")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(containerID: "")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(execBinary: "")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(execArgs: [])).validationIssue != nil)
        #expect(ContainerTerminalRequest(
            target: bagTarget(id: "apple_exec:local:abc", platform: "docker")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(namespace: "default")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(instanceID: " uid ")).validationIssue != nil)
        #expect(ContainerTerminalRequest(target: bagTarget(
            id: "apple_exec:local:uuid", platform: "apple", containerID: "uuid",
            execArgs: ["exec", "-it", "uuid", "/bin/sh"],
            execBinary: "/usr/local/bin/container",
            instanceID: "2026-12-26T05:56:56Z")).validationIssue == nil)
        #expect(ContainerTerminalRequest(target: bagTarget(
            id: "apple_exec:local:uuid", platform: "apple", containerID: "uuid",
            execArgs: ["exec", "-it", "uuid", "/bin/sh"],
            execBinary: "/usr/local/bin/container")).validationIssue == nil)
    }

    @Test func bundledLauncherUsesDaemonSettingsAndNeverPathAndDisablesAutostart() throws {
        let temp = try bagTempExecutable()
        defer { try? FileManager.default.removeItem(at: temp.directory) }
        let launcher = ContainerTerminalLauncher.forBundle(environment: [
            "AGENT2SSH_NATIVE_CLI": temp.file.path,
            "AGENT2SSH_CONFIG_DIR": temp.directory.path,
            "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:17722",
            "AGENT2SSH_CONTAINER_AUTOSTART": "1",
            "AGENT2SSH_CONTAINER_RUNTIME": "docker",
            "PATH": "/usr/bin:/bin",
        ])
        #expect(launcher.cli.standardizedFileURL.path == temp.file.standardizedFileURL.path)
        #expect(launcher.environment["AGENT2SSH_CONFIG_DIR"] == temp.directory.path)
        #expect(launcher.environment["AGENT2SSH_DAEMON_ADDR"] == "127.0.0.1:17722")
        #expect(launcher.environment["AGENT2SSH_CONTAINER_AUTOSTART"] == "0")
        #expect(launcher.environment["AGENT2SSH_CONTAINER_RUNTIME"] == nil)

        let defaults = ContainerTerminalLauncher.forBundle(environment: [
            "HOME": temp.directory.path,
            "AGENT2SSH_CONFIG_DIR": temp.directory.path,
        ])
        #expect(defaults.cli.path.hasSuffix("Contents/Helpers/agent2ssh"))
        #expect(defaults.environment["AGENT2SSH_CONTAINER_AUTOSTART"] == "0")
    }

    @Test func CLIArgumentsAreExplicitAndVerbatim() {
        let target = bagTarget(
            id: "kubectl_exec:prod:payments:api-7f9c:app", platform: "k8s",
            context: "prod", containerID: "api-7f9c", containerName: "api-7f9c/app",
            status: "Running",
            execArgs: ["--context", "prod", "exec", "-n", "payments", "-it",
                       "api-7f9c", "-c", "app", "--", "/bin/sh"],
            execBinary: "/usr/local/bin/kubectl", namespace: "payments", instanceID: "uid-1")
        let request = ContainerTerminalRequest(target: target)
        let arguments = ContainerTerminalLauncher.arguments(for: request)
        #expect(arguments.prefix(3) == ["containers", "open", "--platform"])
        #expect(arguments.contains("k8s"))
        for expected in [
            "--context", "prod", "--target-id", target.id, "--container-id", "api-7f9c",
            "--exec-binary", "/usr/local/bin/kubectl", "--namespace", "payments",
            "--instance-id", "uid-1", "--exec-arg=--context", "--exec-arg=prod",
            "--exec-arg=exec", "--exec-arg=-it", "--exec-arg=--", "--exec-arg=/bin/sh",
            "--json",
        ] {
            #expect(arguments.contains(expected), "missing \(expected) in \(arguments)")
        }
        // No shell string is ever passed: each argv element is its own flag value.
        #expect(!arguments.contains { $0.contains("sh -c") })
    }
}

// MARK: - Adapter process/protocol classification

@Suite @MainActor struct F43ContainerTerminalLauncherTests {
    private func launch(
        _ request: ContainerTerminalRequest? = nil,
        process: ContainerTerminalProcessResult,
        record: BagRecorder? = nil
    ) throws -> (Result<ContainerTerminalReceipt, ContainerTerminalFailure>, URL) {
        let temp = try bagTempExecutable()
        let runner = ContainerTerminalCommandRunner { executable, arguments, environment in
            record?.append(arguments)
            _ = executable
            _ = environment
            return process
        }
        let launcher = ContainerTerminalLauncher(cli: temp.file,
                                                 environment: ["AGENT2SSH_CONTAINER_AUTOSTART": "0"],
                                                 runner: runner)
        let target = bagTarget()
        let result = ContainerTerminalLauncher.perform(request ?? ContainerTerminalRequest(target: target),
                                                       cli: launcher.cli,
                                                       environment: launcher.environment,
                                                       runner: launcher.runner)
        return (result, temp.directory)
    }

    @Test func successRequiresProtocolOneExitZeroAndLaunchRequestedCode() throws {
        let ok = #"{"protocol":1,"ok":true,"code":"launch_requested","message":"Requested the system terminal."}"#
        let (result, temp) = try launch(process: JSONProcess(ok))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard case .success(let receipt) = result else {
            Issue.record("expected success, got \(result)")
            return
        }
        #expect(receipt.code == "launch_requested")
        #expect(receipt.message.contains("Requested"))
        #expect(!receipt.message.contains("entered container"))
    }

    @Test func missingHelperIsReportedWithoutRunningTheProcess() async throws {
        let temp = try bagTempExecutable()
        defer { try? FileManager.default.removeItem(at: temp.directory) }
        try FileManager.default.removeItem(at: temp.file)
        let recorder = BagRecorder()
        let runner = ContainerTerminalCommandRunner { _, arguments, _ in
            recorder.append(arguments)
            return JSONProcess("", status: 0)
        }
        let launcher = ContainerTerminalLauncher(cli: temp.file, environment: [:], runner: runner)
        let result = await launcher.openInTerminal(ContainerTerminalRequest(target: bagTarget()))
        guard case .failure(let failure) = result else {
            Issue.record("missing helper must fail")
            return
        }
        #expect(failure.kind == .helperMissing)
        #expect(failure.detail == temp.file.path)
        #expect(recorder.values.isEmpty)
    }

    @Test func invalidRequestFailsBeforeRunningTheProcess() async throws {
        let temp = try bagTempExecutable()
        defer { try? FileManager.default.removeItem(at: temp.directory) }
        let recorder = BagRecorder()
        let runner = ContainerTerminalCommandRunner { _, arguments, _ in
            recorder.append(arguments)
            return JSONProcess("{}", status: 0)
        }
        let launcher = ContainerTerminalLauncher(cli: temp.file, environment: [:], runner: runner)
        let target = bagTarget(execArgs: [])
        let result = await launcher.openInTerminal(ContainerTerminalRequest(target: target))
        guard case .failure(let failure) = result else {
            Issue.record("invalid request must fail")
            return
        }
        #expect(failure.kind == .invalidTarget)
        #expect(recorder.values.isEmpty)
    }

    @Test func oldCliUsageErrorIsIncompatibleNotSuccess() throws {
        let (result, temp) = try launch(process: JSONProcess(
            "", status: 2,
            stderr: "error: unrecognized subcommand 'open'\n\nUsage: agent2ssh containers <COMMAND>"))
        defer { try? FileManager.default.removeItem(at: temp) }
        guard case .failure(let failure) = result else {
            Issue.record("old CLI usage error must fail")
            return
        }
        #expect(failure.kind == .helperIncompatible)
        #expect(failure.detail.contains("unrecognized subcommand"))
    }

    @Test func nonJSONOrWrongProtocolOrNonzeroExitNeverReportsSuccess() throws {
        let cases: [(ContainerTerminalProcessResult, ContainerTerminalFailure.Kind)] = [
            (JSONProcess("not json", status: 0), .processFailed),
            (JSONProcess("not json", status: 1, stderr: "fatal: boom"), .processFailed),
            (JSONProcess(#"{"protocol":2,"ok":true,"code":"launch_requested"}"#), .helperIncompatible),
            (JSONProcess(#"{"protocol":1,"ok":true,"code":"launch_requested"}"#, status: 1), .protocolViolation),
            (JSONProcess(#"{"protocol":1,"ok":true,"code":"something_else"}"#), .protocolViolation),
            (JSONProcess(#"{"protocol":1,"ok":true}"#), .protocolViolation),
        ]
        for (process, expected) in cases {
            let (result, temp) = try launch(process: process)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard case .failure(let failure) = result else {
                Issue.record("\(process) must not report success: \(result)")
                continue
            }
            #expect(failure.kind == expected, "\(process.stdout) => \(failure)")
        }
    }

    @Test func launchFailureFromProcessIsReportedWithReason() async throws {
        let temp = try bagTempExecutable()
        defer { try? FileManager.default.removeItem(at: temp.directory) }
        let runner = ContainerTerminalCommandRunner { _, _, _ in
            throw DaemonError(message: "posix_spawn failed")
        }
        let launcher = ContainerTerminalLauncher(cli: temp.file, environment: [:], runner: runner)
        let result = await launcher.openInTerminal(ContainerTerminalRequest(target: bagTarget()))
        guard case .failure(let failure) = result else {
            Issue.record("spawn failure must fail")
            return
        }
        #expect(failure.kind == .processFailed)
        #expect(failure.detail.contains("posix_spawn failed"))
    }

    @Test func everyStructuredCliRefusalMapsToOneLocalizedKindWithoutSuccess() throws {
        let mapping: [(String, ContainerTerminalFailure.Kind)] = [
            ("runtime_unavailable", .runtimeUnavailable),
            ("target_missing", .targetMissing),
            ("target_not_running", .targetNotRunning),
            ("target_changed", .targetChanged),
            ("target_recreated", .targetRecreated),
            ("invalid_target", .invalidTarget),
            ("invalid_argv", .invalidArgv),
            ("terminal_failed", .terminalLaunchFailed),
            ("some_future_code", .helperIncompatible),
        ]
        for (code, expected) in mapping {
            let payload = #"{"protocol":1,"ok":false,"code":"\#(code)","message":"detail for \#(code)"}"#
            let (result, temp) = try launch(process: JSONProcess(payload, status: 1))
            defer { try? FileManager.default.removeItem(at: temp) }
            guard case .failure(let failure) = result else {
                Issue.record("refusal \(code) must fail")
                continue
            }
            #expect(failure.kind == expected)
            #expect(failure.code == code)
            #expect(failure.detail == "detail for \(code)")
        }
    }
}

// MARK: - Store state machine

@Suite @MainActor struct F43ContainerStoreOpenTests {
    @Test func successfulOpenReportsRequestedNotEnteredAndReleasesBusy() async throws {
        let launcher = FakeBagLauncher()
        let store = await readyBagStore(launcher: launcher)
        let target = try #require(store.containers.first)
        await store.openInTerminal(target)
        #expect(launcher.requests.count == 1)
        #expect(launcher.requests.first?.targetID == target.id)
        #expect(store.launchNotice?.contains("已请求在 Terminal.app 中打开") == true)
        #expect(store.launchNotice?.contains("不代表已进入容器") == true)
        #expect(store.launchError == nil)
        #expect(store.launchingTargetID == nil)
    }

    @Test func refreshSelectionAndCopyStateNeverInvokeLauncher() async throws {
        let service = FakeBagContainerService()
        let launcher = FakeBagLauncher()
        let store = await readyBagStore(service: service, launcher: launcher)
        let target = try #require(store.containers.first)
        await store.refresh()
        await store.loadContainers(force: true)
        store.searchText = "web"
        store.runtimeFilter = "docker"
        store.includeStopped = true
        await store.loadContainers(force: true)
        #expect(target.execCommand == "/usr/local/bin/docker exec -it run111 /bin/sh")
        #expect(launcher.requests.isEmpty)
        #expect(store.launchNotice == nil)
        #expect(store.launchError == nil)
    }

    @Test func doubleClickIsSingleFlightAndLaunchesOnlyOnce() async throws {
        let launcher = FakeBagLauncher()
        launcher.delayMs = 120
        let store = await readyBagStore(launcher: launcher)
        let target = try #require(store.containers.first)

        let first = Task { await store.openInTerminal(target) }
        try await waitForBag { store.launchingTargetID == target.id }
        #expect(store.launchingTargetID == target.id)
        await store.openInTerminal(target) // ignored while in flight
        #expect(launcher.requests.count == 1)
        await first.value
        #expect(launcher.requests.count == 1)
        #expect(store.launchingTargetID == nil)
        #expect(store.launchNotice != nil)
    }

    @Test func capturedSnapshotIsImmuneToRefreshFilterOrSelectionChangesDuringFlight() async throws {
        let service = FakeBagContainerService()
        let launcher = FakeBagLauncher()
        launcher.delayMs = 80
        let store = await readyBagStore(service: service, launcher: launcher)
        let target = try #require(store.containers.first)

        let task = Task { await store.openInTerminal(target) }
        try await waitForBag { store.launchingTargetID == target.id }
        // Change the visible list/filter while the helper is "running".
        service.containersResponse = ContainersResponse(
            containers: [bagTarget(id: "docker_exec:local:new999", containerID: "new999",
                                   containerName: "other")], reason: nil)
        await store.loadContainers(force: true)
        store.runtimeFilter = "apple"
        store.searchText = "nothing"
        await task.value

        #expect(launcher.requests.count == 1)
        let sent = try #require(launcher.requests.first)
        #expect(sent.targetID == "docker_exec:local:run111")
        #expect(sent.execArgs == ["exec", "-it", "run111", "/bin/sh"])
        #expect(sent.execBinary == "/usr/local/bin/docker")
        #expect(store.launchNotice?.contains("web") == true)
    }

    @Test func preflightInvalidTargetExplainsWithoutCallingLauncher() async throws {
        let launcher = FakeBagLauncher()
        let service = FakeBagContainerService()
        let k8s = bagTarget(
            id: "kubectl_exec:prod:payments:api-7f9c:app", platform: "k8s",
            context: "prod", containerID: "api-7f9c", containerName: "api-7f9c/app",
            status: "Running",
            execArgs: ["--context", "prod", "exec", "-n", "payments", "-it",
                       "api-7f9c", "-c", "app", "--", "/bin/sh"],
            execBinary: "/usr/local/bin/kubectl", namespace: nil, instanceID: "uid-1")
        service.containersResponse = ContainersResponse(containers: [k8s], reason: nil)
        let store = await readyBagStore(service: service, launcher: launcher)
        let target = try #require(store.filteredContainers.first)
        await store.openInTerminal(target)
        #expect(launcher.requests.isEmpty)
        #expect(store.launchNotice == nil)
        #expect(store.launchError?.contains("无法可靠识别该容器目标") == true)
        #expect(store.launchError?.contains("namespace") == true)
        #expect(store.launchError?.contains("未请求打开终端") == true)
    }

    @Test func unsupportedOrOfflineStoreRefusesWithoutCallingLauncher() async throws {
        let launcher = FakeBagLauncher()
        let store = ContainerStore()
        store.bind(FakeBagContainerService(), revision: UUID(), capabilities: [])
        store.bindLauncher(launcher)
        await store.loadIfNeeded()
        await store.openInTerminal(bagTarget())
        #expect(launcher.requests.isEmpty)
        #expect(store.launchError?.contains("未请求打开终端") == true)

        let offline = ContainerStore()
        offline.bindLauncher(launcher)
        await offline.openInTerminal(bagTarget())
        #expect(launcher.requests.isEmpty)
        #expect(offline.launchError?.contains("未请求打开终端") == true)
    }

    @Test func missingLauncherIsReportedAndNoNoticeClaimed() async throws {
        let store = ContainerStore()
        store.bind(FakeBagContainerService(), revision: UUID(), capabilities: ["containers.discover"])
        await store.loadIfNeeded()
        let target = try #require(store.containers.first)
        await store.openInTerminal(target)
        #expect(store.launchNotice == nil)
        #expect(store.launchError?.contains("未绑定") == true)
        #expect(store.launchError?.contains("未请求打开终端") == true)
    }

    @Test func everyFailureKindPreservesReasonAndNeverClaimsNotice() async throws {
        let cases: [(ContainerTerminalFailure, String)] = [
            (ContainerTerminalFailure(kind: .helperMissing, detail: "/tmp/missing"), "随包 CLI 缺失"),
            (ContainerTerminalFailure(kind: .helperIncompatible, detail: "unrecognized subcommand"), "不兼容"),
            (ContainerTerminalFailure(kind: .runtimeUnavailable, detail: "service is not running"), "运行时不可用"),
            (ContainerTerminalFailure(kind: .targetMissing, detail: "no longer present"), "已停止、消失或已重建"),
            (ContainerTerminalFailure(kind: .targetNotRunning, detail: "Exited"), "未在运行"),
            (ContainerTerminalFailure(kind: .targetChanged, detail: "exec argv changed"), "所见不一致"),
            (ContainerTerminalFailure(kind: .targetRecreated, detail: "pod UID changed"), "已被重建"),
            (ContainerTerminalFailure(kind: .invalidTarget, detail: "namespace missing"), "无法可靠识别"),
            (ContainerTerminalFailure(kind: .invalidArgv, detail: "unsafe token"), "启动参数未通过校验"),
            (ContainerTerminalFailure(kind: .terminalLaunchFailed, detail: "open failed"), "Terminal.app 启动失败"),
            (ContainerTerminalFailure(kind: .processFailed, detail: "exit 3"), "随包 CLI 调用失败"),
            (ContainerTerminalFailure(kind: .protocolViolation, detail: "inconsistent"), "随包 CLI 调用失败"),
        ]
        for (failure, needle) in cases {
            let launcher = FakeBagLauncher()
            launcher.outcomes = [.failure(failure)]
            let store = await readyBagStore(launcher: launcher)
            let target = try #require(store.containers.first)
            await store.openInTerminal(target)
            #expect(store.launchNotice == nil)
            #expect(store.launchError?.contains(needle) == true, "\(failure) => \(store.launchError ?? "nil")")
            #expect(store.launchError?.contains(failure.detail) == true)
            #expect(store.launchError?.contains("未请求打开终端") == true)
            #expect(store.launchingTargetID == nil)
            #expect(target.execCommand == "/usr/local/bin/docker exec -it run111 /bin/sh",
                    "manual copy command stays intact")
        }
    }

    @Test func daemonGenerationChangeDropsInFlightResult() async throws {
        let launcher = FakeBagLauncher()
        launcher.delayMs = 120
        let firstService = FakeBagContainerService()
        let store = await readyBagStore(service: firstService, launcher: launcher)
        let target = try #require(store.containers.first)
        let oldEpoch = store.epoch

        let task = Task { await store.openInTerminal(target) }
        try await waitForBag { store.launchingTargetID == target.id }
        let newService = FakeBagContainerService()
        store.bind(newService, revision: UUID(), capabilities: ["containers.discover"])
        #expect(store.epoch != oldEpoch)
        #expect(store.launchingTargetID == nil)
        #expect(store.launchNotice == nil)
        #expect(store.launchError == nil)
        await task.value

        // The old generation's result never leaks into the new daemon's state.
        #expect(store.launchingTargetID == nil)
        #expect(store.launchNotice == nil)
        #expect(store.launchError == nil)
        #expect(launcher.requests.count == 1)
    }

    @Test func daemonDecodeCarriesPodUIDAndToleratesMissingField() throws {
        let withUID = try Daemon.decode(ContainersResponse.self, from: Data(
            #"{"containers":[{"id":"kubectl_exec:prod:payments:api-7f9c:app","platform":"k8s","context":"prod","container_id":"api-7f9c","container_name":"api-7f9c/app","image":"app:1","status":"Running","exec_args":["--context","prod","exec","-n","payments","-it","api-7f9c","-c","app","--","/bin/sh"],"exec_binary":"/usr/local/bin/kubectl","namespace":"payments","instance_id":"uid-1"}],"reason":null}"#.utf8))
        #expect(withUID.containers.first?.instanceId == "uid-1")
        #expect(withUID.containers.first?.namespace == "payments")

        let legacy = try Daemon.decode(ContainersResponse.self, from: Data(
            #"{"containers":[{"id":"docker_exec:local:run111","platform":"docker","context":"local","container_id":"run111","container_name":"web","image":"nginx:latest","status":"Up 2 hours","exec_args":["exec","-it","run111","/bin/sh"],"exec_binary":"/usr/local/bin/docker","namespace":null}],"reason":null}"#.utf8))
        #expect(legacy.containers.first?.instanceId == nil)
    }
}
