import Foundation
import Testing
@testable import Agent2SSHNative

@Suite struct M5AuditWorkbenchTests {
    private let end = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ i: Int, host: String = "alpha", source: String? = "native",
                       risk: String = "low", exit: Int = 0, age: TimeInterval = 0) throws -> AuditEntry {
        let payload: [String: Any] = [
            "id": String(i), "ts": Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                .format(end.addingTimeInterval(-age)),
            "host": host, "command": "echo \(i)", "source": source as Any,
            "risk_level": risk, "duration_ms": i, "exit_code": exit,
        ]
        return try Daemon.decode(AuditEntry.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    @Test func presetsFreezeInclusiveBoundsAndCustomDatesStayWithinThirtyDays() throws {
        for range in AuditStatistics.Range.allCases {
            let query = try #require(AuditQuery(host: "alpha", range: range).resolved(now: end))
            #expect(query.since == end.addingTimeInterval(-range.seconds))
            #expect(query.until == end)
            #expect(query.parameters.contains(.init(name: "limit", value: "5000")))
            #expect(query.host == "alpha")
        }
        let middle = end.addingTimeInterval(-40 * 86_400)
        let historical = try #require(AuditQuery(until: middle).resolved(now: end))
        #expect(historical.until == middle)
        #expect(historical.since == middle.addingTimeInterval(-30 * 86_400))
        #expect(AuditQuery(since: middle, until: end).resolved(now: end) == nil)
        #expect(AuditQuery(since: end, until: middle).resolved(now: end) == nil)
    }

    @Test func facetsAndTableShareTheSameFilteredSample() throws {
        let rows = try [entry(1, risk: "high", exit: 1), entry(2, exit: 1),
                        entry(3, source: nil, risk: "high", exit: 1),
                        entry(4, host: "beta", risk: "high", exit: 1),
                        entry(5, risk: "high"), entry(6, risk: "high", exit: 1, age: 2 * 86_400)]
        let sample = rows.dropLast()
        let filters = AuditLocalFilters(risk: "high", result: "error", source: "native", host: "alpha")
        let stats = AuditStatistics.compute(rows: rows, range: .day, limit: 50, now: end, filters: filters)
        #expect(sample.filter { filters.matches($0) }.map(\.id) == ["1"])
        #expect(stats.buckets.reduce(0) { $0 + $1.count } == stats.matched)
        #expect(stats.matched == 1)
        #expect(stats.risks.map(\.label) == ["high", "low"])
        #expect(stats.sources.map(\.label) == ["", "native"])
        #expect(stats.hosts == ["alpha", "beta"])
        #expect(stats.heat.allSatisfy { $0.count == 1 })
        #expect(!AuditExportPolicy.serverAllowed(filters: filters, online: true, loaded: true))
    }

    @MainActor @Test func cappedSampleIsIndependentOfPageSizeAndKeepsRecordIDs() throws {
        let sample = try (1...5_100).reversed().map { try entry($0, age: Double(5_100 - $0)) }
        let query = try #require(AuditQuery(range: .month).resolved(now: end))
        let review = ReviewStore()
        let request = review.beginAuditRequest()
        review.finishAuditRequest(request, query: query, result: .success(.init(entries: sample, raw: [:])))
        #expect(review.audit.count == 5_000)
        #expect(review.auditReachedLimit)
        #expect(review.audit.first?.id == "5100")
        #expect(review.audit.last?.id == "101")

        var display = AuditDisplay()
        #expect(review.audit.prefix(display.limit).count == 50)
        display.setSize(500)
        #expect(review.audit.prefix(display.limit).count == 500)
        display.loadMore()
        #expect(review.audit.prefix(display.limit).count == 1_000)
        #expect(review.audit.count == 5_000)

        let selection = Set(["5100", "101"])
        var sort = AuditSort(column: .duration, ascending: true)
        #expect(AuditSelection.selectedRows(sort.sorted(review.audit), resultFilter: "", ids: selection).map(\.id) == ["101", "5100"])
        sort.toggle(.duration)
        #expect(AuditSelection.selectedRows(sort.sorted(review.audit), resultFilter: "", ids: selection).map(\.id) == ["5100", "101"])
        let csv = AuditExport.localData(rows: review.audit, rawByID: [:], format: .csv)
        #expect(AuditExport.recordCount(data: csv, format: .csv) == 5_000)
    }

    @Test func switchingServerHostClearsOnlyTheObsoleteChartDimension() {
        let previous = AuditQuery(host: "alpha", agent: "MCP")
        let requested = AuditQuery(host: "beta", agent: " mcp ")
        var filters = AuditLocalFilters(risk: "high", result: "error", source: "mcp", host: "alpha")
        filters.replaceServerScope(from: previous, to: requested)
        #expect(filters == .init(risk: "high", result: "error", source: "mcp"))
    }

    @MainActor @Test func staleResponseCannotOverwriteRowsOrLoadingForAnotherHost() throws {
        let a = AuditQuery(host: "alpha")
        let b = AuditQuery(host: "beta")
        let requestedB = try #require(b.resolved(now: end))
        let review = ReviewStore()
        review.applyAuditQuery(a)
        let old = review.beginAuditRequest()
        review.applyAuditQuery(b)
        let current = review.beginAuditRequest()
        review.finishAuditRequest(old, query: a, result: .success(.init(entries: [try entry(1)], raw: [:])))
        #expect(review.auditLoading)
        #expect(review.audit.isEmpty)
        review.finishAuditRequest(current, query: requestedB,
                                  result: .success(.init(entries: [try entry(2, host: "beta")], raw: [:])))
        #expect(review.audit.map(\.host) == ["beta"])
        #expect(review.auditSampleQuery == requestedB)
        review.finishAuditRequest(old, query: a, result: .failure(URLError(.timedOut)))
        #expect(review.auditError == nil)
        #expect(!review.auditLoading)
    }
}
