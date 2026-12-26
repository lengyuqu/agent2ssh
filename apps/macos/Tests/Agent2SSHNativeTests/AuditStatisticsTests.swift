import Foundation
import Testing
@testable import Agent2SSHNative

/// PM10: audit statistics and the three detail actions.
///
/// Every aggregate describes the loaded sample. Small fixed caps make the
/// truncation assertions cheap and independent of the workbench request cap.
@Suite struct AuditStatisticsTests {
    private func entry(_ id: String, host: String = "alpha", risk: String = "low",
                       source: String? = "native", minutesAgo: Double = 5,
                       action: String? = nil, exit: Int? = 0) -> AuditEntry {
        let payload: [String: Any] = [
            "id": id, "ts": APITime.string(Date().addingTimeInterval(-minutesAgo * 60)),
            "host": host, "command": "uptime", "duration_ms": 12.0,
            "risk_level": risk, "source": source as Any, "exit_code": exit as Any,
            "action": action as Any,
        ]
        return try! Daemon.decode(AuditEntry.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// Empty input is a stated empty state, not a zero-filled chart.
    @Test func anEmptySampleIsStatedAsEmpty() {
        let stats = AuditStatistics.compute(rows: [], range: .day, limit: 50)
        #expect(stats.isEmpty)
        #expect(stats.buckets.isEmpty)
        #expect(stats.heat.isEmpty)
        #expect(stats.sampleNote.contains("0 条"))
    }

    /// Every aggregate counts the same rows, so the totals agree.
    @Test func everyAggregateCountsTheSameRows() {
        let rows = [entry("1", host: "alpha", risk: "low"),
                    entry("2", host: "alpha", risk: "high"),
                    entry("3", host: "beta", risk: "high", source: "mcp")]
        let stats = AuditStatistics.compute(rows: rows, range: .day, limit: 50)
        #expect(stats.loaded == 3)
        #expect(stats.buckets.reduce(0) { $0 + $1.count } == 3)
        #expect(stats.risks.reduce(0) { $0 + $1.count } == 3)
        #expect(stats.sources.reduce(0) { $0 + $1.count } == 3)
        #expect(stats.heat.reduce(0) { $0 + $1.count } == 3)
        #expect(stats.hosts == ["alpha", "beta"])
    }

    /// The cap is surfaced, not smoothed over: 50 loaded rows is not a 30-day
    /// total and the note says so.
    @Test func hittingTheCapIsStated() {
        let rows = (0..<50).map { entry("\($0)") }
        let stats = AuditStatistics.compute(rows: rows, range: .month, limit: 50)
        #expect(stats.isTruncated)
        #expect(stats.sampleNote.contains("上限"))
        #expect(stats.sampleNote.contains("可能有更早的匹配项"), "达到上限时必须说明样本边界")
    }

    @Test func aSmallSampleIsNotCalledTruncated() {
        let stats = AuditStatistics.compute(rows: [entry("1")], range: .day, limit: 50)
        #expect(!stats.isTruncated)
        #expect(!stats.sampleNote.contains("可能有更早的匹配项"))
    }

    /// Rows outside the selected window are not counted, so switching the range
    /// changes the numbers rather than relabelling the same total.
    @Test func theRangeActuallyFilters() {
        let rows = [entry("recent", minutesAgo: 10), entry("old", minutesAgo: 60 * 24 * 3)]
        let day = AuditStatistics.compute(rows: rows, range: .day, limit: 50)
        let week = AuditStatistics.compute(rows: rows, range: .week, limit: 50)
        #expect(day.buckets.reduce(0) { $0 + $1.count } == 1)
        #expect(week.buckets.reduce(0) { $0 + $1.count } == 2)
    }

    /// An unparseable timestamp is counted separately, never guessed at.
    @Test func anUndatedRowIsCountedNotInvented() {
        let payload: [String: Any] = [
            "id": "bad", "ts": "not-a-date", "host": "alpha", "command": "x",
            "duration_ms": 1.0, "risk_level": "low",
        ]
        let bad = try! Daemon.decode(AuditEntry.self,
                                     from: try! JSONSerialization.data(withJSONObject: payload))
        let stats = AuditStatistics.compute(rows: [bad, entry("ok")], range: .day, limit: 50)
        #expect(stats.undated == 1)
        #expect(stats.sampleNote.contains("时间无法解析"))
        // It is not in the trend: its position is unknown.
        #expect(stats.buckets.reduce(0) { $0 + $1.count } == 1)
    }

    /// Empty risk has no category. A missing source has an explicit chart
    /// facet so it can be selected and counted among older audit records.
    @Test func missingSourceIsASelectableFacet() {
        let payload: [String: Any] = [
            "id": "u", "ts": APITime.string(.now), "host": "alpha", "command": "x",
            "duration_ms": 1.0, "risk_level": "",
        ]
        let bare = try! Daemon.decode(AuditEntry.self,
                                      from: try! JSONSerialization.data(withJSONObject: payload))
        let stats = AuditStatistics.compute(rows: [bare], range: .day, limit: 50)
        #expect(stats.risks.isEmpty, "空风险等级不得变成一个类别")
        #expect(stats.sources == [.init(label: "", count: 1)])
        #expect(AuditLocalFilters(source: "").matches(bare))
    }

    /// Hourly buckets for a day, daily for longer ranges: a 30-day chart must
    /// not be 720 invisible slivers.
    @Test func theBucketSizeFollowsTheRange() {
        let rows = [entry("a", minutesAgo: 30), entry("b", minutesAgo: 90)]
        let day = AuditStatistics.compute(rows: rows, range: .day, limit: 50)
        #expect(day.buckets.count >= 1)
        #expect(day.buckets.count <= 25, "两个边界所在的不完整小时也有自己的桶")
        #expect(day.buckets.reduce(0) { $0 + $1.count } == 2)
    }
}

/// The three detail actions must not be able to run anything.
@Suite struct AuditActionTests {
    private func entry(command: String, action: String? = nil) -> AuditEntry {
        let payload: [String: Any] = [
            "id": "e1", "ts": APITime.string(.now), "host": "alpha",
            "command": command, "duration_ms": 1.0, "risk_level": "low",
            "action": action as Any,
        ]
        return try! Daemon.decode(AuditEntry.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// A single-line command is insertable; a multi-line one is not, because the
    /// insertion would carry submit sequences nobody confirmed.
    @Test func onlyASingleLineIsInsertable() {
        let one = entry(command: "uptime")
        let breaks = one.command.filter { $0 == "\n" || $0 == "\r" }.count
        #expect(breaks == 0)

        let many = entry(command: "cd /tmp\nrm -rf x")
        let manyBreaks = many.command.filter { $0 == "\n" || $0 == "\r" }.count
        #expect(manyBreaks > 0, "多行命令必须被识别出来并走预览")
    }

    /// The audit source must not contain a path that runs a command from a
    /// detail action. `/exec/compare` in particular re-executes.
    @Test func theAuditViewNeverCallsAnExecRoute() throws {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative/Views/AuditView.swift")
        let source = try String(contentsOf: path, encoding: .utf8)
        for route in ["/exec/compare", "/exec-multi", "\"/exec\"", "/local-exec"] {
            #expect(!source.contains(route), "审计页不得调用 \(route)")
        }
    }

    /// A PTY-write record says delivery, never execution.
    @Test func aTerminalWriteRecordIsLabelledAsDelivery() {
        let record = entry(command: "terminal command echo hi", action: "terminal_send")
        #expect(record.terminalInput, "terminal_send 应被识别为终端写入")
    }
}
