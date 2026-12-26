import Foundation

/// Full definition accepted by the profile-local editor. Remote management
/// uses it for new values that the administrator typed over a trusted route.
/// Stored values are omitted from the remote snapshot and runtime catalog.
struct LocalEnvironmentDefinition: Codable, Equatable, Sendable {
    var id: String
    var description: String?
    var base: String?
    var distro: String?
    var cwd: String?
    var prelude: String?
    var env: [String: String]
}

struct LocalEnvironmentEditorSnapshot: Decodable, Sendable {
    let revision: String
    let definitions: [LocalEnvironmentDefinition]
    let diagnostic: String?
}

struct LocalEnvironmentEditorRequest: Encodable, Sendable {
    enum Action: String, Encodable, Sendable {
        case snapshot, save, delete
    }

    let action: Action
    var expectedRevision: String?
    var originalId: String?
    var definition: LocalEnvironmentDefinition?
    var id: String?
}

struct LocalEnvironmentEditorReply: Decodable, Sendable {
    let ok: Bool
    let snapshot: LocalEnvironmentEditorSnapshot?
    let code: String?
    let message: String?
}

enum LocalEnvironmentEditorError: LocalizedError {
    case profileChanged
    case refused(code: String?, message: String?)
    case duplicateVariable(String)
    case unnamedVariable

    var errorDescription: String? {
        switch self {
        case .profileChanged, .refused("profile_changed", _):
            L("本机配置已变化，请关闭编辑器后重新打开。")
        case .refused("conflict", _):
            L("environments.toml 已在别处修改。请刷新后重新编辑。")
        case .refused(_, let message):
            message ?? L("读取或更新本机环境失败。")
        case .duplicateVariable(let name):
            L("环境变量「\(name)」重复。")
        case .unnamedVariable:
            L("请为每个环境变量填写名称。")
        }
    }
}

struct LocalEnvironmentEditorTarget: Equatable, Identifiable {
    var id: UUID { generation }
    let generation: UUID
    let configDir: String

    var path: String { URL(fileURLWithPath: configDir).appending(path: "environments.toml").path }
}

extension Workspace {
    var localEnvironmentEditorTarget: LocalEnvironmentEditorTarget? {
        guard remoteServiceName == nil, canListLocalEnvironments,
              let helper = DaemonManagementCLI.bundled(),
              FileManager.default.isExecutableFile(atPath: helper.settings.cli.path),
              let reportedDirectory = daemonConfigDir,
              let daemonDirectory = AuditMaintenancePlan.canonicalDirectory(reportedDirectory),
              AuditMaintenancePlan.canonicalDirectory(helper.settings.directory.path) == daemonDirectory
        else { return nil }
        return LocalEnvironmentEditorTarget(generation: instanceToken, configDir: daemonDirectory)
    }

    func editLocalEnvironment(_ request: LocalEnvironmentEditorRequest,
                              target: LocalEnvironmentEditorTarget) async throws -> LocalEnvironmentEditorSnapshot {
        guard localEnvironmentEditorTarget == target, let helper = DaemonManagementCLI.bundled() else {
            throw LocalEnvironmentEditorError.profileChanged
        }
        // The catalog requires an unscoped admin token. Verify this binding
        // without routing the file or its values through HTTP.
        _ = try await localEnvironments()
        guard localEnvironmentEditorTarget == target else {
            throw LocalEnvironmentEditorError.profileChanged
        }
        let snapshot = try await helper.editLocalEnvironment(request, configDir: target.configDir)
        if request.action != .snapshot, localEnvironmentEditorTarget == target {
            await refreshLocalEnvironments()
        }
        return snapshot
    }
}
