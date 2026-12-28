import Foundation

enum ApprovalInboxSearch {
    case keywords(String)
    case requestID(String)

    init(_ input: String, pending: [Approval]) {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: term) != nil || pending.contains(where: { $0.id == term }) {
            self = .requestID(term)
        } else {
            self = .keywords(term)
        }
    }

    func matches(_ request: Approval) -> Bool {
        switch self {
        case .requestID(let id):
            return request.id == id
        case .keywords(let term):
            guard !term.isEmpty else { return true }
            let fields = [request.host, request.command, request.context?.reason,
                          request.context?.changeId, request.context?.source, request.context?.hostAddress]
            return fields.compactMap { $0 }.contains { $0.localizedStandardContains(term) }
        }
    }
}

extension ApprovalFilter {
    func matchesInbox(_ request: Approval, search: ApprovalInboxSearch) -> Bool {
        var facets = self
        facets.search = ""
        return facets.matches(request) && search.matches(request)
    }
}

struct ApprovalInboxPresentation {
    let request: Approval
    let service: String?

    var reference: AgentOperationReference { .approval(request, service: service) }

    var shortID: String {
        let id = request.id
        guard id.count > 13 else { return id }
        return "\(id.prefix(8))…\(id.suffix(4))"
    }

    var source: String? {
        guard let source = request.context?.source,
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return source
    }

    func remainingSeconds(at now: Date) -> Int? {
        guard let expiry = request.expiresAt else { return nil }
        return Int(exactly: max(0, ceil(expiry.timeIntervalSince(now))))
    }
}

extension ApprovalBatchPlan {
    func includesHiddenPendingRequests(pending: [Approval], visible: [Approval]) -> Bool {
        let visibleIDs = Set(visible.map(\.id))
        let hiddenIDs = Set(pending.map(\.id)).subtracting(visibleIDs)
        return requests.contains { hiddenIDs.contains($0.id) }
    }
}
