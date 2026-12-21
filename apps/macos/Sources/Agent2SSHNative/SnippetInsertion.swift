import Foundation

/// The one insertion pipeline every snippet entry point goes through.
///
/// The bug this replaces: the terminal toolbar asked "does this need a preview?"
/// before inserting, the system menu did not, and neither could tell whether the
/// text had actually reached the PTY — `pasteText` swallowed Ghostty's refusal,
/// so a multi-line snippet could be reported as inserted when zero bytes were
/// written. Three separate decisions, three places to drift.
///
/// So the decision is a pure function and the entry points only supply facts:
///
/// 1. `prepare` — the text, with trailing terminators dropped.
/// 2. `preview` — whether a confirmation is required, and what it shows.
/// 3. `check` — whether this pane may receive it at all, at *delivery* time.
/// 4. the send itself, which returns what the terminal did.
///
/// Nothing here sends anything; `Workspace.insertSnippet` is the single place
/// that does, and it reports a `SnippetInsertionOutcome`.

/// Where an insertion was requested from. Kept in the outcome so a notice can
/// say which entry point refused, and so the two menus are provably the same
/// path in tests.
enum SnippetEntryPoint: String, Sendable, Equatable {
    /// The terminal toolbar's snippet menu.
    case toolbar
    /// The macOS menu bar (隧道 → 插入命令片段), which is also the only route
    /// into a focus-mode window.
    case systemMenu
    /// Settings → 命令片段, inserting into the terminal behind it.
    case settings
    /// The command palette or any later surface. Exists so a new entry point
    /// has an obvious place to declare itself instead of copying the flow.
    case other

    var title: String {
        switch self {
        case .toolbar: L("终端工具栏")
        case .systemMenu: L("系统菜单")
        case .settings: L("设置页")
        case .other: L("其他入口")
        }
    }
}

/// What the user is about to send, worked out before anything else happens.
struct SnippetPlan: Equatable, Sendable {
    let snippet: Snippet
    /// The exact text that would go on the wire — no trailing line terminator.
    let insertion: SnippetInsertion
    let entryPoint: SnippetEntryPoint
    /// The pane that was active when the flow started. Delivery re-checks that
    /// this is still the active pane, so a preview cannot land in a pane the
    /// user switched to while it was open.
    let target: UUID?
    /// The host of that pane, for the message when it changed.
    let host: String?
    /// True when the terminal is composing input (a Chinese IME candidate
    /// window is open). Committing an insertion mid-composition would put the
    /// text in the preedit instead of the shell.
    let composing: Bool

    /// Whether an explicit confirmation is required before sending.
    ///
    /// Multi-line text is the case the spec cares about: a shell treats every
    /// line break as a submit, so what is about to be sent has to be shown in
    /// full first. A composing IME is not a preview condition — it is a
    /// refusal, because there is no coherent text to preview yet.
    var needsPreview: Bool { insertion.needsPreview }

    /// The confirmation body. Every line is shown, with the breaks made
    /// visible, so "how many commands is this" is answerable.
    var previewText: String {
        var lines = [String]()
        lines.append(L("片段「\(snippet.name)」包含 \(insertion.lineBreaks) 处换行。"))
        lines.append(L("插入后每一行都会留在远端输入行，由你自己按回车执行。本次不会自动回车。"))
        lines.append("")
        lines.append(L("将要发送的内容（⏎ 表示换行）："))
        lines.append(SnippetPlan.visible(insertion.text))
        return lines.joined(separator: "\n")
    }

    /// The text with line breaks rendered as `⏎`, so a preview cannot be
    /// mistaken for something that will arrive on one line.
    static func visible(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "⏎")
            .replacingOccurrences(of: "\n", with: "⏎")
            .replacingOccurrences(of: "\r", with: "⏎")
    }

    /// Why this plan cannot proceed at all, before any target is consulted.
    var blocked: SnippetInsertionOutcome? {
        if composing { return .inputComposing }
        return nil
    }
}

/// The result of an insertion attempt.
///
/// "Accepted" means the terminal accepted the bytes — never that the remote ran
/// anything. Every other case is a distinct reason, because they call for
/// different things from the user: focus the terminal, pick another pane,
/// reconnect, or enable bracketed paste.
enum SnippetInsertionOutcome: Equatable, Sendable {
    /// The terminal accepted the text. It is on the remote input line, not
    /// submitted.
    case inserted
    /// The user dismissed the preview. Zero bytes were sent.
    case cancelled
    /// No pane is active at all.
    case noTerminal
    /// The terminal page is not the visible page.
    case pageHidden
    /// The pane exists but is not connected (opening, draining or closed).
    case notConnected
    /// The pane the flow started on is no longer the active pane — the user
    /// switched tab, split or host while the preview was open.
    case targetChanged
    /// The pane the flow started on has been closed.
    case targetClosed
    /// The terminal does not hold the keyboard focus.
    case notFocused
    /// An input method is composing: the text would land in the preedit.
    case inputComposing
    /// Ghostty refused the paste — typically multi-line text while the remote
    /// has not enabled bracketed paste.
    case refusedByTerminal
    /// The session's input queue would not take the bytes.
    case queueRejected
    /// The snippet had nothing insertable (empty, or only line terminators).
    case emptySnippet

    /// A confirmed audit insertion whose frozen target stopped being valid.
    ///
    /// Carried as its own case rather than mapped onto `targetChanged` so the
    /// notice can name the actual reason — "the shell reconnected" and "the pane
    /// was closed" both mean "nothing was sent", but only one of them suggests
    /// reopening the terminal.
    case auditTargetInvalid(AuditInsertionPlan.Invalidity)

    init(auditInvalidity: AuditInsertionPlan.Invalidity) {
        self = .auditTargetInvalid(auditInvalidity)
    }

    var isSuccess: Bool { self == .inserted }
    /// True when nothing was sent, so the notice can say so without hedging.
    var sentNothing: Bool { self != .inserted }

    var message: String {
        switch self {
        case .inserted: L("已插入，未回车执行。")
        case .cancelled: L("已取消，没有发送任何内容。")
        case .noTerminal: L("没有活动终端，无法插入片段。")
        case .pageHidden: L("回到终端页后才能插入片段。")
        case .notConnected: L("当前终端尚未连接，无法插入片段。")
        case .targetChanged: L("插入前目标窗格已切换。已取消，没有发送任何内容；请重新选择片段。")
        case .targetClosed: L("原来的目标窗格已关闭。已取消，没有发送任何内容。")
        case .notFocused: L("请先点击终端正文，让键盘输入指向它。")
        case .inputComposing: L("输入法正在组合文字，先完成或取消组合再插入片段。")
        case .refusedByTerminal:
            L("片段未插入：终端拒绝了这次粘贴，通常是远端未启用括号粘贴（bracketed paste）导致多行文本被拒。片段内容仍保留，可复制后逐行粘贴，或在远端启用该模式。")
        case .queueRejected: L("终端输入队列已满，片段没有发送。请先核对远端输入行。")
        case .emptySnippet: L("这个片段没有可插入的内容。")
        case .auditTargetInvalid(let reason): reason.message
        }
    }

    /// The rejection kind, for callers that still want the old vocabulary.
    var rejection: SnippetTarget.Rejection? {
        switch self {
        case .inserted: nil
        case .cancelled, .emptySnippet, .queueRejected: nil
        case .noTerminal: .noTerminal
        case .pageHidden: .pageHidden
        case .notConnected: .notConnected
        case .targetChanged, .targetClosed: .targetChanged
        case .notFocused: .notFocused
        case .inputComposing: .inputComposing
        case .refusedByTerminal: .refusedByTerminal
        case .auditTargetInvalid(let reason):
            switch reason {
            case .composing: .inputComposing
            case .notFocused: .notFocused
            case .notConnected: .notConnected
            case .pageHidden: .pageHidden
            case .paneGone, .paneClosed, .hostChanged, .terminalReplaced,
                 .instanceChanged, .superseded:
                .targetChanged
            }
        }
    }
}
