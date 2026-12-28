import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor struct M07601ApprovalInboxTests {
    private let firstID = "3123abcd-1234-1234-1234-123456780001"
    private let secondID = "3123abcd-1234-1234-1234-123456780002"

    private func request(_ id: String, host: String = "shared-alias", source: String? = "mcp",
                         risk: String = "high", command: String = "printf original-command-marker",
                         requestedAt: String = APITime.string(.now), ttl: Int = 300) -> Approval {
        Approval(id: id, host: host, command: command, riskLevel: risk, requestedAt: requestedAt,
                 ttlSecs: ttl, status: "pending",
                 context: .init(hostAddress: "192.0.2.10", source: source, reason: "review-marker",
                                changeId: "change-41", riskDetails: nil, rewritable: nil),
                 rewrittenCommand: nil, revokedAt: nil)
    }

    private func visible(_ pending: [Approval], _ filter: ApprovalFilter) -> [Approval] {
        let search = ApprovalInboxSearch(filter.search, pending: pending)
        return pending.filter { filter.matchesInbox($0, search: search) }
    }

    @Test func fullIDDisambiguatesSameTargetSourceAndCommand() throws {
        let first = request(firstID)
        let second = request(secondID)
        let lookalike = request("other", command: "echo \(firstID)")
        let pending = [first, second, lookalike]
        #expect(visible(pending, ApprovalFilter(search: " \(firstID) ")).map(\.id) == [firstID])
        #expect(visible(pending, ApprovalFilter(search: "3123abcd")).map(\.id) == [lookalike.id])
        #expect(visible([lookalike], ApprovalFilter(search: firstID)).isEmpty)

        let presentation = ApprovalInboxPresentation(request: first, service: "registered-one")
        let different = ApprovalInboxPresentation(request: second, service: "registered-two")
        #expect(presentation.shortID != different.shortID)
        let payload = try #require(JSONSerialization.jsonObject(with: Data(presentation.reference.copyText.utf8)) as? [String: String])
        #expect(payload == [
            "type": "approval", "id": firstID, "host": "shared-alias", "service_kind": "registered",
            "service": "registered-one", "source": "mcp", "change_id": "change-41",
        ])
        #expect(!presentation.reference.copyText.contains(first.command))
    }

    @Test func exactIDAndKeywordsRespectAllFacetsAndClearingSearchPreservesThem() {
        let pending = [request(firstID), request(secondID, source: "cli"),
                       request("c", host: "other"), request("d", risk: "low")]
        var filter = ApprovalFilter(search: secondID, host: "shared-alias", risk: "high", source: "mcp")
        #expect(visible(pending, filter).isEmpty)

        for term in ["review-marker", "original-command-marker", "192.0.2.10", "change-41", "mcp", "shared-alias"] {
            filter.search = term
            #expect(visible(pending, filter).map(\.id) == [firstID])
        }
        filter.search = ""
        #expect(visible(pending, filter).map(\.id) == [firstID])
    }

    @Test func batchFreezesOnlyVisibleLiveRowsAndDetectsNewlyHiddenTargets() {
        let first = request(firstID)
        let second = request(secondID, source: "cli")
        let expired = request("expired", ttl: -10)
        let pending = [first, second, expired]
        let model = ApprovalBatchModel()
        let original = visible(pending, ApprovalFilter(search: "original-command-marker", source: "mcp"))
        let plan = model.plan(filtered: original, revision: UUID())
        #expect(original.map(\.id) == [firstID, expired.id])
        #expect(plan.requests.map(\.id) == [firstID])

        let narrower = visible(pending, ApprovalFilter(search: secondID))
        #expect(plan.includesHiddenPendingRequests(pending: pending, visible: narrower))
        #expect(!plan.includesHiddenPendingRequests(pending: [second], visible: narrower))

        let locating = ApprovalInboxSearch.requestID(secondID)
        #expect(pending.filter(locating.matches).map(\.id) == [secondID])
        #expect(plan.includesHiddenPendingRequests(pending: pending, visible: pending.filter(locating.matches)))
    }

    @Test func expiryAndMissingSourceArePresentedWithoutSubstitution() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let valid = request(firstID, source: "cli", requestedAt: APITime.string(now), ttl: 10)
        let presentation = ApprovalInboxPresentation(request: valid, service: nil)
        #expect(presentation.source == "cli")
        #expect(presentation.remainingSeconds(at: now.addingTimeInterval(9.1)) == 1)
        #expect(presentation.remainingSeconds(at: now.addingTimeInterval(10)) == 0)
        #expect(presentation.remainingSeconds(at: now.addingTimeInterval(11)) == 0)

        let unknown = request(secondID, source: nil, requestedAt: "invalid")
        let missing = ApprovalInboxPresentation(request: unknown, service: "registered")
        #expect(missing.remainingSeconds(at: now) == nil)
        #expect(missing.source == nil)
        #expect(missing.reference.source == nil)
    }
}
