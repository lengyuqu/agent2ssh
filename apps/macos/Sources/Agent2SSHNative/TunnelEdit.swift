import Foundation

/// How an edit has to be sequenced, worked out before anything is sent.
///
/// The daemon has no atomic replace: `POST /forwards` creates, `DELETE` removes,
/// and `POST /forwards/{id}/stop|start` toggles a rule in place. The order of
/// those calls *is* the recovery mechanism, so it is decided up front from two
/// facts — whether the replacement needs the port the original's listener is
/// holding, and whether the original is supposed to be running afterwards.
enum TunnelEditPlan: Equatable, Sendable {
    /// Nothing is in the way: create the replacement, confirm it, then remove
    /// the original. A failed create leaves the original untouched and still
    /// serving traffic.
    case createThenRemove
    /// The replacement needs the port the original holds: stop the original
    /// (its record survives a stop), create, and start it again if the create
    /// cannot be completed.
    case stopCreateRemove
    /// The original was stopped, so nothing contends — but the user's stopped
    /// state is kept by stopping the replacement once it is confirmed.
    case createRemoveKeepStopped
}

enum TunnelEditPlanner {
    /// - Parameters:
    ///   - listeningPort: the port the original is *actually* bound to, or `nil`
    ///     when it is not listening. For a `bind_port == 0` rule this is the only
    ///     place the real port exists, so contention is decided from it and never
    ///     from the configured `0`.
    ///   - stateKnown: whether this rule's live state is knowable at all. When it
    ///     is not — an old daemon without `forwards.stats`, or a rule whose
    ///     statistics have not arrived — the port cannot be known, so the
    ///     stop-first plan is used: stopping is idempotent and releases whatever
    ///     the rule happens to be holding.
    static func plan(original: ForwardRule, listeningPort: Int?,
                     stateKnown: Bool, request: ForwardAddRequest) -> TunnelEditPlan {
        guard stateKnown else { return .stopCreateRemove }
        guard let port = listeningPort else { return .createRemoveKeepStopped }
        // A request for an OS-assigned port can never collide with the listener
        // that is already bound: the OS picks one that is free.
        guard request.bindPort != TunnelDraft.automaticPort else { return .createThenRemove }
        return request.bindPort == port ? .stopCreateRemove : .createThenRemove
    }
}

extension TunnelEditPlanner {
    /// Which rules in `rules` could be the replacement this client just asked
    /// for — the ownership check for a create whose reply was lost.
    ///
    /// Deliberately strict: every field the request carries has to match, and a
    /// rule that already existed before the edit is never a candidate. A name
    /// is not part of the match because the daemon assigns the id and the client
    /// never sees it in advance, so "a rule with these exact five fields that
    /// was not there a moment ago" is the only claim that can be made without
    /// guessing. More than one match is *not* resolved by picking one: the
    /// caller has to tell the user to check.
    static func claim(_ request: ForwardAddRequest, via: String?, rules: [ForwardRule],
                      excluding known: Set<UUID>) -> [ForwardRule] {
        rules.filter { rule in
            !known.contains(rule.id)
                && rule.host == request.host
                && rule.direction == request.direction
                && rule.bindPort == request.bindPort
                && rule.targetHost == request.targetHost
                && rule.targetPort == request.targetPort
                && rule.via == via
        }
    }
}

/// Which call an edit failed on, so the report can name it instead of saying
/// "editing failed".
enum TunnelEditStep: String, Equatable, Sendable {
    case readingState
    case stoppingOriginal
    case creatingReplacement
    case verifyingReplacement
    case removingOriginal
    case restoringOriginal
    case preservingStoppedState

    var title: String {
        switch self {
        case .readingState: L("读取原规则")
        case .stoppingOriginal: L("停止原规则")
        case .creatingReplacement: L("创建新规则")
        case .verifyingReplacement: L("核对新规则")
        case .removingOriginal: L("移除原规则")
        case .restoringOriginal: L("恢复原规则")
        case .preservingStoppedState: L("保持原规则的停止状态")
        }
    }
}

/// What an edit actually left behind.
///
/// The point of this type is that "the edit failed" is not a usable answer: the
/// user needs to know whether the tunnel they had is still there, whether a
/// second rule now exists, and what is listening. Every field is filled from a
/// read of the daemon, never from an assumption about how a request went.
struct TunnelEditReport: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// The replacement exists, is listening, and the original is gone.
        case replaced
        /// The replacement is live, but the original could not be removed. Two
        /// rules exist now and the user has to choose.
        case replacedOriginalRemains
        /// The original is intact. A replacement may also exist — see
        /// `replacement` — but the edit did not complete.
        case originalKept
        /// The original is gone and no replacement exists: the port is unbound.
        case originalLost
        /// The rule was already gone before the edit started; nothing changed.
        case originalMissing
        /// The daemon's state could not be established. The user must check.
        case unresolved

        var isSuccess: Bool { self == .replaced }

        var title: String {
            switch self {
            case .replaced: L("隧道已替换")
            case .replacedOriginalRemains: L("新规则已建立，但旧规则仍在")
            case .originalKept: L("编辑未完成，原规则保留")
            case .originalLost: L("旧规则已移除，新规则未建立")
            case .originalMissing: L("要编辑的隧道已不存在")
            case .unresolved: L("编辑结果待确认")
            }
        }
    }

    let outcome: Outcome
    /// The rule as it was before the edit — the full configuration, so a
    /// recovery can be described even after the rule is gone.
    let original: ForwardRule
    /// Whether the original was listening when the edit started. `nil` when this
    /// daemon cannot report live state.
    let originalWasRunning: Bool?
    /// The replacement rule, once the daemon is known to have one.
    let replacement: ForwardRule?
    /// Whether the replacement was observed listening. `nil` when this daemon
    /// cannot report live state, or when the rule does not exist.
    let replacementListening: Bool?
    /// The port the replacement is actually bound to, only while it listens.
    /// This is the only place a `bind_port == 0` replacement has a real port.
    let replacementPort: Int?
    /// The step that failed, when one did.
    let failedStep: TunnelEditStep?
    /// Why it failed, in the daemon's own words where there are any.
    let reason: String?
    /// True when the outcome itself could not be established by re-reading.
    let uncertain: Bool
    /// True when the replacement was stopped again because the original was
    /// stopped, so the user's state was kept.
    let keptStopped: Bool
    /// True when the original was started again after a failed create.
    let restoredOriginal: Bool
    /// True when the sequence had to stop the original because the replacement
    /// needed its port. Without this, a failure on a `bind_port = 0` rule reads
    /// as "the original could not be restarted" when it was never stopped.
    let stoppedOriginal: Bool
    /// Whether the original rule is still listed after the edit. `nil` when the
    /// list could not be read.
    let originalStillListed: Bool?

    var succeeded: Bool { outcome.isSuccess }

    /// One line for a notice or a banner.
    var summary: String {
        switch outcome {
        case .replaced:
            return keptStopped
                ? L("已替换隧道「\(original.label)」，并按原状态保持停止。")
                : L("已替换隧道「\(original.label)」，新规则已在监听。")
        case .replacedOriginalRemains:
            return L("新规则已建立并监听，但旧规则「\(original.label)」未能移除：现在两条规则同时存在。")
        case .originalKept:
            return L("编辑未完成（\(failedStep?.title ?? L("未知步骤"))失败），原规则保留。")
        case .originalLost:
            return L("旧规则「\(original.label)」已移除，但新规则未能建立：该端口当前没有隧道。")
        case .originalMissing:
            return L("要编辑的隧道已不在列表中，没有做任何修改。")
        case .unresolved:
            return L("无法确认编辑结果。已重新读取列表，请核对后再操作。")
        }
    }

    /// The block the tunnels page shows when the edit did not complete: the
    /// original configuration, what exists now, what is listening, where it
    /// failed, and what can be done. Nothing here is inferred — a field that
    /// could not be read says so.
    var detail: String {
        var lines = [summary]
        lines.append(L("原规则：\(Self.describe(original))"))
        if let originalWasRunning {
            lines.append(L("编辑前状态：\(originalWasRunning ? L("运行中") : L("已停止"))"))
        } else {
            lines.append(L("编辑前状态：此 daemon 不提供实时状态，未知"))
        }
        if let replacement {
            let listening = switch replacementListening {
            case true: replacementPort.map { L("正在监听端口 \($0)") } ?? L("正在监听")
            case false: L("未在监听")
            case nil: L("监听状态未知")
            }
            lines.append(L("新规则：已存在 · \(Self.describe(replacement)) · \(listening)"))
        } else {
            lines.append(L("新规则：未创建"))
        }
        if let originalStillListed {
            lines.append(L("原规则现在：\(originalStillListed ? L("仍在列表中") : L("已不在列表中"))"))
        }
        if let failedStep {
            lines.append(L("失败步骤：\(failedStep.title)"))
        }
        if let reason {
            lines.append(L("原因：\(reason)"))
        }
        if let recovery {
            lines.append(L("可做：\(recovery)"))
        }
        return lines.joined(separator: "\n")
    }

    /// What the user can do about it. Deliberately describes actions the list
    /// already offers rather than inventing a repair the client cannot perform.
    var recovery: String? {
        switch outcome {
        case .replaced:
            return nil
        case .replacedOriginalRemains:
            return L("在隧道列表中核对两条规则的端口，删除不再需要的那一条。")
        case .originalKept:
            if replacement != nil {
                return L("新规则已存在但不可用：先核对它的端口与目标，再删除它或重新编辑；原规则可照常启停。")
            }
            if stoppedOriginal, originalWasRunning == true, !restoredOriginal {
                return L("原规则已停止且未能自动恢复运行，可在列表中点「启动」重试。")
            }
            if stoppedOriginal {
                return L("原规则已恢复运行，未被替换。可修正输入后重试，或放弃编辑。")
            }
            return L("原规则未被停止，仍在按原状态运行。可修正输入后重试，或放弃编辑。")
        case .originalLost:
            return L("原规则已不存在。可修正输入后用「新建隧道」重建，或改回原配置再创建。")
        case .originalMissing:
            return L("刷新列表后重新选择要编辑的隧道。")
        case .unresolved:
            return L("先点「刷新」核对规则列表与端口占用，确认后再决定是否重试；不要直接重复提交。")
        }
    }

    static func describe(_ rule: ForwardRule) -> String {
        let via = rule.via.map { L(" · 经 \($0)") } ?? ""
        let binding = rule.bindPort == 0 ? L("自动") : String(rule.bindPort)
        let side = rule.direction == .local ? L("本机") : L("远端")
        return "\(rule.direction.title) · \(rule.host)\(via) · \(side) :\(binding) → \(rule.targetHost):\(rule.targetPort)"
    }
}
