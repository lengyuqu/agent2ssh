import Foundation
import Testing
@testable import Agent2SSHNative

// MARK: - Columns

@Suite @MainActor struct PM13AuditColumnsTests {
    @Test func defaultsShowTheOverviewColumnsAndHideTheOptionalOnes() {
        let columns = AuditColumns.defaults
        #expect(columns.isDefault)
        #expect(columns.rendered(width: 1000) == [
            .host, .source, .time, .command, .decision, .result, .exitCode, .risk,
        ])
        #expect(!columns.visible.contains(.duration))
        #expect(!columns.visible.contains(.changeID))
        #expect(!columns.visible.contains(.reason))
        #expect(!columns.visible.contains(.id))
    }

    @Test func togglingAColumnChangesOnlyThatColumnAndCanBeRestored() {
        var columns = AuditColumns.defaults
        columns.toggle(.source)
        #expect(!columns.visible.contains(.source))
        #expect(!columns.isDefault)
        columns.toggle(.duration)
        #expect(columns.visible.contains(.duration))
        columns.set(.reason, visible: true)
        #expect(columns.visible.contains(.reason))
        columns.restoreDefaults()
        #expect(columns == .defaults)
        #expect(columns.isDefault)
    }

    @Test func narrowWindowFoldsColumnsWithoutTouchingThePreference() {
        var columns = AuditColumns.defaults
        let before = columns.visible
        let narrow = columns.rendered(width: 600)
        #expect(narrow == [.host, .time, .command, .decision, .result])
        #expect(columns.visible == before, "窄窗只改变渲染子集，不改列偏好")
        #expect(columns.foldedByNarrowLayout(width: 600) == [.source, .exitCode, .risk])
        #expect(columns.rendered(width: 1000).contains(.source))
        #expect(columns.foldedByNarrowLayout(width: 1000).isEmpty)
        #expect(!AuditColumns.isNarrow(width: AuditColumns.narrowThreshold))
        #expect(AuditColumns.isNarrow(width: AuditColumns.narrowThreshold - 1))
        #expect(!AuditColumns.isNarrow(width: nil))
    }

    @Test func orderingIsStableRegardlessOfToggleOrder() {
        var columns = AuditColumns.defaults
        columns.toggle(.reason)
        columns.toggle(.host)
        columns.toggle(.host)
        let rendered = columns.rendered(width: 1000)
        let expected: [AuditColumn] = [.host, .source, .time, .command, .decision, .result,
                                       .exitCode, .risk, .reason]
        #expect(rendered == expected)
    }
}

// MARK: - Selection and copy

@Suite @MainActor struct PM13AuditSelectionTests {
    private struct Fixture {
        let entries: [AuditEntry]
        let raw: [String: AuditJSONValue]
        let payloads: [[String: Any]]
    }

    private func fixture() -> Fixture {
        let sharedTS = "2026-12-25T12:00:00Z"
        let payloads: [[String: Any]] = [
            [
                "id": "id-3", "ts": sharedTS, "host": "alpha", "command": "printf 'a,b\\n'",
                "exit_code": 0, "duration_ms": 12, "risk_level": "low", "decision": "auto_allowed",
                "outcome": "success", "source": "native", "action": "exec",
                "reason": NSNull(), "change_id": "CHG-1", "side_effect": "只读",
            ],
            [
                "id": "id-1", "ts": sharedTS, "host": "alpha",
                "command": "echo \"quoted, 中文\"\nsecond line",
                "exit_code": 1, "duration_ms": 12.5, "risk_level": "high",
                "decision": "approved", "outcome": "error", "source": "mcp", "action": "exec",
                "reason": "rollout", "change_id": NSNull(), "original_command": "echo original",
            ],
            [
                "id": "id-2", "ts": sharedTS, "host": "alpha", "command": "echo blocked",
                "exit_code": NSNull(), "duration_ms": 0, "risk_level": "blocked",
                "decision": "blocked", "outcome": "blocked", "source": "native", "action": "exec",
                "reason": NSNull(), "change_id": NSNull(),
            ],
            [
                "id": "id-4", "ts": sharedTS, "host": "beta",
                "command": "echo <REDACTED:bearer>",
                "exit_code": 0, "duration_ms": 3, "risk_level": "low",
                "decision": "auto_allowed", "outcome": "success", "source": "cli", "action": "exec",
                "reason": NSNull(), "change_id": NSNull(),
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: payloads)
        let entries = try! Daemon.decode([AuditEntry].self, from: data)
        let raw = AuditService.decodeRawRows(data)
        return Fixture(entries: entries, raw: raw, payloads: payloads)
    }

    @Test func localResultFilterOnlyAffectsVisibleRowsAndKeepsOrder() {
        let f = fixture()
        let all = AuditSelection.visibleRows(f.entries, resultFilter: "")
        #expect(all.map(\.id) == ["id-3", "id-1", "id-2", "id-4"])
        let errors = AuditSelection.visibleRows(f.entries, resultFilter: "error")
        #expect(errors.map(\.id) == ["id-1"])
        let blocked = AuditSelection.visibleRows(f.entries, resultFilter: "not_executed")
        #expect(blocked.map(\.id) == ["id-2"],
                "decision=blocked 的条目按结果口径归为 not_executed")
        #expect(AuditSelection.visibleRows(f.entries, resultFilter: "timeout").isEmpty)
    }

    @Test func selectionIsKeyedByIDAndCopiesInDisplayOrderNotClickOrder() {
        let f = fixture()
        let ids: Set<String> = ["id-4", "id-1", "missing-id"]
        let selected = AuditSelection.selectedRows(f.entries, resultFilter: "", ids: ids)
        #expect(selected.map(\.id) == ["id-1", "id-4"],
                "复制必须按显示顺序，而不是 Set 的任意顺序")
        #expect(selected.map(\.id) != ["id-4", "id-1"])
    }

    @Test func selectAllOnlySelectsCurrentlyVisibleRows() {
        let f = fixture()
        var ids = Set<String>()
        AuditSelection.toggleAll(&ids, rows: f.entries, resultFilter: "success")
        #expect(ids == ["id-3", "id-4"], "本地结果筛选生效时，全选只覆盖可见行")
        #expect(AuditSelection.allSelected(f.entries, resultFilter: "success", ids: ids))
        #expect(!AuditSelection.allSelected(f.entries, resultFilter: "", ids: ids))
        AuditSelection.toggleAll(&ids, rows: f.entries, resultFilter: "success")
        #expect(ids.isEmpty)
        // Empty visible set never reports all-selected.
        #expect(!AuditSelection.allSelected(f.entries, resultFilter: "timeout", ids: ["id-1"]))
        AuditSelection.toggleAll(&ids, rows: f.entries, resultFilter: "timeout")
        #expect(ids.isEmpty)
    }

    @Test func pruningDropsStaleOrFilteredHiddenIDs() {
        let f = fixture()
        let pruned = AuditSelection.prune(["id-1", "id-2", "gone"], rows: f.entries,
                                          resultFilter: "error")
        #expect(pruned == ["id-1"])
        let unchanged = AuditSelection.prune(["id-3", "id-1"], rows: f.entries, resultFilter: "")
        #expect(unchanged == ["id-3", "id-1"])
    }

    @Test func copyJSONKeepsRawFieldsValuesNullsAndDisplayOrder() throws {
        let f = fixture()
        let text = try #require(AuditSelection.copyJSON(
            rows: f.entries, resultFilter: "", ids: ["id-4", "id-2", "id-1", "id-3"],
            rawByID: f.raw))
        let parsed = try #require(JSONSerialization.jsonObject(
            with: Data(text.utf8)) as? [[String: Any]])
        // Display order is the fixture order (id-3, id-1, id-2, id-4), never
        // the click/set order.
        #expect(parsed.compactMap { $0["id"] as? String } == ["id-3", "id-1", "id-2", "id-4"])
        #expect(parsed[0]["side_effect"] as? String == "只读",
                "客户端未建模的原始字段也必须保留")
        #expect(parsed[0]["reason"] is NSNull, "显式 null 必须保留")
        #expect(parsed[0]["change_id"] as? String == "CHG-1")
        #expect(parsed[1]["command"] as? String == "echo \"quoted, 中文\"\nsecond line",
                "换行、引号、逗号与中文必须原样保留")
        #expect(parsed[1]["original_command"] as? String == "echo original")
        #expect(parsed[1]["duration_ms"] as? Double == 12.5)
        #expect(parsed[1]["reason"] as? String == "rollout")
        #expect(parsed[2]["exit_code"] is NSNull, "显式 null 必须保留")
        #expect(parsed[2]["reason"] is NSNull)
        #expect(parsed[3]["command"] as? String == "echo <REDACTED:bearer>")
    }

    @Test func copyJSONFallsBackToTypedEntryWithoutRawBytes() throws {
        let f = fixture()
        let text = try #require(AuditSelection.copyJSON(
            rows: f.entries, resultFilter: "", ids: ["id-1"], rawByID: [:]))
        let parsed = try #require(JSONSerialization.jsonObject(
            with: Data(text.utf8)) as? [[String: Any]])
        #expect(parsed.count == 1)
        #expect(parsed[0]["id"] as? String == "id-1")
        #expect(parsed[0]["original_command"] as? String == "echo original")
        #expect(parsed[0]["command"] as? String == "echo \"quoted, 中文\"\nsecond line")
    }

    @Test func copyJSONRefusesEmptySelection() {
        let f = fixture()
        #expect(AuditSelection.copyJSON(rows: f.entries, resultFilter: "", ids: [],
                                        rawByID: f.raw) == nil)
        #expect(AuditSelection.copyJSON(rows: f.entries, resultFilter: "timeout",
                                        ids: ["id-1"], rawByID: f.raw) == nil)
    }
}

// MARK: - Export payloads

@Suite @MainActor struct PM13AuditExportTests {
    private struct Fixture {
        let entries: [AuditEntry]
        let raw: [String: AuditJSONValue]
    }

    private func fixture() -> Fixture {
        let sharedTS = "2026-12-25T12:00:00Z"
        let payloads: [[String: Any]] = [
            [
                "id": "same-a", "ts": sharedTS, "host": "alpha", "command": "echo 中文, \"quoted\"\nline2",
                "exit_code": 0, "duration_ms": 12, "risk_level": "low",
                "reason": NSNull(), "change_id": "CHG,1", "source": "native",
                "action": "exec", "outcome": "success", "decision": "auto_allowed",
                "side_effect": "custom-field",
            ],
            [
                "id": "same-b", "ts": sharedTS, "host": "alpha", "command": "echo <REDACTED:token>",
                "exit_code": NSNull(), "duration_ms": 0, "risk_level": "blocked",
                "reason": "why,\"now\"\nnext", "change_id": NSNull(), "source": "mcp",
                "action": "exec", "outcome": "blocked", "decision": "blocked",
            ],
            [
                "id": "same-c", "ts": sharedTS, "host": "beta", "command": "printf ok",
                "exit_code": 1, "duration_ms": 7.5, "risk_level": "high",
                "reason": NSNull(), "change_id": NSNull(), "source": NSNull(),
                "action": "exec", "outcome": "error", "decision": "approved",
                "original_command": "printf original",
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: payloads)
        let entries = try! Daemon.decode([AuditEntry].self, from: data)
        return Fixture(entries: entries, raw: AuditService.decodeRawRows(data))
    }

    @Test func serverExportQueryCarriesAppliedFiltersLimitAndFormat() throws {
        let since = Date(timeIntervalSince1970: 1_767_225_600)
        let until = Date(timeIntervalSince1970: 1_767_312_000)
        let query = AuditQuery(host: "alpha", agent: "native", search: "a+b c,中\"文",
                               decision: "approved", since: since, until: until)
        let items = AuditExport.exportQueryItems(query, format: .csv)
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        #expect(value("limit") == "5000")
        #expect(value("format") == "csv")
        #expect(value("host") == "alpha")
        #expect(value("agent") == "native")
        #expect(value("search") == "a+b c,中\"文")
        #expect(value("decision") == "approved")
        #expect(value("since") == Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(since))
        #expect(value("until") == Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(until))
        // The client-only result filter is not a server parameter and must never
        // appear as one.
        #expect(!items.contains { $0.name == "result" || $0.name == "outcome" })
    }

    @Test func exportPathPercentEncodesFormsReservedCharacters() throws {
        let query = AuditQuery(host: "alpha", agent: "native", search: "a+b & c=d,中\"文\n下一行",
                               decision: "approved")
        let path = AuditExport.exportPath(query, format: .jsonl)
        #expect(path.hasPrefix("/audit/export?"))
        #expect(path.contains("format=jsonl"))
        #expect(path.contains("limit=5000"))
        #expect(!path.contains("+"), "加号必须编码，避免被表单解码成空格")
        let components = try #require(URLComponents(string: path))
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        #expect(value("search") == "a+b & c=d,中\"文\n下一行")
        #expect(value("host") == "alpha")
        #expect(value("decision") == "approved")
    }

    @Test func serverPolicyDisablesExportWhenLocalFilterCannotBeExpressed() {
        #expect(AuditExportPolicy.serverAllowed(filters: .init(), online: true, loaded: true))
        #expect(!AuditExportPolicy.serverAllowed(filters: .init(result: "success"), online: true, loaded: true),
                "本地结果筛选生效时不能放宽为仅服务端条件导出")
        #expect(!AuditExportPolicy.serverAllowed(filters: .init(), online: false, loaded: true))
        #expect(!AuditExportPolicy.serverAllowed(filters: .init(), online: true, loaded: false))
        #expect(AuditExportPolicy.localAllowed(count: 3, busy: false))
        #expect(!AuditExportPolicy.localAllowed(count: 0, busy: false))
        #expect(!AuditExportPolicy.localAllowed(count: 3, busy: true))
    }

    @Test func localJSONLKeepsOrderRawFieldsAndValuesPerLine() throws {
        let f = fixture()
        let data = AuditExport.localData(rows: f.entries, rawByID: f.raw, format: .jsonl)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.hasSuffix("\n"))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count == 3, "命令或原因里的换行必须被转义，不能多出一行")
        var objects: [[String: Any]] = []
        for line in lines {
            let object = try #require(JSONSerialization.jsonObject(
                with: Data(line.utf8)) as? [String: Any])
            objects.append(object)
        }
        #expect(objects.compactMap { $0["id"] as? String } == ["same-a", "same-b", "same-c"])
        #expect(objects[0]["command"] as? String == "echo 中文, \"quoted\"\nline2")
        #expect(objects[0]["side_effect"] as? String == "custom-field")
        #expect(objects[0]["reason"] is NSNull)
        #expect(objects[1]["command"] as? String == "echo <REDACTED:token>")
        #expect(objects[1]["exit_code"] is NSNull)
        #expect(objects[1]["reason"] as? String == "why,\"now\"\nnext")
        #expect(objects[2]["original_command"] as? String == "printf original")
        #expect(objects[2]["duration_ms"] as? Double == 7.5)
        #expect(AuditExport.recordCount(data: data, format: .jsonl) == 3)
    }

    @Test func localCSVMatchesDaemonColumnsEscapesAndOrder() throws {
        let f = fixture()
        let data = AuditExport.localData(rows: f.entries, rawByID: f.raw, format: .csv)
        let text = try #require(String(data: data, encoding: .utf8))
        let records = parseCSV(text)
        #expect(records.first == [
            "id", "timestamp", "host", "command", "exit_code", "duration_ms",
            "risk_level", "reason", "change_id", "source",
        ])
        #expect(records.count == 4)
        #expect(records[1][0] == "same-a")
        #expect(records[1][3] == "echo 中文, \"quoted\"\nline2")
        #expect(records[1][6] == "low")
        #expect(records[1][8] == "CHG,1")
        #expect(records[2][0] == "same-b")
        #expect(records[2][3] == "echo <REDACTED:token>")
        #expect(records[2][4] == "", "null exit_code 写成空单元格")
        #expect(records[2][7] == "why,\"now\"\nnext")
        #expect(records[3][0] == "same-c")
        #expect(records[3][5] == "7.5")
        #expect(records[3][7] == "")
        #expect(records[3][9] == "")
        #expect(AuditExport.recordCount(data: data, format: .csv) == 3)
        // An empty visible selection still has the header and zero rows.
        let empty = AuditExport.localData(rows: [], rawByID: [:], format: .csv)
        #expect(String(data: empty, encoding: .utf8) == AuditExport.csvHeader + "\n")
        #expect(AuditExport.recordCount(data: empty, format: .csv) == 0)
        let emptyJSONL = AuditExport.localData(rows: [], rawByID: [:], format: .jsonl)
        #expect(emptyJSONL.isEmpty)
    }

    @Test func suggestedFilenameCarriesScopeAndFormat() {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        let server = AuditExport.suggestedFilename(scope: .server, format: .jsonl, now: now)
        let local = AuditExport.suggestedFilename(scope: .localVisible, format: .csv, now: now)
        #expect(server.hasPrefix("agent2ssh-audit-filtered-"))
        #expect(server.hasSuffix(".jsonl"))
        #expect(local.hasPrefix("agent2ssh-audit-visible-"))
        #expect(local.hasSuffix(".csv"))
        #expect(!server.contains(":") && !server.contains("/"))
    }

    @Test func failureClassificationDistinguishesPermissionOldVersionAndServer() {
        let denied = DaemonError(message: "admin token required", status: 403)
        #expect(AuditExportFailure.classify(denied) == .permissionDenied(403))
        #expect(AuditExportFailure.classify(denied).message.contains("403"))
        #expect(AuditExportFailure.classify(denied).message.contains("权限"))
        let unauthorized = DaemonError(message: "bad token", status: 401)
        #expect(AuditExportFailure.classify(unauthorized) == .permissionDenied(401))
        for status in [404, 405] {
            let error = DaemonError(message: "not found", status: status)
            #expect(AuditExportFailure.classify(error) == .unsupportedDaemon(status))
            #expect(AuditExportFailure.classify(error).message.contains("版本"))
        }
        let server = DaemonError(message: "boom", status: 500)
        #expect(AuditExportFailure.classify(server) == .server(status: 500, message: "boom"))
        #expect(AuditExportFailure.classify(server).message.contains("boom"))
        let transport = URLError(.cannotConnectToHost)
        if case .server(let status, _) = AuditExportFailure.classify(transport) {
            #expect(status == nil)
        } else {
            Issue.record("传输错误应归类为导出失败")
        }
    }

    // MARK: Export controller

    @MainActor private func waitUntil(_ label: String, timeout: Duration = .seconds(3),
                                     _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                Issue.record("等待超时：\(label)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor final class FetchGate {
        private var continuation: CheckedContinuation<Data, any Error>?
        private(set) var waiting = false
        func wait() async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                self.waiting = true
            }
        }
        func resume(returning data: Data) {
            waiting = false
            let pending = continuation
            continuation = nil
            pending?.resume(returning: data)
        }
        func resume(throwing error: any Error) {
            waiting = false
            let pending = continuation
            continuation = nil
            pending?.resume(throwing: error)
        }
    }

    @MainActor final class ExportRecorder {
        var saves: [(String, AuditExportFormat)] = []
        var fetches: [(AuditQuery, AuditExportFormat)] = []
        var writes: [(Data, URL)] = []
        var serverError: (any Error)?
        var writeError: (any Error)?
        var saveResult: URL? = URL(fileURLWithPath: "/tmp/m13-export.out")
        var fetchData = Data("{\"id\":\"same-a\"}\n".utf8)
        var gate: FetchGate?

        func savePanel(_ suggested: String, _ format: AuditExportFormat) -> URL? {
            saves.append((suggested, format))
            return saveResult
        }

        func fetch(_ query: AuditQuery, _ format: AuditExportFormat) async throws -> Data {
            fetches.append((query, format))
            if let gate { return try await gate.wait() }
            if let serverError { throw serverError }
            return fetchData
        }

        func write(_ data: Data, _ url: URL) throws {
            if let writeError { throw writeError }
            writes.append((data, url))
        }
    }

    private func snapshot(_ scope: AuditExportScope = .server,
                          format: AuditExportFormat = .jsonl,
                          query: AuditQuery = AuditQuery(host: "alpha", decision: "approved")) -> AuditExportSnapshot {
        AuditExportSnapshot(scope: scope, query: query, format: format)
    }

    private func start(_ controller: AuditExportController, _ recorder: ExportRecorder,
                       snapshot: AuditExportSnapshot, instance: UUID = UUID(),
                       currentInstance: @escaping @MainActor () -> UUID = { UUID() },
                       rows: [AuditEntry] = [], rawByID: [String: AuditJSONValue] = [:]) {
        controller.start(
            snapshot: snapshot, rows: rows, rawByID: rawByID,
            instanceToken: instance,
            currentInstance: currentInstance,
            savePanel: { suggested, format in recorder.savePanel(suggested, format) },
            fetchServer: { query, format in try await recorder.fetch(query, format) },
            write: { data, url in try recorder.write(data, url) }
        )
    }

    @Test func cancellingTheSavePanelWritesNothingAndNeverFetches() async {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        recorder.saveResult = nil
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(), instance: instance,
              currentInstance: { instance })
        #expect(recorder.saves.count == 1)
        #expect(recorder.saves.first?.1 == .jsonl)
        #expect(recorder.fetches.isEmpty, "取消保存不得发起导出请求")
        #expect(recorder.writes.isEmpty)
        #expect(!controller.busy)
        #expect(controller.lastFailure == .cancelled)
        #expect(controller.notice?.contains("取消") == true)
        #expect(controller.lastReceipt == nil)
    }

    @Test func filterChangeWhileTheSavePanelIsOpenCancelsTheFrozenScope() {
        let controller = AuditExportController()
        let instance = UUID()
        var fetched = false
        var wrote = false
        controller.start(snapshot: snapshot(.localSample), rows: [], rawByID: [:],
                         instanceToken: instance, currentInstance: { instance },
                         savePanel: { _, _ in
                             controller.cancelPending(reason: .superseded)
                             return URL(fileURLWithPath: "/tmp/m13-export.out")
                         }, fetchServer: { _, _ in
                             fetched = true
                             return Data()
                         }, write: { _, _ in wrote = true })
        #expect(controller.lastFailure == .superseded)
        #expect(!controller.busy)
        #expect(!fetched)
        #expect(!wrote)
    }

    @Test func serverExportSuccessWritesReturnedBytesAndReportsCount() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let instance = UUID()
        let query = AuditQuery(host: "alpha", search: "中文", decision: "approved")
        start(controller, recorder, snapshot: snapshot(format: .jsonl, query: query),
              instance: instance, currentInstance: { instance })
        try await waitUntil("server export completes") {
            controller.lastReceipt != nil && !controller.busy
        }
        #expect(recorder.fetches.count == 1)
        #expect(recorder.fetches.first?.0 == query)
        #expect(recorder.fetches.first?.1 == .jsonl)
        #expect(recorder.writes.count == 1)
        #expect(recorder.writes.first?.0 == recorder.fetchData)
        #expect(recorder.writes.first?.1.path == "/tmp/m13-export.out")
        let receipt = try #require(controller.lastReceipt)
        #expect(receipt.count == 1)
        #expect(receipt.scope == .server)
        #expect(receipt.format == .jsonl)
        #expect(controller.lastFailure == nil)
        #expect(controller.notice?.contains("已导出") == true)
        #expect(controller.notice?.contains("1") == true)
    }

    @Test func localVisibleExportUsesFrozenRowsWithoutFetching() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let data = try! JSONSerialization.data(withJSONObject: [[
            "id": "local-1", "ts": "2026-12-25T12:00:00Z", "host": "alpha",
            "command": "echo \"本地\"", "exit_code": 0, "duration_ms": 1,
            "risk_level": "low", "outcome": "success",
        ]])
        let entries = try Daemon.decode([AuditEntry].self, from: data)
        let raw = AuditService.decodeRawRows(data)
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(.localVisible, format: .csv),
              instance: instance, currentInstance: { instance }, rows: entries, rawByID: raw)
        try await waitUntil("local export completes") {
            controller.lastReceipt != nil && !controller.busy
        }
        #expect(recorder.fetches.isEmpty, "本地导出不调用 daemon")
        #expect(recorder.writes.count == 1)
        let written = try #require(recorder.writes.first?.0)
        let text = try #require(String(data: written, encoding: .utf8))
        #expect(text.contains("local-1"))
        #expect(text.contains("echo \"\"本地\"\"") || text.contains("echo \"\"本地\"\""))
        let receipt = try #require(controller.lastReceipt)
        #expect(receipt.count == 1)
        #expect(receipt.scope == .localVisible)
        #expect(receipt.format == .csv)
    }

    @Test func permissionDeniedAndOldDaemonFailWithoutWriting() async throws {
        for (status, expected): (Int, AuditExportFailure) in [
            (403, .permissionDenied(403)),
            (404, .unsupportedDaemon(404)),
            (405, .unsupportedDaemon(405)),
        ] {
            let controller = AuditExportController()
            let recorder = ExportRecorder()
            recorder.serverError = DaemonError(message: "refused", status: status)
            let instance = UUID()
            start(controller, recorder, snapshot: snapshot(), instance: instance,
                  currentInstance: { instance })
            try await waitUntil("failure \(status)") {
                controller.lastFailure != nil && !controller.busy
            }
            #expect(controller.lastFailure == expected)
            #expect(recorder.writes.isEmpty, "HTTP \(status) 不得写文件")
            #expect(controller.notice?.contains("未写入文件") == true)
            #expect(controller.lastReceipt == nil)
        }
    }

    @Test func writeFailureIsReportedAndNotCalledSuccessful() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        recorder.writeError = CocoaError(.fileWriteNoPermission)
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(), instance: instance,
              currentInstance: { instance })
        try await waitUntil("write failure") {
            controller.lastFailure != nil && !controller.busy
        }
        guard case .writeFailed = try #require(controller.lastFailure) else {
            Issue.record("写入失败应归类为 writeFailed，实际 \(String(describing: controller.lastFailure))")
            return
        }
        #expect(controller.lastReceipt == nil)
        #expect(controller.notice?.contains("无法写入文件") == true)
    }

    @Test func daemonSwitchDuringFetchDiscardsTheResultWithoutWriting() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let gate = FetchGate()
        recorder.gate = gate
        var instance = UUID()
        let oldInstance = instance
        start(controller, recorder, snapshot: snapshot(), instance: oldInstance,
              currentInstance: { instance })
        try await waitUntil("fetch waiting") { gate.waiting }
        // The connected instance changes while the request is in flight.
        instance = UUID()
        gate.resume(returning: Data("{\"id\":\"late\"}\n".utf8))
        try await waitUntil("daemon change reported") {
            controller.lastFailure != nil && !controller.busy
        }
        #expect(controller.lastFailure == .daemonChanged)
        #expect(recorder.writes.isEmpty, "daemon 切换后迟到响应不得写入文件")
        #expect(controller.notice?.contains("daemon 已切换") == true)
        #expect(controller.lastReceipt == nil)
    }

    @Test func cancelPendingLetsALateResponseArriveWithoutWritingOrOverwritingNotice() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let gate = FetchGate()
        recorder.gate = gate
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(), instance: instance,
              currentInstance: { instance })
        try await waitUntil("fetch waiting") { gate.waiting }
        controller.cancelPending(reason: .superseded)
        #expect(!controller.busy)
        #expect(controller.lastFailure == .superseded)
        let noticeAfterCancel = controller.notice
        // The stale reply lands after the export was superseded.
        gate.resume(returning: Data("{\"id\":\"stale\"}\n".utf8))
        try await Task.sleep(for: .milliseconds(60))
        #expect(recorder.writes.isEmpty)
        #expect(controller.lastReceipt == nil)
        #expect(controller.lastFailure == .superseded)
        #expect(controller.notice == noticeAfterCancel, "迟到响应不得覆盖取消提示")
        #expect(!controller.busy)
    }

    @Test func daemonSwitchAfterAQueryCancellationPromotesTheReasonAndNotice() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let gate = FetchGate()
        recorder.gate = gate
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(), instance: instance,
              currentInstance: { instance })
        try await waitUntil("fetch waiting") { gate.waiting }
        // SwiftUI can deliver the query reset before the instance change.
        controller.cancelPending(reason: .superseded)
        #expect(controller.lastFailure == .superseded)
        controller.cancelPending(reason: .daemonChanged)
        #expect(controller.lastFailure == .daemonChanged)
        #expect(controller.notice?.contains("daemon 已切换") == true)
        gate.resume(returning: Data("{\"id\":\"late\"}\n".utf8))
        try await Task.sleep(for: .milliseconds(60))
        #expect(recorder.writes.isEmpty)
        #expect(controller.notice?.contains("daemon 已切换") == true)
        // Leaving the page afterwards must not overwrite the daemon notice.
        controller.cancelPending(reason: .cancelled)
        #expect(controller.lastFailure == .daemonChanged)
    }

    @Test func aNewerExportAfterCancelWritesOnlyItsOwnData() async throws {
        let controller = AuditExportController()
        let recorder = ExportRecorder()
        let firstGate = FetchGate()
        recorder.gate = firstGate
        let instance = UUID()
        start(controller, recorder, snapshot: snapshot(format: .jsonl, query: AuditQuery(host: "alpha")),
              instance: instance, currentInstance: { instance })
        try await waitUntil("first fetch waiting") { firstGate.waiting }
        controller.cancelPending(reason: .superseded)
        recorder.gate = nil
        recorder.fetchData = Data("{\"id\":\"fresh-1\"}\n{\"id\":\"fresh-2\"}\n".utf8)
        start(controller, recorder, snapshot: snapshot(format: .jsonl, query: AuditQuery(host: "beta")),
              instance: instance, currentInstance: { instance })
        try await waitUntil("second export completes") {
            controller.lastReceipt != nil && !controller.busy
        }
        let secondPath = recorder.writes.last?.1.path
        firstGate.resume(returning: Data("{\"id\":\"stale\"}\n".utf8))
        try await Task.sleep(for: .milliseconds(60))
        #expect(recorder.writes.count == 1, "旧的迟到响应不得写入")
        #expect(recorder.writes.first?.1.path == secondPath)
        let receipt = try #require(controller.lastReceipt)
        #expect(receipt.count == 2)
        #expect(receipt.query.host == "beta")
    }
}

private func parseCSV(_ text: String) -> [[String]] {
    var records: [[String]] = []
    var row: [String] = []
    var field = ""
    var inQuotes = false
    var index = text.startIndex
    while index < text.endIndex {
        let char = text[index]
        if inQuotes {
            if char == "\"" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "\"" {
                    field.append("\"")
                    index = next
                } else {
                    inQuotes = false
                }
            } else {
                field.append(char)
            }
        } else {
            switch char {
            case "\"":
                inQuotes = true
            case ",":
                row.append(field)
                field = ""
            case "\n":
                row.append(field)
                field = ""
                records.append(row)
                row = []
            case "\r":
                break
            default:
                field.append(char)
            }
        }
        index = text.index(after: index)
    }
    if !field.isEmpty || !row.isEmpty {
        row.append(field)
        records.append(row)
    }
    return records
}
