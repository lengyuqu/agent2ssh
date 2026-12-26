import Foundation

struct LocalDaemonBinding: Codable, Equatable, Sendable {
    let pid: Int
    let instanceId: String
    let configId: String
    let configDir: String
    let address: String
}

struct LocalDaemonStatus: Decodable, Equatable, Sendable {
    enum State: String, Decodable, Sendable {
        case ready, stale, unverified
        case notRunning = "not_running"

        var label: String {
            switch self {
            case .ready: L("可确认本地进程")
            case .stale: L("本地 PID 记录已过期")
            case .unverified: L("本地进程身份待核对")
            case .notRunning: L("本地服务未运行")
            }
        }
    }

    let state: State
    let configDir: String
    let address: String
    let pid: Int?
    let staleInstance: String?
    let binding: LocalDaemonBinding?
}

enum LocalDaemonAction: String, Sendable {
    case stop, restart

    var label: String {
        switch self {
        case .stop: L("停止本地服务")
        case .restart: L("重启本地服务")
        }
    }
}

struct LocalDaemonReceipt: Decodable, Sendable {
    enum Outcome: String, Decodable, Sendable {
        case refused, unknown, stopped, restarted
        case stoppedStartFailed = "stopped_start_failed"

        var message: String {
            switch self {
            case .refused: L("本地服务身份或配置已变化，或无法验证该操作。请刷新状态。")
            case .unknown: L("本地服务操作结果待确认。刷新状态后核对实际进程。")
            case .stopped: L("已确认原本地进程停止。")
            case .restarted: L("已确认新的本地服务实例。")
            case .stoppedStartFailed: L("原本地进程已停止，未确认新实例启动。请核对状态后再启动。")
            }
        }
    }

    let outcome: Outcome
    let status: LocalDaemonStatus?
}

struct RemoteRegistrySnapshot: Decodable, Equatable, Sendable {
    struct Entry: Decodable, Equatable, Identifiable, Sendable {
        enum Credential: String, Decodable, Sendable {
            case environment, token

            var label: String {
                switch self {
                case .environment: L("环境变量引用")
                case .token: L("直接令牌")
                }
            }
        }

        let alias: String
        let origin: String?
        let credential: Credential
        var id: String { alias }
    }

    let revision: String
    let entries: [Entry]
}

enum DaemonManagementIssue: String, Error, Decodable, Sendable {
    case missingHelper, unsupported, unavailable, unreadable, changed, duplicate, invalid
    case writeFailed = "write_failed"

    var message: String {
        switch self {
        case .missingHelper: RemoteDaemonIssue.missingHelper.message
        case .unsupported: RemoteDaemonIssue.unsupportedCLI.message
        case .unavailable: L("服务管理状态暂不可用。请刷新后重试。")
        case .unreadable: RemoteDaemonIssue.configurationUnreadable.message
        case .changed: RemoteDaemonIssue.configurationChanged.message
        case .duplicate: L("已有同名远程服务。请选择一个不同的别名。")
        case .invalid: L("远程服务的别名、地址或凭据设置无效。")
        case .writeFailed: L("无法保存 remotes.toml。请检查配置目录权限。")
        }
    }
}

struct RemoteRegistryEdit: Encodable, Sendable {
    enum Operation: String, Encodable, Sendable { case add, edit, delete }

    struct Credential: Encodable, Sendable {
        enum Mode: String, Encodable, Sendable { case keep, token, environment }
        let mode: Mode
        let token: String?
        let variable: String?
    }

    let expectedRevision: String
    let operation: Operation
    let originalAlias: String?
    let alias: String
    let url: String?
    let credential: Credential?
}

struct DaemonManagementCLI: Sendable {
    private struct RegistryReply: Decodable, Sendable {
        let ok: Bool
        let snapshot: RemoteRegistrySnapshot?
        let error: DaemonManagementIssue?
    }

    let settings: DaemonSettings
    let environment: [String: String]
    let runner: RemoteDaemonProcessRunner

    init(settings: DaemonSettings, environment: [String: String],
         runner: RemoteDaemonProcessRunner = .live) {
        self.settings = settings
        self.runner = runner
        var child = environment
        child["AGENT2SSH_CONFIG_DIR"] = settings.directory.path
        child["AGENT2SSH_DAEMON_ADDR"] = settings.address
        child["AGENT2SSH_QUIET"] = "1"
        child.removeValue(forKey: "COMPLETE")
        self.environment = child
    }

    static func bundled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
        guard let settings = try? DaemonSettings(environment: environment) else { return nil }
        return Self(settings: settings, environment: environment)
    }

    func localStatus() async throws -> LocalDaemonStatus {
        let status: LocalDaemonStatus = try await invoke(["daemon", "lifecycle", "status"])
        guard matchesProfile(status.configDir) else { throw DaemonManagementIssue.unavailable }
        return status
    }

    struct RotationPlan: Decodable, Identifiable {
        let configDir: String
        let revision: String
        let exists: Bool
        var id: String { revision }
    }

    func rotationPlan() async throws -> RotationPlan {
        let status = try await localStatus()
        guard status.state == .notRunning else { throw DaemonManagementIssue.changed }
        let plan: RotationPlan = try await invoke(["daemon", "rotate-token", "--dry-run", "--json"])
        guard matchesProfile(plan.configDir), plan.exists else { throw DaemonManagementIssue.unavailable }
        return plan
    }

    func rotate(_ plan: RotationPlan) async throws {
        struct Reply: Decodable { let rotated: Bool }
        guard matchesProfile(plan.configDir), (try await localStatus()).state == .notRunning else {
            throw DaemonManagementIssue.changed
        }
        let reply: Reply = try await invoke(["daemon", "rotate-token", "--json", "--expected-revision", plan.revision])
        guard reply.rotated else { throw DaemonManagementIssue.writeFailed }
    }

    func localApply(_ action: LocalDaemonAction, binding: LocalDaemonBinding) async throws -> LocalDaemonReceipt {
        guard matchesProfile(binding.configDir) else { throw DaemonManagementIssue.unavailable }
        let result: LocalDaemonReceipt = try await invoke(
            ["daemon", "lifecycle", action.rawValue], input: try encode(binding), timeout: 30
        )
        if let status = result.status, !matchesProfile(status.configDir) {
            return LocalDaemonReceipt(outcome: .unknown, status: nil)
        }
        return result
    }

    func doctor(alias: String?, registryRevision: String?) async throws -> ServiceDoctorReport {
        if let alias { try await checkDoctorRegistration(alias, revision: registryRevision) }
        let arguments = ["doctor", "--json"] + (alias.map { ["--daemon=\($0)"] } ?? [])
        let process = try await Task.detached(priority: .userInitiated) {
            try runner.run(settings.cli, arguments, environment, 25)
        }.value
        try Task.checkCancellation()
        if let alias { try await checkDoctorRegistration(alias, revision: registryRevision) }
        return ServiceDoctorReport(process: process, alias: alias)
    }

    private func checkDoctorRegistration(_ alias: String, revision: String?) async throws {
        let current = try await registry()
        guard current.revision == revision, current.entries.contains(where: { $0.alias == alias }) else {
            throw DaemonManagementIssue.changed
        }
    }

    func registry() async throws -> RemoteRegistrySnapshot {
        let reply: RegistryReply = try await invoke(["daemon", "registry", "list"])
        guard reply.ok, let snapshot = reply.snapshot else { throw reply.error ?? .unavailable }
        return snapshot
    }

    func apply(_ edit: RemoteRegistryEdit) async throws {
        let reply: RegistryReply = try await invoke(["daemon", "registry", "apply"], input: try encode(edit))
        if !reply.ok { throw reply.error ?? DaemonManagementIssue.unavailable }
    }

    func editLocalEnvironment(_ request: LocalEnvironmentEditorRequest,
                              configDir: String) async throws -> LocalEnvironmentEditorSnapshot {
        guard matchesProfile(configDir) else { throw LocalEnvironmentEditorError.profileChanged }
        let result: LocalEnvironmentEditorReply = try await invoke(
            ["local-environments", "edit", "--expected-config-dir", configDir, "--json"],
            input: try encode(request))
        guard result.ok, let snapshot = result.snapshot else {
            throw LocalEnvironmentEditorError.refused(code: result.code, message: result.message)
        }
        return snapshot
    }

    private func matchesProfile(_ path: String) -> Bool {
        let actual = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        let expected = settings.directory.resolvingSymlinksInPath().standardizedFileURL
        return actual.path == expected.path
    }

    private func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try encoder.encode(value)
    }

    private func invoke<T: Decodable & Sendable>(_ arguments: [String], input: Data? = nil,
                                                 timeout: TimeInterval = 12) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            let response: RemoteDaemonProcessResult
            do {
                response = try runner.run(settings.cli, arguments, environment, timeout, input: input)
            } catch RemoteDaemonIssue.missingHelper {
                throw DaemonManagementIssue.missingHelper
            }
            if response.exitStatus == 2 { throw DaemonManagementIssue.unsupported }
            guard response.exitStatus == 0 else { throw DaemonManagementIssue.unavailable }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let value = try? decoder.decode(T.self, from: response.stdout) else {
                throw DaemonManagementIssue.unsupported
            }
            return value
        }.value
    }
}
