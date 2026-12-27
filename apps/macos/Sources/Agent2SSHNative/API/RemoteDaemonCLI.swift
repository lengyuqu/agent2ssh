import CryptoKit
import Foundation

struct RemoteDaemonService: Decodable, Identifiable, Equatable, Sendable {
    struct Compatibility: Decodable, Equatable, Sendable {
        enum Status: String, Sendable {
            case matchingProtocol = "matching_protocol"
            case minorDifference = "minor_difference"
            case majorMismatch = "major_mismatch"
            case invalidRemoteVersion = "invalid_remote_version"
            case unknownRemoteVersion = "unknown_remote_version"
        }

        let localVersion: String
        let remoteVersion: String?
        let compatible: Bool
        // An older helper or a newer, unrecognized outcome can still report
        // its original compatible flag. Swift never reclassifies version parts.
        private let status: String?

        var outcome: Status? { status.flatMap(Status.init(rawValue:)) }

        var decision: String {
            switch outcome {
            case .matchingProtocol, .minorDifference: L("版本兼容")
            case .majorMismatch, .invalidRemoteVersion: L("版本不兼容")
            case .unknownRemoteVersion: L("远程版本未知")
            case nil:
                if remoteVersion == nil { L("远程版本未知") }
                else { compatible ? L("版本兼容") : L("版本不兼容") }
            }
        }

        var difference: String {
            switch outcome {
            case .matchingProtocol: L("主版本和次版本一致。")
            case .minorDifference: L("次版本不同，部分功能可能有差异。")
            case .majorMismatch: L("主版本不同，协议不兼容。")
            case .invalidRemoteVersion: L("远程服务返回的版本格式无效。")
            case .unknownRemoteVersion: L("健康端点没有返回版本。")
            case nil: L("当前 CLI 未提供版本差异详情。")
            }
        }

        var nextStep: String {
            switch outcome {
            case .matchingProtocol: L("可以继续使用该服务。")
            case .minorDifference: L("如需使用某项功能，请检查服务能力或统一次版本。")
            case .majorMismatch: L("请将远程服务和本机 CLI 更新到相同主版本。")
            case .invalidRemoteVersion, .unknownRemoteVersion: L("请检查远程服务的健康端点并重试。")
            case nil: L("请更新本机应用及随附 CLI 后重新检查。")
            }
        }
    }

    let alias: String
    let origin: String?
    let connected: Bool
    private(set) var versionCompatibility: Compatibility?

    var id: String { alias }
    var isLocal: Bool { alias == "localhost" }
    var canReadRemoteHosts: Bool { !isLocal && origin != nil && connected }
    var canExecute: Bool {
        canReadRemoteHosts && versionCompatibility?.compatible == true
            && RemoteDaemonCLI.displayVersion(versionCompatibility?.remoteVersion) != nil
    }

    func withCompatibility(_ compatibility: Compatibility) -> Self {
        var updated = self
        updated.versionCompatibility = compatibility
        return updated
    }

    private enum CodingKeys: String, CodingKey { case alias, url, connected, versionCompatibility }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        alias = try values.decode(String.self, forKey: .alias)
        origin = RemoteDaemonCLI.displayOrigin(try values.decode(String.self, forKey: .url))
        connected = try values.decode(Bool.self, forKey: .connected)
        versionCompatibility = try values.decodeIfPresent(Compatibility.self, forKey: .versionCompatibility)
    }
}

struct RemoteDaemonSummary: Decodable, Equatable, Sendable {
    struct Health: Decodable, Equatable, Sendable {
        let version: String?
        let uptimeSecs: UInt64?
    }

    let alias: String
    let connected: Bool
    let hostCount: Int?
    let health: Health?
}

struct RemoteDaemonDiagnostic: Decodable, Equatable, Sendable {
    enum Status: String, Decodable, Sendable {
        case ok, warning, error

        var label: String {
            switch self {
            case .ok: L("通过")
            case .warning: L("有警告")
            case .error: L("失败")
            }
        }
    }

    struct Check: Decodable, Equatable, Sendable {
        let name: String
        let status: Status

        var label: String? {
            switch name {
            case "TCP connectivity": L("TCP 连通性")
            case "TLS handshake": L("TLS 握手")
            case "Token configured": L("访问凭据")
            case "Authentication": L("健康端点响应")
            case "Version": L("版本兼容性")
            case "Latency": L("响应延迟")
            default: nil
            }
        }
    }

    let alias: String
    let overallStatus: Status
    let checks: [Check]
}

enum RemoteDaemonIssue: Error, Equatable, Sendable {
    case missingHelper, unsupportedCLI, configurationUnreadable, configurationChanged
    case targetChanged, timedOut, unavailable, incompatible

    enum Refusal: Equatable, Sendable {
        case authorization, scope, approvalRejected, approvalExpired, gatePaused, hostMissing, rateLimited

        var message: String {
            switch self {
            case .authorization: L("远程服务要求审批或策略禁止执行此命令。")
            case .scope: L("远程服务的访问范围禁止此主机或命令。")
            case .approvalRejected: L("远程服务的审批者已拒绝此命令。")
            case .approvalExpired: L("远程服务的审批请求已过期。")
            case .gatePaused: L("远程服务已暂停执行。")
            case .hostMissing: L("远程服务已无法找到该主机。")
            case .rateLimited: L("远程服务已达到执行限额。")
            }
        }
    }

    var message: String {
        switch self {
        case .missingHelper: L("随附的 Agent2SSH CLI 不可用。请检查应用安装。")
        case .unsupportedCLI: L("CLI 不支持此面板所需的接口。请更新应用及随附 CLI 后重试。")
        case .configurationUnreadable: L("无法读取 remotes.toml。请检查文件和权限后刷新。")
        case .configurationChanged: L("remotes.toml 已变化。请刷新服务、重新选择并预览。")
        case .targetChanged: L("确认期间目标或命令已变化。请重新核对并预览。")
        case .timedOut: L("请求超时。请检查服务后刷新。")
        case .unavailable: L("请求失败。请检查服务、remotes.toml 或访问范围后重试。")
        case .incompatible: L("远程服务版本未确认兼容。请检查版本后刷新服务。")
        }
    }
}

struct RemoteDaemonRegistryRevision: Equatable, Sendable {
    let digest: Data
    let modifiedAt: Date?
    let fileNumber: UInt64?
}

struct RemoteDaemonCLI: Sendable {
    struct Catalog: Sendable {
        let services: [RemoteDaemonService]
        let revision: RemoteDaemonRegistryRevision?
    }

    struct Execution: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case completed(Int)
            case refused(RemoteDaemonIssue.Refusal)
            case stopped
            case unknown
        }

        let status: Status
        let actualCommand: String?
        let stdout: String
        let stderr: String
        let truncated: Bool
    }

    let settings: DaemonSettings
    let environment: [String: String]
    let runner: RemoteDaemonProcessRunner

    init(settings: DaemonSettings, environment: [String: String],
         runner: RemoteDaemonProcessRunner = .live) {
        self.settings = settings
        var child = environment
        child["AGENT2SSH_CONFIG_DIR"] = settings.directory.path
        child["AGENT2SSH_DAEMON_ADDR"] = settings.address
        child["AGENT2SSH_QUIET"] = "1"
        child.removeValue(forKey: "COMPLETE")
        self.environment = child
        self.runner = runner
    }

    static func bundled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        guard let settings = try? DaemonSettings(environment: environment) else { return nil }
        return Self(settings: settings, environment: environment)
    }

    func catalog() async throws -> Catalog {
        let revision = try await registryRevision()
        let entries: [RemoteDaemonService] = try await read(["daemon", "list", "--json"], revision: revision,
                                                           timeout: 45)
        let aliases = entries.map(\.alias)
        guard aliases.contains("localhost"), Set(aliases).count == aliases.count,
              aliases.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw RemoteDaemonIssue.unsupportedCLI
        }
        return Catalog(services: entries, revision: revision)
    }

    func summary(for target: RemoteDaemonService, revision: RemoteDaemonRegistryRevision?) async throws
        -> RemoteDaemonSummary {
        struct Summary: Decodable, Sendable { let daemons: [RemoteDaemonSummary] }
        let view: Summary = try await read(["daemon", "view", "--json"], revision: revision, timeout: 55)
        guard let entry = view.daemons.first(where: { $0.alias == target.alias }) else {
            throw RemoteDaemonIssue.targetChanged
        }
        return entry
    }

    func diagnostics(for target: RemoteDaemonService, revision: RemoteDaemonRegistryRevision?) async throws
        -> RemoteDaemonDiagnostic {
        try requireRemote(target)
        let result: RemoteDaemonDiagnostic = try await read(
            ["doctor", "--daemon=\(target.alias)", "--json"], revision: revision, timeout: 20
        )
        guard result.alias == target.alias else { throw RemoteDaemonIssue.targetChanged }
        return result
    }

    func version(for target: RemoteDaemonService, revision: RemoteDaemonRegistryRevision?) async throws
        -> RemoteDaemonService.Compatibility {
        try requireRemote(target)
        return try await read(
            ["daemon", "version-check", "--alias=\(target.alias)", "--json"], revision: revision
        )
    }

    func hosts(for target: RemoteDaemonService, revision: RemoteDaemonRegistryRevision?) async throws -> [Host] {
        try requireRemote(target)
        let profiles: [Host] = try await read(
            ["--daemon=\(target.alias)", "host", "list", "--json"], revision: revision
        )
        let names = profiles.map(\.name)
        guard Set(names).count == names.count else { throw RemoteDaemonIssue.unsupportedCLI }
        // These identifiers are reserved for local execution paths in the shared core.
        return profiles.filter { !$0.name.isEmpty && !$0.name.contains("\0")
            && $0.name != "local" && !$0.name.hasPrefix("local:") }
    }

    func execute(_ plan: RemoteDaemonExecutionPlan) async throws -> Execution {
        try requireRemote(plan.service)
        guard plan.service.canExecute else { throw RemoteDaemonIssue.incompatible }
        let response = try await invoke([
            "--daemon=\(plan.service.alias)", "exec", "--json", "--max-output-bytes", "65536",
            "--", plan.host.name, plan.command,
        ], revision: plan.revision, timeout: 75)

        if response.exitStatus == 2 { throw RemoteDaemonIssue.unsupportedCLI }
        let decoder = Self.decoder()
        if response.exitStatus == 0, let result = try? decoder.decode(ExecResult.self, from: response.stdout),
           result.host == plan.host.name, !result.command.isEmpty {
            return Execution(status: result.exitCode.map(Execution.Status.completed) ?? .unknown,
                             actualCommand: result.command == plan.command ? nil : Self.output(result.command),
                             stdout: Self.output(result.stdout), stderr: Self.output(result.stderr),
                             truncated: result.truncated)
        }

        struct Failure: Decodable {
            let code: String?
            let error: String?
            let timedOut: Bool?
            let processStopped: Bool?
            let partialStdout: String?
            let partialStderr: String?
            let details: Details?

            struct Details: Decodable { let truncated: Bool? }
        }
        let envelope = try? decoder.decode(FailureEnvelope.self, from: response.stdout)
        let prefix = Data("Remote daemon error: ".utf8)
        // The shipped CLI writes remote HTTP failures as one JSON line on stderr,
        // even when exec was called with --json. Never surface the wire text.
        let line = response.stderr.split(separator: 0x0A).last { $0.starts(with: prefix) }
        let error = line.flatMap { try? decoder.decode(Failure.self, from: Data($0.dropFirst(prefix.count))) }
        if let error, error.timedOut == true {
            return Execution(status: error.processStopped == true ? .stopped : .unknown,
                             actualCommand: nil, stdout: Self.output(error.partialStdout ?? ""),
                             stderr: Self.output(error.partialStderr ?? ""),
                             truncated: error.details?.truncated == true)
        }
        let refusal = Self.refusal(code: error?.code ?? envelope?.error.code,
                                   message: error?.error ?? envelope?.error.message)
        return Execution(status: refusal.map(Execution.Status.refused) ?? .unknown, actualCommand: nil,
                         stdout: "", stderr: "", truncated: false)
    }

    func registryRevision() async throws -> RemoteDaemonRegistryRevision? {
        let directory = settings.directory
        return try await Task.detached {
            try Self.registryRevision(in: directory)
        }.value
    }

    private func requireRemote(_ target: RemoteDaemonService) throws {
        guard !target.isLocal, target.origin != nil else { throw RemoteDaemonIssue.targetChanged }
    }

    struct FailureEnvelope: Decodable {
        struct Detail: Decodable {
            let code: String
            let message: String?
        }
        let error: Detail
    }

    private func read<T: Decodable & Sendable>(_ args: [String], revision: RemoteDaemonRegistryRevision?,
                                    timeout: TimeInterval = 12) async throws -> T {
        let result = try await invoke(args, revision: revision, timeout: timeout)
        guard try await registryRevision() == revision else { throw RemoteDaemonIssue.configurationChanged }
        switch result.exitStatus {
        case 0: break
        case 2: throw RemoteDaemonIssue.unsupportedCLI
        default:
            let failure = try? Self.decoder().decode(FailureEnvelope.self, from: result.stdout)
            if failure?.error.code == "timeout" { throw RemoteDaemonIssue.timedOut }
            throw RemoteDaemonIssue.unavailable
        }
        guard let value = try? Self.decoder().decode(T.self, from: result.stdout) else {
            throw RemoteDaemonIssue.unsupportedCLI
        }
        return value
    }

    private func invoke(_ args: [String], revision: RemoteDaemonRegistryRevision?, timeout: TimeInterval)
        async throws -> RemoteDaemonProcessResult {
        try await Task.detached(priority: .userInitiated) {
            guard try Self.registryRevision(in: settings.directory) == revision else {
                throw RemoteDaemonIssue.configurationChanged
            }
            return try runner.run(settings.cli, args, environment, timeout)
        }.value
    }

    private static func registryRevision(in directory: URL) throws -> RemoteDaemonRegistryRevision? {
        let path = directory.appending(path: "remotes.toml").resolvingSymlinksInPath()
        do {
            let data = try Data(contentsOf: path)
            let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
            return RemoteDaemonRegistryRevision(
                digest: Data(SHA256.hash(data: data)),
                modifiedAt: attributes[.modificationDate] as? Date,
                fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            )
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain,
               error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError { return nil }
            throw RemoteDaemonIssue.configurationUnreadable
        }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    static func displayOrigin(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw), let scheme = url.scheme,
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = url.port
        return origin.string
    }

    static func displayVersion(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 48,
              raw.wholeMatch(of: /[vV]?[0-9]+(?:\.[0-9]+)+(?:[-+][A-Za-z0-9.-]+)?/) != nil else {
            return nil
        }
        return raw
    }

    private static func output(_ value: String) -> String {
        LogTailSanitizer.sanitize(value)
    }

    private static func refusal(code: String?, message: String?) -> RemoteDaemonIssue.Refusal? {
        switch code {
        case "approval_rejected": return .approvalRejected
        case "approval_timed_out": return .approvalExpired
        case "gate_paused": return .gatePaused
        case "host_not_found": return .hostMissing
        case "rate_limited": return .rateLimited
        case "policy_denied", "command_blocked", "force_required", "approval_required": return .authorization
        default: break
        }

        // Some preflight failures have prose only. Match the known categories,
        // retaining neither the diagnostic nor its command/credential parameters.
        guard let text = message?.lowercased() else { return nil }
        if text.hasPrefix("command rejected by approver") { return .approvalRejected }
        if text.hasPrefix("approval request timed out") { return .approvalExpired }
        if text.hasPrefix("execution gate paused") { return .gatePaused }
        if text.hasPrefix("execution limit exceeded") { return .rateLimited }
        if text.hasPrefix("command blocked") || text.hasSuffix("requires force=true") { return .authorization }
        if text.hasPrefix("host '"), text.contains("allowed hosts list") || text.contains("allowed tags") {
            return .scope
        }
        if text.hasPrefix("command '"), text.contains(" is denied by pattern ")
            || text.hasSuffix("allowed command pattern") { return .scope }
        return nil
    }
}
