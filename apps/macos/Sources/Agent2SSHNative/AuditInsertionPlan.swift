import Foundation

/// One confirmed "put this audit command into that terminal" request.
///
/// The acceptance finding this type exists to prevent: the user confirmed pane A,
/// the page switched, and ~10 ms later the user selected pane B. The old code
/// waited a fixed 80 ms and then called `Workspace.insertSnippet`, which builds
/// its plan from `tabs.current` — so the already-confirmed target was re-captured
/// as B and the multi-line plan became a pending insertion on the wrong pane.
///
/// The fix is not a longer wait. It is that the confirmed target is **frozen**
/// here and every later step compares against this value instead of re-reading
/// the active pane. Everything the delivery has to re-verify is captured at the
/// moment of confirmation:
///
/// * the pane object's id (not the host: two panes on one host are two targets),
/// * its daemon `terminal_id`, so a reconnect under the same host is a different
///   session and is refused,
/// * the host and the daemon revision it belonged to,
/// * the exact command text, so no later edit can change what was confirmed,
/// * a generation, so a second confirmation supersedes a slower first one.
///
/// A plan is only ever *delivered* through `Workspace`, which re-runs the same
/// visibility, focus, connection and input-method checks as every other snippet
/// entry point.
struct AuditInsertionPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// The pane the user confirmed, by object identity.
    let paneId: UUID
    /// The daemon's own id for that terminal. A pane that reconnected keeps its
    /// object identity but gets a new `terminal_id`, which means the shell the
    /// user confirmed is gone.
    let terminalId: String?
    let host: String
    /// The daemon instance the confirmation was made against.
    let revision: UUID?
    /// The exact text that was confirmed. Never re-derived from an audit row.
    let command: String
    /// The audit record the command came from, so a notice can name it.
    let entryId: String
    /// The pane's display title, for the notice.
    let paneTitle: String
    /// Monotonic per confirmation, so an older in-flight delivery can tell it has
    /// been superseded.
    let generation: Int

    /// Whether the plan needs the multi-line confirmation the snippet path owns.
    var insertion: SnippetInsertion? { SnippetInsertion.prepare(command) }
    var needsPreview: Bool { insertion?.needsPreview ?? false }
    var lineBreaks: Int { insertion?.lineBreaks ?? 0 }

    /// Why this plan can no longer be delivered, if it cannot.
    ///
    /// Checked against the *live* workspace, immediately before the bytes. Every
    /// case names its own reason, because "the target moved" and "the shell
    /// reconnected" call for different advice and neither may be retried
    /// automatically.
    enum Invalidity: Equatable, Sendable {
        case paneGone
        case paneClosed
        case hostChanged(String)
        case terminalReplaced
        case instanceChanged
        case superseded
        case pageHidden
        case notConnected
        case notFocused
        case composing

        var message: String {
            switch self {
            case .paneGone: L("原来的目标窗格已关闭。已取消插入，没有发送任何内容。")
            case .paneClosed: L("原来的目标窗格已断开。已取消插入，没有发送任何内容。")
            case .hostChanged(let host): L("目标窗格已改为连接「\(host)」，与确认时不一致。已取消插入。")
            case .terminalReplaced: L("目标窗格已重新连接，确认时的会话已不存在。已取消插入，没有发送任何内容。")
            case .instanceChanged: L("daemon 实例已变化，确认时的目标不再可信。已取消插入。")
            case .superseded: L("已有一个更新的插入请求，这次确认已失效。没有发送任何内容。")
            case .pageHidden: L("回到终端页后才能插入。没有发送任何内容。")
            case .notConnected: L("目标终端尚未连接，没有发送任何内容。")
            case .notFocused: L("终端没有拿到键盘焦点，没有发送任何内容。请点击终端后再试。")
            case .composing: L("输入法正在组合文字，先完成或取消组合再插入。")
            }
        }
    }
}
