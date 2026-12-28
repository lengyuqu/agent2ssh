import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct M07604AuditRelatedQueryTests {
    private let binding = AuditRelatedQuery.ServiceBinding(service: "west", instance: UUID(), revision: UUID())

    @Test func relatedQueryRetainsEveryCandidateWithTheOriginalHostAndSource() throws {
        var relation = AuditRelatedQuery()
        let request = AuditPrefill(host: "alpha", source: "mcp")
        let applied = relation.start(request, binding: binding, previous: .init())
        let scope = try #require(relation.scope)
        let rows = [
            entry("a", source: "mcp"),
            entry("b", source: "mcp"),
            entry("c", source: "MCP"),
            entry("d", host: "ALPHA", source: "mcp"),
            entry("e", source: nil)
        ]

        #expect(applied.host == request.host)
        #expect(applied.agent == request.source)
        #expect(scope.isCurrent(binding: binding, applied: applied))
        #expect(rows.filter(scope.matches).map(\.id) == ["a", "b"])

        let hostOnly = relation.start(.init(host: "alpha", source: nil), binding: binding, previous: .init())
        let hostScope = try #require(relation.scope)
        #expect(hostOnly.agent.isEmpty)
        #expect(rows.filter(hostScope.matches).map(\.id) == ["a", "b", "c", "e"])
    }

    @Test func finderUsesTheSelectedIdentifierFieldBeforeTheDisplayLimit() {
        let literal = "ID+[x].%_中文"
        let rows = (0..<55).map { entry("record-\($0)") } + [
            entry(literal, change: "other"),
            entry(literal + "-suffix", change: literal),
            entry(literal.lowercased(), change: literal),
            entry("ID+[x].%_other", change: literal + "-suffix")
        ]
        let display = AuditDisplay()
        var filter = AuditIdentifierFilter(field: .recordID, text: literal)

        #expect(rows.prefix(display.limit).allSatisfy { !filter.matches($0) })
        #expect(Array(rows.filter(filter.matches).prefix(display.limit)).map(\.id) == [literal])

        filter.field = .changeID
        #expect(rows.filter(filter.matches).map(\.id) == [literal + "-suffix", literal.lowercased()])

        filter.text = " \(literal)"
        #expect(rows.filter(filter.matches).isEmpty)
        filter.text = ""
        #expect(rows.filter(filter.matches).count == rows.count)
    }

    @Test func exitingSuccessiveRelatedQueriesRestoresAppliedQueryDraftAndLocalSearch() {
        let previous = AuditRelatedQuery.Snapshot(
            applied: AuditQuery(host: "old", agent: "cli", search: "original", range: .week),
            draft: AuditQuery(host: "old", agent: "cli", search: "draft", range: .week),
            filters: AuditLocalFilters(risk: "high", result: "not_executed"),
            identifier: AuditIdentifierFilter(field: .changeID, text: "CHG-007")
        )
        var relation = AuditRelatedQuery()
        _ = relation.start(.init(host: "alpha", source: "mcp"), binding: binding, previous: previous)
        _ = relation.start(.init(host: "beta", source: "cli"), binding: binding, previous: .init())

        #expect(relation.exit(binding: binding) == .previous(previous))
        #expect(relation.scope == nil)
        #expect(relation.exit(binding: binding) == nil)
    }

    @Test func staleServiceInstanceRevisionAndChangedAppliedScopeCannotRevealRelatedRows() throws {
        let previous = AuditRelatedQuery.Snapshot(applied: .init(host: "private-alias"))
        let changes = [
            AuditRelatedQuery.ServiceBinding(service: "east", instance: binding.instance, revision: binding.revision),
            AuditRelatedQuery.ServiceBinding(service: binding.service, instance: UUID(), revision: binding.revision),
            AuditRelatedQuery.ServiceBinding(service: binding.service, instance: binding.instance, revision: UUID())
        ]
        for changed in changes {
            var relation = AuditRelatedQuery()
            let applied = relation.start(.init(host: "alpha", source: "mcp"), binding: binding, previous: previous)
            let scope = try #require(relation.scope)

            #expect(!scope.isCurrent(binding: changed, applied: applied))
            #expect(!scope.isCurrent(binding: binding, applied: .init(host: "alpha", agent: "cli")))
            #expect(relation.exit(binding: changed) == .expiredBinding)
        }
    }

    @Test func restoringAnExpiredDateRangeKeepsTheOtherQueryConditions() {
        let now = Date(timeIntervalSince1970: 40 * 86_400)
        let original = AuditQuery(host: "alpha", decision: "blocked", since: now.addingTimeInterval(-29 * 86_400))
        let previous = AuditRelatedQuery.Snapshot(applied: original, draft: original)
        var relation = AuditRelatedQuery()
        _ = relation.start(.init(host: "beta", source: "cli"), binding: binding, previous: previous)
        #expect(original.resolved(now: now) != nil)

        let expected = AuditQuery(host: "alpha", decision: "blocked")
        #expect(relation.exit(binding: binding, now: now.addingTimeInterval(2 * 86_400)) ==
            .expiredDates(.init(applied: expected, draft: expected)))
    }

    private func entry(_ id: String, host: String = "alpha", source: String? = "mcp",
                       change: String? = nil) -> AuditEntry {
        AuditEntry(id: id, ts: "2026-12-29T00:00:00Z", host: host, command: "same command",
                   exitCode: nil, durationMs: 0, riskLevel: "low", reason: nil, changeId: change,
                   source: source, action: "exec", outcome: nil, decision: nil, decidedBy: nil,
                   originalCommand: nil, riskUnclassified: nil)
    }
}
