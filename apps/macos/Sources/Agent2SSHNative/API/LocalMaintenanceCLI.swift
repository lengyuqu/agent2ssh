import Foundation

struct ConfigRepairPair: Decodable, Equatable, Identifiable, Sendable {
    let index: Int
    let createdAt: UInt64
    let secretsGeneration: UInt64
    var id: Int { index }
}

struct UnifiedPolicyValidation: Decodable, Equatable, Sendable {
    struct RiskRules: Decodable, Equatable, Sendable {
        let blocked: Int
        let high: Int
        let medium: Int
    }

    let valid: Bool
    let riskRules: RiskRules
    let approvalPolicies: Int
}

enum LocalMaintenanceAction: Equatable, Sendable {
    case restore(Int)
    case discard
    case clean

    func arguments(revision: String?) -> [String] {
        var arguments: [String]
        switch self {
        case .restore(let index): arguments = ["config-repair", "--restore-pair", String(index)]
        case .discard: arguments = ["config-repair", "--discard-pending"]
        case .clean: arguments = ["approvals", "clean"]
        }
        arguments.append("--review-json")
        if let revision {
            if self != .clean { arguments.append("--confirm") }
            arguments += ["--expected-revision", revision]
        } else if self == .clean {
            arguments.append("--dry-run")
        }
        return arguments
    }
}

struct LocalMaintenanceReview: Identifiable, Sendable {
    struct Restore: Decodable, Sendable {
        let index: Int
        let pair: ConfigRepairPair
        let hostsPairExists: Bool
        let secretsPairExists: Bool
        let hashesMatch: Bool
        let hasPendingCommit: Bool
    }

    struct Discard: Decodable, Sendable {
        let hasPending: Bool
        let canDiscard: Bool?
        let tmpExists: Bool
        let orphanAccounts: [String]
    }

    struct Clean: Decodable, Sendable {
        let dropped: Int
        let kept: Int
    }

    enum Preview: Sendable {
        case restore(Restore)
        case discard(Discard)
        case clean(Clean)

        var canApply: Bool {
            switch self {
            case .restore(let value):
                value.hostsPairExists && value.secretsPairExists && value.hashesMatch && !value.hasPendingCommit
            case .discard(let value): value.hasPending && value.canDiscard == true
            case .clean(let value): value.dropped > 0
            }
        }
    }

    let id = UUID()
    let action: LocalMaintenanceAction
    let revision: String
    let preview: Preview
}

enum LocalMaintenanceIssue: Error, Equatable {
    case missingHelper, unsupported, changed, unavailable, invalidPolicy, unknown

    var message: String {
        switch self {
        case .missingHelper: L("找不到随应用提供的 Agent2SSH 命令行工具。")
        case .unsupported: L("此版本的 Agent2SSH 命令行工具不支持此维护操作。")
        case .changed: L("本机数据已变化。请重新生成预览。")
        case .unavailable: L("无法读取本机维护信息。请核对配置目录和访问权限。")
        case .invalidPolicy: L("无法校验此策略文件。请核对文件是否存在、可读取，且为有效的 TOML 或 JSON。")
        case .unknown: L("无法确认维护操作的结果。请刷新并核对本机数据。")
        }
    }
}

/// File maintenance is delegated to the local CLI even when there is no daemon.
/// The same runner and resolved profile are used throughout review and apply.
struct LocalMaintenanceCLI: Sendable {
    private struct Reply<Preview: Decodable & Sendable>: Decodable, Sendable {
        let revision: String
        let applied: Bool
        let preview: Preview
    }

    let helper: DaemonManagementCLI

    var profile: URL { helper.settings.directory }

    func pairs() async throws -> [ConfigRepairPair] {
        try await invoke(["config-repair", "--list", "--json"])
    }

    func validatePolicy(path: URL? = nil) async throws -> UnifiedPolicyValidation {
        var arguments = ["policy", "validate", "--json"]
        if let path { arguments += ["--path", path.path] }
        let result: UnifiedPolicyValidation = try await invoke(arguments, failure: .invalidPolicy)
        guard result.valid else { throw LocalMaintenanceIssue.invalidPolicy }
        return result
    }

    func preview(_ action: LocalMaintenanceAction) async throws -> LocalMaintenanceReview {
        try await request(action, revision: nil)
    }

    func apply(_ review: LocalMaintenanceReview) async throws {
        guard review.preview.canApply else { throw LocalMaintenanceIssue.unavailable }
        _ = try await request(review.action, revision: review.revision)
    }

    private func request(_ action: LocalMaintenanceAction, revision: String?) async throws -> LocalMaintenanceReview {
        let arguments = action.arguments(revision: revision)
        let failure: LocalMaintenanceIssue = revision == nil ? .unavailable : .unknown
        switch action {
        case .restore(let index):
            let reply: Reply<LocalMaintenanceReview.Restore> = try await invoke(arguments, failure: failure)
            guard reply.preview.index == index, reply.preview.pair.index == index else { throw failure }
            return try review(action, reply: reply, expected: revision, preview: .restore(reply.preview))
        case .discard:
            let reply: Reply<LocalMaintenanceReview.Discard> = try await invoke(arguments, failure: failure)
            return try review(action, reply: reply, expected: revision, preview: .discard(reply.preview))
        case .clean:
            let reply: Reply<LocalMaintenanceReview.Clean> = try await invoke(arguments, failure: failure)
            return try review(action, reply: reply, expected: revision, preview: .clean(reply.preview))
        }
    }

    private func review<Payload>(
        _ action: LocalMaintenanceAction, reply: Reply<Payload>, expected: String?,
        preview: LocalMaintenanceReview.Preview
    ) throws -> LocalMaintenanceReview {
        guard reply.applied == (expected != nil),
              expected.map({ reply.revision == $0 }) ?? (!preview.canApply || !reply.revision.isEmpty) else {
            throw expected == nil ? LocalMaintenanceIssue.unsupported : .unknown
        }
        return LocalMaintenanceReview(action: action, revision: reply.revision, preview: preview)
    }

    private func invoke<T: Decodable & Sendable>(
        _ arguments: [String], failure: LocalMaintenanceIssue = .unavailable
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            let result: RemoteDaemonProcessResult
            do {
                result = try helper.runner.run(helper.settings.cli, arguments, helper.environment, 15)
            } catch RemoteDaemonIssue.missingHelper {
                throw LocalMaintenanceIssue.missingHelper
            } catch {
                throw failure
            }
            if result.exitStatus == 2 { throw LocalMaintenanceIssue.unsupported }
            if result.exitStatus != 0 {
                let detail = String(decoding: result.stderr, as: UTF8.self)
                if detail.contains("changed since preview") || detail.contains("changed since the preview")
                    || detail.contains("pending config commit disappeared") {
                    throw LocalMaintenanceIssue.changed
                }
                throw failure
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let value = try? decoder.decode(T.self, from: result.stdout) else {
                throw failure == .unknown ? failure : .unsupported
            }
            return value
        }.value
    }
}
