import Foundation

/// The activity feed's filter.
///
/// Display-only, like the approval filter: it narrows what the list shows and
/// never touches the cached feed, the other two sections, or the pending count.
struct ActivityFilter: Equatable, Sendable {
    var search = ""
    var source = ""
    var kind = ""
    /// Only events a person should look at. The rule is deliberately narrow and
    /// stated in one place, so "needs attention" cannot drift between the list,
    /// the badge and the notification.
    var attentionOnly = false

    var isEmpty: Bool {
        search.isEmpty && source.isEmpty && kind.isEmpty && !attentionOnly
    }

    var summary: String {
        var parts: [String] = []
        if !search.isEmpty { parts.append(L("搜索「\(search)」")) }
        if !source.isEmpty { parts.append(L("来源 \(source)")) }
        if !kind.isEmpty { parts.append(ReviewLabels.event(kind)) }
        if attentionOnly { parts.append(L("仅需关注")) }
        return parts.isEmpty ? L("未筛选") : parts.joined(separator: " · ")
    }

    func matches(_ event: DaemonEvent) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            let haystack = [event.eventType, ReviewLabels.event(event.eventType),
                            event.data?.host ?? "", event.data?.source ?? "",
                            event.data?.command ?? "", event.data?.commandPreview ?? "",
                            event.data?.reason ?? "", event.data?.status ?? ""]
            guard haystack.contains(where: { $0.localizedStandardContains(needle) }) else {
                return false
            }
        }
        if !source.isEmpty, (event.data?.source ?? "") != source { return false }
        if !kind.isEmpty, event.eventType != kind { return false }
        if attentionOnly, !ActivityAttention.needsAttention(event) { return false }
        return true
    }
}

/// Which events deserve a person's attention.
///
/// One definition, used by the list filter and by the notifier, so a row that is
/// highlighted is exactly a row that can notify. Failures, refusals, pauses and
/// anomalies qualify; ordinary traffic does not.
enum ActivityAttention {
    static func needsAttention(_ event: DaemonEvent) -> Bool {
        switch event.eventType {
        case "anomaly_detected", "event_bus_lagged", "gate_changed":
            return true
        case "approval_requested":
            return true
        case "approval_responded":
            // A rejection is a decision someone should see; an approval is not
            // by itself unusual.
            return event.data?.status == "rejected"
        case "exec_failed", "session_failed":
            return true
        default:
            // A non-zero exit is worth surfacing even on a routine event type.
            return (event.data?.exitCode ?? 0) != 0
        }
    }
}
