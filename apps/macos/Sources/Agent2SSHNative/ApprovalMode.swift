import Foundation
import Observation

/// The workspace-wide approval posture for agent surfaces.
///
/// This is **not** the execution gate, not a single decision, not `force`, and
/// not terminal input. The daemon's `execution_control.rs` reads it in exactly one
/// place, to decide `needs_approval`:
///
/// ```text
/// full  → false                     (no card)
/// auto  → risk == High              (only high still asks)
/// ask   → policy match, or High without force
/// ```
///
/// Two boundaries that are easy to get wrong, both verified against the Rust:
///
/// * **`blocked` is decided before the posture is read.** A blocked command is
///   refused in all three modes; `full` is not "no oversight".
/// * **The gate and the rate limits run before authorization.** A paused gate
///   rejects in all three modes; switching posture cannot route around it.
///
/// So `full` means "skip the approval *card*", never "turn off the guards".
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
        case .full: L("跳过适用的审批卡片。已阻止的规则、执行门禁、限额和审计照常生效。")
        }
    }

    /// The longer explanation shown where there is room for it. Deliberately says
    /// what `full` does *not* do, because "完全放行" reads like "关闭全部限制".
    var detail: String {
        switch self {
        case .ask:
            L("按审批策略与风险等级判断：命中策略的请求、以及未加 force 的高风险命令会请求人工确认。不是所有命令都会弹卡。")
        case .auto:
            L("由现有风险规则决定：低风险与中风险自动放行，高风险仍然请求人工确认。被阻止的命令在任何模式下都不会执行。")
        case .full:
            L("跳过适用的审批请求，因此不会再出现审批卡片。但被阻止的命令、执行门禁暂停、执行限额和审计记录依然生效——这是「不再询问」，不是「取消全部限制」。切换模式也不会替你处理已经存在的审批请求。")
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
