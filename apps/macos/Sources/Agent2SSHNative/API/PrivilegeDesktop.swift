import Foundation

enum PrivilegeCapability {
    static let hosts = "hosts.privilege.v1"
    static let prompts = "prompts.privilege.v1"
    static let execute = "exec.privilege.v1"
}

// The local desktop binding accompanies every adapter call. AUTH-13 must
// enforce it against the service, including when an in-flight call returns.
struct PrivilegeDesktopScope: Hashable, Sendable {
    let workspace: UUID
    let revision: UUID
    let daemonInstanceID: String
}

enum PrivilegeCredentialState: String, Decodable, Sendable {
    case notConfigured = "not_configured"
    case configured, unavailable

    var label: String {
        switch self {
        case .notConfigured: L("未设置")
        case .configured: L("已设置")
        case .unavailable: L("凭据暂不可用")
        }
    }
}

struct HostPrivilegeState: Decodable, Equatable, Sendable {
    let host: String
    let revision: String
    let suPassword: PrivilegeCredentialState

    enum CodingKeys: String, CodingKey {
        case host, revision
        case suPassword = "su_password"
    }
}

struct HostPrivilegeUpdate: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case keep, clear, replace }
    let expectedRevision: String
    let suPassword: Action?

    var action: Action { suPassword ?? .keep }

    enum CodingKeys: String, CodingKey {
        case expectedRevision = "expected_revision"
        case suPassword = "su_password"
    }
}

/// In-process data, deliberately separate from both the v1 JSON and HostWrite.
struct HostPrivilegeReplacement: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let value: String
    var description: String { "<redacted su credential>" }
    var debugDescription: String { description }
}

enum HostPrivilegeWritePlan: Equatable, Sendable {
    case create(HostPrivilegeUpdate.Action)
    case update(HostPrivilegeUpdate)
}

enum HostPrivilegeWriteIssue: Error {
    case conflict, rejected, outcomeUnknown
}

@MainActor
protocol HostPrivilegeAdapter: AnyObject {
    func state(for host: Host, in scope: PrivilegeDesktopScope) async throws -> HostPrivilegeState
    // One write, including rename, profile and all changes. Create checks the
    // alias atomically. Update checks the returned revision, including keep.
    func write(_ host: HostWrite, plan: HostPrivilegeWritePlan, replacement: HostPrivilegeReplacement?,
               in scope: PrivilegeDesktopScope) async throws(HostPrivilegeWriteIssue)
}

struct PrivilegeOperationPlan: Decodable, Equatable, Sendable {
    struct Identity: Decodable, Equatable, Sendable {
        enum Mode: String, Decodable, Sendable { case login, privileged }
        enum Method: String, Decodable, Sendable { case sudo, su }
        let mode: Mode
        let method: Method?
        let targetAccount: String?

        enum CodingKeys: String, CodingKey {
            case mode, method
            case targetAccount = "target_account"
        }
    }

    let host: String
    let loginAccount: String
    let identity: Identity
    let command: String
    let source: String
    let reason: String?
    let changeID: String?
    let sideEffect: String?

    enum CodingKeys: String, CodingKey {
        case host, identity, command, source, reason
        case loginAccount = "login_account"
        case changeID = "change_id"
        case sideEffect = "side_effect"
    }
}

struct DesktopPrivilegeApproval: Decodable, Equatable, Sendable {
    struct Preview: Decodable, Equatable, Sendable {
        let plan: PrivilegeOperationPlan
        let effectiveRisk: String
        let decision: String
        let mayRequireUserInput: Bool

        enum CodingKeys: String, CodingKey {
            case plan, decision
            case effectiveRisk = "effective_risk"
            case mayRequireUserInput = "may_require_user_input"
        }
    }

    let daemonInstanceID: String
    let taskID: String
    let planID: String
    let approvalID: String
    let preview: Preview
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case daemonInstanceID = "daemon_instance_id"
        case taskID = "task_id"
        case planID = "plan_id"
        case approvalID = "approval_id"
        case preview
        case expiresAt = "expires_at"
    }
}

struct DesktopPrivilegePrompt: Decodable, Equatable, Sendable {
    struct Binding: Decodable, Hashable, Sendable {
        let daemonInstanceID: String
        let taskID: String
        let promptID: String
        let planID: String

        enum CodingKeys: String, CodingKey {
            case daemonInstanceID = "daemon_instance_id"
            case taskID = "task_id"
            case promptID = "prompt_id"
            case planID = "plan_id"
        }
    }

    enum Challenge: String, Decodable, Sendable {
        case accountPassword = "account_password"
        case oneTimeCode = "one_time_code"
    }

    enum SaveTarget: String, Decodable, Sendable {
        case loginPassword = "login_password"
        case suPassword = "su_password"

        var useLabel: String {
            switch self {
            case .loginPassword: L("使用已保存的登录账户密码")
            case .suPassword: L("使用已保存的 su 密码")
            }
        }

        var writeLabel: String {
            switch self {
            case .loginPassword: L("验证成功后保存为登录账户密码，用于 SSH 密码兜底和 sudo。")
            case .suPassword: L("验证成功后为此主机保存 su 密码。")
            }
        }
    }

    let binding: Binding
    let plan: PrivilegeOperationPlan
    let challenge: Challenge
    let expiresAt: Date
    let saveTarget: SaveTarget?

    enum CodingKeys: String, CodingKey {
        case binding, plan, challenge
        case expiresAt = "expires_at"
        case saveTarget = "save_target"
    }

    func offeredSaveTarget(credentialState: PrivilegeCredentialState?) -> SaveTarget? {
        guard challenge == .accountPassword, credentialState != .unavailable else { return nil }
        switch (plan.identity.mode, plan.identity.method, saveTarget) {
        case (.privileged, .su, .suPassword), (.privileged, .sudo, .loginPassword):
            return saveTarget
        case (.login, nil, .loginPassword):
            return saveTarget
        default:
            return nil
        }
    }
}

enum DesktopPrivilegeReceipt: String, Decodable, Sendable {
    case received, alreadyHandled = "already_handled", expired, stale
}

// Keep the answer outside every encodable task, notice, and activity type.
struct DesktopPrivilegeAnswer: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let value: String
    let saveTarget: DesktopPrivilegePrompt.SaveTarget?
    let allowReplacement: Bool
    var description: String { "<redacted verification answer>" }
    var debugDescription: String { description }
}

struct PrivilegeTask: Decodable, Equatable, Sendable {
    enum Status: String, Decodable, Sendable {
        case queued, waitingApproval = "waiting_approval", running, cancelling
        case succeeded, failed, rejected, timedOut = "timed_out", cancelled, unknown
    }

    enum Phase: String, Decodable, Sendable {
        case connecting, authenticating, waitingUser = "waiting_user", executing
    }

    enum BusinessStart: String, Decodable, Sendable { case no, yes, unknown }
    enum ApprovalBasis: String, Decodable, Sendable {
        case userApproved = "user_approved", modeSkipped = "mode_skipped"
    }

    struct Result: Decodable, Equatable, Sendable {
        let exitCode: Int
        enum CodingKeys: String, CodingKey { case exitCode = "exit_code" }
    }

    let taskID: String
    let status: Status
    let phase: Phase?
    let approval: ApprovalBasis?
    let commandStarted: BusinessStart
    let outcomeUnknown: Bool
    let waitingUserUntil: Date?
    let errorCode: String?
    let result: Result?

    enum CodingKeys: String, CodingKey {
        case status, phase, approval, result
        case taskID = "task_id"
        case commandStarted = "command_started"
        case outcomeUnknown = "outcome_unknown"
        case waitingUserUntil = "waiting_user_until"
        case errorCode = "error_code"
    }
}

/// Adapter-assembled desktop projection. These fields are not a new wire
/// envelope. Read the task and its matching pending management item together.
struct PrivilegeDesktopTask: Equatable, Identifiable, Sendable {
    let task: PrivilegeTask
    var approval: DesktopPrivilegeApproval? = nil
    var prompt: DesktopPrivilegePrompt? = nil
    var savedCredential: PrivilegeCredentialState? = nil
    var savedChoice: DesktopPrivilegePrompt.SaveTarget? = nil

    func offerSavedPassword(for prompt: DesktopPrivilegePrompt) -> DesktopPrivilegePrompt.SaveTarget? {
        guard prompt == self.prompt, prompt.challenge == .accountPassword,
              prompt.plan.identity.mode == .privileged, prompt.plan.identity.targetAccount == "root",
              task.approval != nil, savedCredential == .configured else { return nil }
        switch (prompt.plan.identity.method, savedChoice) {
        case (.sudo, .loginPassword), (.su, .suPassword): return savedChoice
        default: return nil
        }
    }

    var id: String { task.taskID }
}

@MainActor
protocol PrivilegeTaskAdapter: AnyObject {
    func snapshot(in scope: PrivilegeDesktopScope) async throws -> [PrivilegeDesktopTask]
    func decide(_ approval: DesktopPrivilegeApproval, decision: ApprovalNotificationDecision,
                in scope: PrivilegeDesktopScope) async throws
    func answer(_ answer: DesktopPrivilegeAnswer, for binding: DesktopPrivilegePrompt.Binding,
                in scope: PrivilegeDesktopScope) async throws -> DesktopPrivilegeReceipt
    func cancel(_ binding: DesktopPrivilegePrompt.Binding, in scope: PrivilegeDesktopScope) async throws
}


// Only a trusted adapter with the dedicated local management action may
// opt in. Receipt confirmation remains the same as for a manual answer.
@MainActor
protocol SavedPrivilegeTaskAdapter: PrivilegeTaskAdapter {
    func useSavedPassword(for binding: DesktopPrivilegePrompt.Binding,
                          in scope: PrivilegeDesktopScope) async throws -> DesktopPrivilegeReceipt
}
