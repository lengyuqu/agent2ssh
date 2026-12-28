import Foundation

struct AuditIdentifierFilter: Equatable {
    enum Field: String, CaseIterable, Identifiable {
        case recordID, changeID

        var id: Self { self }

        var title: String {
            switch self {
            case .recordID: L("记录 ID")
            case .changeID: L("变更编号")
            }
        }
    }

    var field = Field.recordID
    var text = ""

    var isEmpty: Bool { text.isEmpty }

    func matches(_ row: AuditEntry) -> Bool {
        guard !isEmpty else { return true }
        let value = field == .recordID ? row.id : row.changeId
        return value?.utf8.elementsEqual(text.utf8) == true
    }
}

/// Window-owned while navigating away from Audit. Keep the user's previous
/// search separate from the temporary host/source lookup.
struct AuditRelatedQuery {
    struct ServiceBinding: Equatable {
        let service: String?
        let instance: UUID
        let revision: UUID?
    }

    struct Snapshot: Equatable {
        var applied = AuditQuery()
        var draft = AuditQuery()
        var filters = AuditLocalFilters()
        var identifier = AuditIdentifierFilter()
    }

    struct Scope {
        let prefillID: UUID
        var origin: AgentOperationReference? = nil
        let binding: ServiceBinding
        let host: String
        let source: String?
        let previous: Snapshot

        func pin(_ query: AuditQuery) -> AuditQuery {
            var pinned = query
            pinned.host = host
            pinned.agent = source ?? ""
            return pinned
        }

        func matches(_ row: AuditEntry) -> Bool {
            guard row.host.utf8.elementsEqual(host.utf8) else { return false }
            guard let source else { return true }
            return row.source?.utf8.elementsEqual(source.utf8) == true
        }

        func isCurrent(binding: ServiceBinding, applied: AuditQuery) -> Bool {
            self.binding == binding && applied == pin(applied)
        }
    }

    enum Restoration: Equatable {
        case previous(Snapshot)
        case expiredDates(Snapshot)
        case expiredBinding
    }

    private(set) var scope: Scope?

    // When the inspector was opened from another module, the Audit view
    // has already been removed. Keep its local filters in this window only.
    private var lastView: (ServiceBinding, Snapshot)?

    mutating func remember(_ snapshot: Snapshot, binding: ServiceBinding) {
        lastView = (binding, snapshot)
    }

    mutating func takeSavedView(binding: ServiceBinding, applied: AuditQuery) -> Snapshot? {
        defer { lastView = nil }
        guard let (savedBinding, snapshot) = lastView,
              binding == savedBinding, snapshot.applied == applied else { return nil }
        return snapshot
    }

    mutating func start(_ prefill: AuditPrefill, binding: ServiceBinding, previous: Snapshot) -> AuditQuery {
        let saved = if let scope {
            scope.binding == binding ? scope.previous : Snapshot()
        } else {
            previous
        }
        let source = prefill.source.flatMap { $0.isEmpty ? nil : $0 }
        let next = Scope(prefillID: prefill.id, origin: prefill.origin, binding: binding, host: prefill.host, source: source, previous: saved)
        scope = next
        return next.pin(AuditQuery())
    }

    mutating func exit(binding: ServiceBinding, now: Date = .now) -> Restoration? {
        guard let scope else { return nil }
        self.scope = nil
        guard scope.binding == binding else { return .expiredBinding }

        var previous = scope.previous
        if previous.applied.resolved(now: now) != nil { return .previous(previous) }

        let matchesApplied = previous.draft == previous.applied
        previous.applied.since = nil
        previous.applied.until = nil
        previous.applied.range = AuditQuery().range
        if matchesApplied { previous.draft = previous.applied }
        return .expiredDates(previous)
    }
}
