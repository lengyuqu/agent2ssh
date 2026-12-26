import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM13 against the real bundled daemon (isolated profile + loopback proxy).
/// The foreground UI suite is the AX driver; this suite pins the real client
/// service paths: `/audit` raw capture, `/audit/export` JSONL/CSV with applied
/// filters, typed 403/404/500 failures and discarding a late reply after the
/// daemon instance changes.
///
/// Run through `scripts/m13-audit-fixture.py --protocol-only --swift-live`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M13_ROOT"] != nil,
                "Run scripts/m13-audit-fixture.py --protocol-only --swift-live"),
       .serialized)
struct PM13AuditLiveTests {
    @MainActor private func wait(_ label: String, timeout: Duration = .seconds(25),
                                 _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "等待超时：\(label)")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    private func expected(_ root: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: root.appendingPathComponent("expected.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func object(_ data: Data, _ label: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any], "\(label) 不是 JSON 对象")
    }

    private func parseJSONL(_ data: Data) throws -> [[String: Any]] {
        let text = try #require(String(data: data, encoding: .utf8))
        return try text.split(whereSeparator: \.isNewline).map { line in
            try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
    }

    @Test @MainActor func realDaemonAuditWorkflow() async throws {
        let environment = ProcessInfo.processInfo.environment
        let rootPath = try #require(environment["AGENT2SSH_M13_ROOT"])
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let settings = try DaemonSettings(environment: environment)
        guard root.path.hasPrefix("/private/tmp/a2s-m13-"),
              settings.directory.resolvingSymlinksInPath() == root
                .appending(path: "profile", directoryHint: .isDirectory).resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != nil,
              settings.baseURL.port != 7722,
              let profilePort = settings.baseURL.port, profilePort > 1024
        else { throw DaemonError(message: "PM13 live suite requires the isolated fixture profile.") }
        let expected = try expected(root)
        let alphaIds = try #require(expected["alphaIds"] as? [String])
        let defaultIds = try #require(expected["defaultIds"] as? [String])
        let redactedId = try #require(expected["redactedId"] as? String)
        let multilineId = try #require(expected["multilineId"] as? String)
        let sideEffectId = try #require(expected["sideEffectAlphaId"] as? String)
        let sameTsId = try #require(expected["sameTsId"] as? String)

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await wait("daemon + event stream") {
            workspace.available && workspace.eventStreamOnline && workspace.hostsLoaded
        }

        // 1. Default time window loads the whole 72-row sample past the first
        // 50 displayed rows, newest first, with original fields preserved.
        workspace.queryAudit(AuditQuery())
        try await wait("default audit query") {
            workspace.review.auditTime != nil && !workspace.review.auditLoading
                && workspace.review.audit.count == defaultIds.count
        }
        #expect(workspace.review.audit.map(\.id) == defaultIds)
        #expect(workspace.review.audit.count == 72)
        #expect(workspace.review.auditRaw.count == 72)
        #expect(!workspace.review.auditReachedLimit)
        #expect(workspace.review.auditRaw[multilineId]?["command"]?.stringValue?.contains("\n第二行") == true)
        #expect(workspace.review.auditRaw[multilineId]?["reason"] == .null)
        #expect(workspace.review.auditRaw[sideEffectId]?["side_effect"]?.stringValue == "只读检查")
        #expect(workspace.review.auditRaw[sameTsId]?["host"]?.stringValue == "alpha")

        // 2. Applied server filter reaches older rows beyond the 50-row page.
        workspace.queryAudit(AuditQuery(host: "alpha"))
        try await wait("alpha audit query") {
            !workspace.review.auditLoading && workspace.review.auditQuery.host == "alpha"
                && workspace.review.audit.count == alphaIds.count
        }
        #expect(workspace.review.audit.map(\.id) == alphaIds)
        #expect(workspace.review.auditRaw[redactedId]?["command"]?.stringValue?.contains("<REDACTED:bearer>") == true)
        let redactedCommand = try #require(workspace.review.auditRaw[redactedId]?["command"]?.stringValue)

        // 3. Real daemon export JSONL/CSV for the same applied filters.
        let alphaQuery = AuditQuery(host: "alpha")
        let jsonl = try await workspace.exportAudit(alphaQuery, format: .jsonl)
        let exported = try parseJSONL(jsonl)
        #expect(exported.compactMap { $0["id"] as? String } == alphaIds)
        #expect(exported.count == alphaIds.count)
        let exportedRedacted = try #require(exported.first { $0["id"] as? String == redactedId })
        #expect(exportedRedacted["command"] as? String == redactedCommand)
        let exportedSideEffect = try #require(exported.first { $0["id"] as? String == sideEffectId })
        #expect(exportedSideEffect["side_effect"] as? String == "只读检查")
        #expect(AuditExport.recordCount(data: jsonl, format: .jsonl) == alphaIds.count)

        let csv = try await workspace.exportAudit(alphaQuery, format: .csv)
        let csvText = try #require(String(data: csv, encoding: .utf8))
        #expect(csvText.hasPrefix(AuditExport.csvHeader + "\n"))
        #expect(csvText.contains("<REDACTED:bearer>"))
        #expect(csvText.contains("\"\"q\"\""), "CSV 必须按 RFC 4180 双写引号")
        #expect(AuditExport.recordCount(data: csv, format: .csv) == alphaIds.count)
        // Header + alphaIds order: parse the first cell of each CSV record.
        let alphaSet = Set(alphaIds)
        var recordIDs: [String] = []
        for line in csvText.split(separator: "\n").dropFirst() {
            let id = line.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
            if alphaSet.contains(id) { recordIDs.append(id) }
        }
        #expect(recordIDs == alphaIds)

        // 4. A search with comma, Chinese and quotes is encoded and matched by
        //    the real daemon; only the redacted alpha row matches.
        let specialQuery = AuditQuery(host: "alpha", search: "审计,引号")
        let special = try await workspace.exportAudit(specialQuery, format: .jsonl)
        let specialObjects = try parseJSONL(special)
        #expect(specialObjects.compactMap { $0["id"] as? String } == [redactedId])

        // 5. Decision filter is applied server-side.
        let rejected = try await workspace.exportAudit(
            AuditQuery(host: "alpha", decision: "rejected"), format: .jsonl)
        for row in try parseJSONL(rejected) {
            #expect(row["decision"] as? String == "rejected")
        }

        // A separate host carries 5,100 real daemon records outside 24 hours.
        let volumeIDs = try #require(expected["volumeIds"] as? [String])
        workspace.queryAudit(AuditQuery(host: "volume"))
        try await wait("volume outside 24h") {
            workspace.review.auditSampleQuery?.host == "volume" && !workspace.review.auditLoading
        }
        #expect(workspace.review.audit.isEmpty)
        #expect(!workspace.review.auditReachedLimit)
        workspace.queryAudit(AuditQuery(host: "volume", range: .month))
        try await wait("30d volume sample") {
            !workspace.review.auditLoading
        }
        try #require(workspace.review.auditError == nil)
        try #require(workspace.review.auditSampleQuery?.range == .month)
        #expect(workspace.review.audit.map(\.id) == volumeIDs)
        #expect(workspace.review.audit.count == 5_000)
        #expect(workspace.review.auditReachedLimit)
        let volumeQuery = try #require(workspace.review.auditSampleQuery)
        let volumeJSONL = try await workspace.exportAudit(volumeQuery, format: .jsonl)
        #expect(try parseJSONL(volumeJSONL).compactMap { $0["id"] as? String } == volumeIDs)
        let sampleCSV = AuditExport.localData(rows: workspace.review.audit, rawByID: workspace.review.auditRaw, format: .csv)
        #expect(AuditExport.recordCount(data: sampleCSV, format: .csv) == 5_000)

        // 6. Real proxy-controlled failures map to typed client failures.
        let modeFile = root.appendingPathComponent("proxy-mode")
        func setMode(_ mode: String) throws {
            try mode.write(to: modeFile, atomically: true, encoding: .utf8)
            Thread.sleep(forTimeInterval: 0.15)
        }
        do {
            try setMode("deny403")
            _ = try await workspace.exportAudit(alphaQuery, format: .jsonl)
            Issue.record("403 应抛出导出失败")
        } catch let failure as AuditExportFailure {
            #expect(failure == .permissionDenied(403))
        }
        do {
            try setMode("old404")
            _ = try await workspace.exportAudit(alphaQuery, format: .jsonl)
            Issue.record("404 应抛出导出失败")
        } catch let failure as AuditExportFailure {
            #expect(failure == .unsupportedDaemon(404))
        }
        do {
            try setMode("fail500")
            _ = try await workspace.exportAudit(alphaQuery, format: .jsonl)
            Issue.record("500 应抛出导出失败")
        } catch let failure as AuditExportFailure {
            if case .server(let status, _) = failure {
                #expect(status == 500)
            } else {
                Issue.record("500 应归类为 server，实际 \(failure)")
            }
        }

        // 7. Daemon switch while the export response is held: the fixture proxy
        //    buffers the response, Python restarts the daemon at a new pid, and
        //    the late reply must be discarded as daemonChanged.
        try setMode("delay")
        let oldToken = workspace.instanceToken
        let exportTask = Task { @MainActor in
            try await workspace.exportAudit(alphaQuery, format: .jsonl)
        }
        let marker = root.appendingPathComponent("proxy-buffer-ready")
        try await wait("proxy buffers the export response", timeout: .seconds(15)) {
            FileManager.default.fileExists(atPath: marker.path)
        }
        try await wait("workspace notices the new daemon instance", timeout: .seconds(20)) {
            workspace.instanceToken != oldToken
        }
        try Data().write(to: root.appendingPathComponent("release-export"))
        do {
            _ = try await exportTask.value
            Issue.record("daemon 切换后迟到的导出响应不得成功")
        } catch let failure as AuditExportFailure {
            #expect(failure == .daemonChanged)
        }
        try setMode("normal")

        // 8. Every request made through the proxy while this suite ran is a GET
        //    and none of them is an execution/approval mutation.
        let log = try String(contentsOf: root.appendingPathComponent("proxy-requests.log"), encoding: .utf8)
        let lines = log.split(whereSeparator: \.isNewline).map(String.init)
        #expect(!lines.contains { !$0.hasPrefix("GET ") }, "客户端与测试只应发出 GET 请求")
        #expect(!lines.contains { $0.contains("/exec") || $0.contains("/local-exec") || $0.contains("/approvals/") })
    }
}
