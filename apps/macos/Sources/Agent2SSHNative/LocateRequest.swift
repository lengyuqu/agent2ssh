import Foundation

/// "Point at this record" — set by a tapped notification, consumed by the panel
/// that can actually show it.
///
/// The retest's finding was that tapping an approval notification only opened the
/// sidebar. The route carried the right id, but nothing downstream ever used it:
/// the panel had no way to be told *which* card to reveal, so a filtered, folded
/// or scrolled list simply showed whatever happened to be at the top.
///
/// This type is the missing link. It is deliberately small and it is *not* an
/// action: it names one object and asks the list to make that object visible.
/// Nothing here can approve, reject, execute or read a session.
struct LocateRequest: Equatable, Identifiable, Sendable {
    enum Target: Equatable, Sendable {
        /// An approval request, by the daemon's request id (`data.id`), never the
        /// SSE frame's `event.id`.
        case approval(String)
        /// An activity event, by its own `event.id`.
        case event(String)
    }

    let id = UUID()
    let target: Target
    /// The daemon instance the tap was made against. The panel refuses to reveal
    /// a record when this no longer matches, because an id from another instance
    /// names a different object.
    let revision: UUID?

    var approvalID: String? {
        if case .approval(let id) = target { return id }
        return nil
    }

    var eventID: String? {
        if case .event(let id) = target { return id }
        return nil
    }

    /// The outcome of trying to reveal a target, reported back so the window can
    /// say what happened instead of silently doing nothing.
    enum Outcome: Equatable, Sendable {
        case revealed
        /// The record exists but the current filter hides it. The filter is
        /// lifted for this one reveal and restored afterwards.
        case revealedAfterClearingFilter
        /// The record is no longer in the list: decided, expired, or evicted.
        case gone
        /// The request came from another daemon instance.
        case staleInstance
        /// The panel is not on screen at all, so there was nothing to reveal.
        case notVisible

        var message: String? {
            switch self {
            case .revealed, .revealedAfterClearingFilter: nil
            case .gone: L("通知对应的记录已不在列表中（可能已被处理、过期或已被淘汰）。")
            case .staleInstance: L("这条通知来自上一个 daemon 实例，对应记录已无法确认。")
            case .notVisible: L("对应面板当前不可见，请先打开它。")
            }
        }
    }
}
