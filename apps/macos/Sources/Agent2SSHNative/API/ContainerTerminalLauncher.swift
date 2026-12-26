import Foundation

/// Immutable snapshot of one container target captured when the user clicks
/// "Open in Terminal". A later refresh, filter change or different row
/// selection cannot alter a request that was already captured.
struct ContainerTerminalRequest: Equatable, Sendable {
    let platform: String
    let context: String
    let targetID: String
    let containerID: String
    let containerName: String
    let namespace: String?
    let instanceID: String?
    let execBinary: String
    let execArgs: [String]

    init(target: ContainerDiscoveryTarget) {
        platform = target.platform
        context = target.context
        targetID = target.id
        containerID = target.containerId
        containerName = target.containerName
        namespace = target.namespace
        instanceID = target.instanceId
        execBinary = target.execBinary
        execArgs = target.execArgs
    }

    /// Expected target-id prefix for each platform, matching discovery.
    private static func targetPrefix(_ platform: String) -> String? {
        switch platform {
        case "docker": return "docker_exec:"
        case "wslc": return "wslc_exec:"
        case "apple": return "apple_exec:"
        case "k8s": return "kubectl_exec:"
        default: return nil
        }
    }

    /// Refuse shapes that would require guessing an identity, namespace or
    /// context. The detail is a short technical diagnostic; the store wraps it
    /// in localized text.
    var validationIssue: String? {
        guard let prefix = Self.targetPrefix(platform) else {
            return "unsupported platform '\(platform)'"
        }
        guard !context.isEmpty, context == context.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return "context is empty or has surrounding whitespace"
        }
        guard !targetID.isEmpty, targetID == targetID.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return "target id is missing"
        }
        guard targetID.hasPrefix(prefix) else {
            return "target id does not match platform '\(platform)'"
        }
        guard !containerID.isEmpty, containerID == containerID.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return "container id is missing"
        }
        guard !execBinary.isEmpty else { return "exec binary is missing" }
        guard !execArgs.isEmpty else { return "exec argv is missing" }
        if platform == "k8s" {
            guard let namespace, !namespace.isEmpty,
                  namespace == namespace.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return "Kubernetes target has no exact namespace (refusing to use a default)"
            }
        } else if namespace != nil {
            return "namespace is only valid for a Kubernetes target"
        }
        if let instanceID {
            let trimmed = instanceID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed != instanceID {
                return "instance identity is empty or has surrounding whitespace"
            }
        }
        return nil
    }
}

/// What the helper confirmed: the request was handed to the system terminal.
/// It never claims a shell entered the container.
struct ContainerTerminalReceipt: Equatable, Sendable {
    let code: String
    let message: String
}

/// Structured failure from the launcher or the bundled CLI.
struct ContainerTerminalFailure: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case helperMissing
        case helperIncompatible
        case runtimeUnavailable
        case targetMissing
        case targetNotRunning
        case targetChanged
        case targetRecreated
        case invalidTarget
        case invalidArgv
        case terminalLaunchFailed
        case protocolViolation
        case processFailed

        init(cliCode: String) {
            switch cliCode {
            case "runtime_unavailable": self = .runtimeUnavailable
            case "target_missing": self = .targetMissing
            case "target_not_running": self = .targetNotRunning
            case "target_changed": self = .targetChanged
            case "target_recreated": self = .targetRecreated
            case "invalid_target": self = .invalidTarget
            case "invalid_argv": self = .invalidArgv
            case "terminal_failed": self = .terminalLaunchFailed
            default: self = .helperIncompatible
            }
        }
    }

    let kind: Kind
    let detail: String
    let code: String?

    init(kind: Kind, detail: String, code: String? = nil) {
        self.kind = kind
        self.detail = detail
        self.code = code
    }
}

/// Result of running one helper process. Injectable so adapter tests never
/// spawn a real CLI or open Terminal.app.
struct ContainerTerminalProcessResult: Equatable, Sendable {
    let terminationStatus: Int32
    let stdout: Data
    let stderr: Data
}

struct ContainerTerminalCommandRunner: Sendable {
    let run: @Sendable (URL, [String], [String: String]) throws -> ContainerTerminalProcessResult

    static let live = ContainerTerminalCommandRunner { executable, arguments, environment in
        let fileManager = FileManager.default
        let scratch = fileManager.temporaryDirectory
            .appending(path: "a2s-container-open-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: scratch) }
        let stdoutURL = scratch.appending(path: "stdout")
        let stderrURL = scratch.appending(path: "stderr")
        guard fileManager.createFile(atPath: stdoutURL.path, contents: nil),
              fileManager.createFile(atPath: stderrURL.path, contents: nil) else {
            throw DaemonError(message: "Could not create temporary helper output files.")
        }
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        try process.run()
        process.waitUntilExit()
        try? stdoutHandle.close()
        try? stderrHandle.close()
        let stdout = (try? Data(contentsOf: stdoutURL)) ?? Data()
        let stderr = (try? Data(contentsOf: stderrURL)) ?? Data()
        return ContainerTerminalProcessResult(terminationStatus: process.terminationStatus,
                                              stdout: stdout, stderr: stderr)
    }
}

@MainActor
protocol ContainerTerminalLaunching: AnyObject {
    func openInTerminal(_ request: ContainerTerminalRequest) async
        -> Result<ContainerTerminalReceipt, ContainerTerminalFailure>
}

/// Thin macOS adapter over the bundled `agent2ssh containers open` subcommand.
///
/// It resolves the helper through `DaemonSettings` (the same bundle rule as
/// the daemon client: `Contents/Helpers/agent2ssh` unless
/// `AGENT2SSH_NATIVE_CLI` is explicitly set) and never searches the user's
/// PATH for another `agent2ssh`. The helper re-discovers the target on this
/// host and reuses the Rust `container_terminal` validation/launch path.
@MainActor
final class ContainerTerminalLauncher: ContainerTerminalLaunching {
    let cli: URL
    let environment: [String: String]
    let runner: ContainerTerminalCommandRunner

    init(cli: URL, environment: [String: String],
         runner: ContainerTerminalCommandRunner = .live) {
        self.cli = cli
        self.environment = environment
        self.runner = runner
    }

    /// Resolve the helper from `DaemonSettings` without touching PATH. The
    /// child environment keeps the same profile and deliberately disables
    /// runtime service autostart: opening a terminal must not start a service.
    static func forBundle(environment: [String: String] = ProcessInfo.processInfo.environment,
                          runner: ContainerTerminalCommandRunner = .live) -> ContainerTerminalLauncher {
        let settings = try? DaemonSettings(environment: environment)
        let override = environment["AGENT2SSH_NATIVE_CLI"].flatMap { value -> URL? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        let cli = settings?.cli ?? override
            ?? Bundle.main.bundleURL.appending(path: "Contents/Helpers/agent2ssh")
        var childEnvironment = environment
        if let settings {
            childEnvironment["AGENT2SSH_CONFIG_DIR"] = settings.directory.path
            childEnvironment["AGENT2SSH_DAEMON_ADDR"] = settings.address
        }
        childEnvironment["AGENT2SSH_CONTAINER_AUTOSTART"] = "0"
        childEnvironment.removeValue(forKey: "AGENT2SSH_CONTAINER_RUNTIME")
        return ContainerTerminalLauncher(cli: cli, environment: childEnvironment, runner: runner)
    }

    func openInTerminal(_ request: ContainerTerminalRequest) async
        -> Result<ContainerTerminalReceipt, ContainerTerminalFailure> {
        if let issue = request.validationIssue {
            return .failure(ContainerTerminalFailure(kind: .invalidTarget, detail: issue,
                                                     code: "invalid_target"))
        }
        let cli = self.cli
        let environment = self.environment
        let runner = self.runner
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.perform(request, cli: cli,
                                                            environment: environment,
                                                            runner: runner))
            }
        }
    }

    nonisolated static func arguments(for request: ContainerTerminalRequest) -> [String] {
        var arguments = [
            "containers", "open",
            "--platform", request.platform,
            "--context", request.context,
            "--target-id", request.targetID,
            "--container-id", request.containerID,
            "--exec-binary", request.execBinary,
        ]
        if let namespace = request.namespace {
            arguments.append(contentsOf: ["--namespace", namespace])
        }
        if let instanceID = request.instanceID {
            arguments.append(contentsOf: ["--instance-id", instanceID])
        }
        for argument in request.execArgs {
            arguments.append("--exec-arg=\(argument)")
        }
        arguments.append("--json")
        return arguments
    }

    private struct OpenPayload: Decodable {
        let protocolVersion: Int?
        let ok: Bool?
        let code: String?
        let message: String?

        enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol"
            case ok
            case code
            case message
        }
    }

    nonisolated private static func summary(_ text: String, limit: Int = 240) -> String {
        let collapsed = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    nonisolated private static func looksLikeUsageError(_ stderr: String) -> Bool {
        let text = stderr.lowercased()
        return text.contains("unrecognized subcommand")
            || text.contains("unexpected argument")
            || text.contains("invalid value")
            || text.contains("usage: agent2ssh")
    }

    nonisolated static func perform(_ request: ContainerTerminalRequest, cli: URL,
                                    environment: [String: String],
                                    runner: ContainerTerminalCommandRunner)
        -> Result<ContainerTerminalReceipt, ContainerTerminalFailure> {
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            return .failure(ContainerTerminalFailure(kind: .helperMissing, detail: cli.path))
        }
        let arguments = arguments(for: request)
        let result: ContainerTerminalProcessResult
        do {
            result = try runner.run(cli, arguments, environment)
        } catch {
            return .failure(ContainerTerminalFailure(
                kind: .processFailed,
                detail: "couldn’t launch the bundled CLI helper: \(error.localizedDescription)"))
        }
        let stdoutText = String(decoding: result.stdout, as: UTF8.self)
        let stderrText = String(decoding: result.stderr, as: UTF8.self)
        let decoder = JSONDecoder()
        guard let payload = try? decoder.decode(OpenPayload.self, from: result.stdout),
              let protocolVersion = payload.protocolVersion else {
            let diagnostic = summary(stderrText.isEmpty ? stdoutText : stderrText)
            if result.terminationStatus == 2 || looksLikeUsageError(stderrText) {
                return .failure(ContainerTerminalFailure(
                    kind: .helperIncompatible,
                    detail: diagnostic.isEmpty ? "exit status \(result.terminationStatus)" : diagnostic))
            }
            return .failure(ContainerTerminalFailure(
                kind: .processFailed,
                detail: diagnostic.isEmpty ? "exit status \(result.terminationStatus)" : diagnostic))
        }
        guard protocolVersion == 1 else {
            return .failure(ContainerTerminalFailure(
                kind: .helperIncompatible,
                detail: "unsupported helper protocol \(protocolVersion)"))
        }
        let code = payload.code ?? ""
        let message = payload.message ?? ""
        if payload.ok == true, result.terminationStatus == 0, code == "launch_requested" {
            return .success(ContainerTerminalReceipt(code: code, message: message))
        }
        if payload.ok == false {
            let kind = ContainerTerminalFailure.Kind(cliCode: code)
            return .failure(ContainerTerminalFailure(kind: kind, detail: message,
                                                     code: code.isEmpty ? nil : code))
        }
        return .failure(ContainerTerminalFailure(
            kind: .protocolViolation,
            detail: "inconsistent helper result (exit \(result.terminationStatus), code \(code))",
            code: code.isEmpty ? nil : code))
    }
}
