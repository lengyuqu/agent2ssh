import Foundation
import Observation

/// The workspace-wide approval posture for agent surfaces.
///
/// The daemon still requires a human decision for built-in critical commands
/// and high-risk terminal input. Explicit prohibitions remain in force.
enum ApprovalMode: String, CaseIterable, Identifiable, Sendable {
    case ask
    case auto
    case full

    var id: String { rawValue }

    /// The wire value the daemon expects in `PUT /approval/mode`.
    var wireValue: String { rawValue }

    var title: String {
        switch self {
        case .ask: L("询问")
        case .auto: L("自动")
        case .full: L("完全放行审批")
        }
    }

    /// One line, in the user's language, that matches what the daemon does.
    var summary: String {
        switch self {
        case .ask: L("命中审批策略或高风险时请求人工确认。")
        case .auto: L("低、中风险自动放行；高风险仍需人工确认。")
        case .full: L("跳过常规审批。内置极高风险命令仍需确认，已阻止的自定义规则、门禁、限额和审计仍然生效。")
        }
    }

    /// The longer explanation shown where there is room for it. Deliberately says
    /// what `full` does *not* do, because "完全放行" reads like "关闭全部限制".
    var detail: String {
        switch self {
        case .ask:
            L("命中审批策略或被识别为高风险的命令会请求人工确认。force 不能代替人工确认。")
        case .auto:
            L("低、中风险自动放行。高风险和内置极高风险命令会请求人工确认。自定义禁止规则仍然生效。")
        case .full:
            L("Agent 的常规审批和高风险审批会跳过。交互终端的高风险命令和所有内置极高风险命令仍需确认。切换模式不会处理已有请求。")
        }
    }

    var symbol: String {
        switch self {
        case .ask: "questionmark.circle"
        case .auto: "bolt.badge.automatic"
        case .full: "exclamationmark.shield"
        }
    }

    /// True for the posture that must stay visibly flagged while it is in force.
    var isRisky: Bool { self == .full }

    /// Whether moving to `target` from this one needs an explicit confirmation.
    ///
    /// Only entering `full` does. Leaving it is a safety improvement and must stay
    /// one click, including from a folded sidebar — that is the whole point of the
    /// persistent badge.
    func requiresConfirmation(to target: ApprovalMode) -> Bool {
        target == .full && self != .full
    }
}

/// The daemon's answer to `GET /approval/mode`, plus the client's own knowledge of
/// whether that answer can be trusted.
struct ApprovalModeState: Equatable, Sendable {
    /// What the daemon last reported. Nil until a read succeeds.
    var mode: ApprovalMode?
    /// A mode string the daemon sent that this client does not know. Kept so the
    /// UI can say "unknown mode" instead of silently rendering `ask` — and so a
    /// newer daemon's mode is never rewritten to something older.
    var unknownMode: String?
    /// When the value was last read.
    var readAt: Date?
    /// A write is in flight.
    var writing = false
    /// The last write's reply never arrived. The value is not trusted until a read
    /// succeeds; nothing is retried automatically.
    var uncertain = false
    /// The last failure, for the panel to show.
    var error: String?

    var isKnown: Bool { mode != nil || unknownMode != nil }

    /// What to show. An unknown mode is never presented as a known one.
    var displayTitle: String {
        if let mode { return mode.title }
        if let unknownMode { return L("未知模式（\(unknownMode)）") }
        return L("状态未知")
    }

    /// Whether the risky badge should be shown. Only a *known* `full` counts: an
    /// unreadable state must not be presented as either safe or risky.
    var showsFullWarning: Bool { mode == .full }
}

/// An immutable plan for a confirmed posture change, bound to the daemon
/// instance and workspace generation observed when the dialog was opened.
struct ApprovalModePlan: Identifiable, Equatable, Sendable {
    let id: UUID
    let target: ApprovalMode
    let fromMode: ApprovalMode?
    let fromUnknownMode: String?
    let requiresConfirmation: Bool
    let revision: UUID?
    let generation: UUID?
}

enum ApprovalModePlanOutcome: Equatable, Sendable {
    case applied
    case rejected(String)
    case failed(String)
    case unknown(String)
}

/// UI-side lifecycle of the "enter full" confirmation. Both entries share this
/// model: an instance change immediately dismisses a pending plan and leaves an
/// explicit notice, and a confirmation is consumed once.
@MainActor @Observable
final class ApprovalModeConfirmationModel {
    private(set) var pending: ApprovalModePlan?
    private(set) var notice: String?

    func present(_ plan: ApprovalModePlan) {
        pending = plan
        notice = nil
    }

    func cancel() {
        pending = nil
    }

    func clearNotice() {
        notice = nil
    }

    func consume() -> ApprovalModePlan? {
        let plan = pending
        pending = nil
        return plan
    }

    /// Called by the view when `workspace.instanceToken` changes.
    func instanceDidChange() {
        if pending != nil {
            pending = nil
            notice = L("daemon 实例已变化，之前未确认的「完全放行审批」切换已失效，请重新读取状态后再次选择。")
        }
    }

    func report(_ outcome: ApprovalModePlanOutcome) {
        if case .rejected(let message) = outcome {
            notice = message
        }
    }
}
