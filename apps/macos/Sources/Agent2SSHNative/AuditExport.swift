import Foundation
import Observation

// MARK: - Raw JSON preservation

/// A lossless-enough JSON tree used to keep the daemon's original audit field
/// names and values for copy/export. The typed `AuditEntry` is the view model;
/// this is the wire value it came from, including fields the client does not
/// model (for example `side_effect`) and explicit `null`s.
indirect enum AuditJSONValue: Codable, Equatable, Sendable {
    struct Field: Equatable, Sendable {
        let key: String
        let value: AuditJSONValue
    }

    case object([Field])
    case array([AuditJSONValue])
    case string(String)
    case number(AuditJSONNumber)
    case bool(Bool)
    case null

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) {
            self.intValue = intValue
            self.stringValue = String(intValue)
        }
    }

    private static let preferredFieldOrder = [
        "id", "ts", "host", "command", "exit_code", "duration_ms", "risk_level",
        "reason", "change_id", "side_effect", "source", "action", "outcome",
        "decision", "decided_by", "original_command", "risk_unclassified",
    ]

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: AnyKey.self) {
            let keys = container.allKeys.sorted { left, right in
                let l = Self.preferredFieldOrder.firstIndex(of: left.stringValue) ?? Int.max
                let r = Self.preferredFieldOrder.firstIndex(of: right.stringValue) ?? Int.max
                if l != r { return l < r }
                return left.stringValue < right.stringValue
            }
            var fields: [Field] = []
            for key in keys {
                fields.append(Field(key: key.stringValue,
                                    value: try container.decode(AuditJSONValue.self, forKey: key)))
            }
            self = .object(fields)
            return
        }
        if var container = try? decoder.unkeyedContainer() {
            var values: [AuditJSONValue] = []
            while !container.isAtEnd {
                values.append(try container.decode(AuditJSONValue.self))
            }
            self = .array(values)
            return
        }
        let single = try decoder.singleValueContainer()
        if single.decodeNil() {
            self = .null
        } else if let bool = try? single.decode(Bool.self) {
            self = .bool(bool)
        } else if let integer = try? single.decode(Int64.self) {
            self = .number(.integer(integer))
        } else if let double = try? single.decode(Double.self) {
            self = .number(.double(double))
        } else {
            self = .string(try single.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .object(let fields):
            var container = encoder.container(keyedBy: AnyKey.self)
            for field in fields {
                try container.encode(field.value, forKey: AnyKey(stringValue: field.key)!)
            }
        case .array(let values):
            var container = encoder.unkeyedContainer()
            for value in values {
                try container.encode(value)
            }
        case .string(let string):
            var container = encoder.singleValueContainer()
            try container.encode(string)
        case .number(let number):
            var container = encoder.singleValueContainer()
            switch number {
            case .integer(let value): try container.encode(value)
            case .double(let value): try container.encode(value)
            }
        case .bool(let bool):
            var container = encoder.singleValueContainer()
            try container.encode(bool)
        case .null:
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
    }

    subscript(key: String) -> AuditJSONValue? {
        guard case .object(let fields) = self else { return nil }
        return fields.first { $0.key == key }?.value
    }

    var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var integerValue: Int64? {
        guard case .number(.integer(let value)) = self else { return nil }
        return value
    }

    /// Plain text for one CSV cell. JSON null/missing becomes an empty cell,
    /// matching the daemon's CSV writer (`reason.unwrap_or("")`).
    var csvText: String {
        switch self {
        case .string(let value): return value
        case .number(let number): return number.text
        case .bool(let value): return value ? "true" : "false"
        case .null: return ""
        case .array, .object: return encodedString(pretty: false) ?? ""
        }
    }

    func encodedString(pretty: Bool) -> String? {
        let encoder = JSONEncoder()
        if pretty {
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.withoutEscapingSlashes]
        }
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

enum AuditJSONNumber: Equatable, Sendable {
    case integer(Int64)
    case double(Double)

    var text: String {
        switch self {
        case .integer(let value): return String(value)
        case .double(let value):
            if value.isFinite, value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
                return String(Int64(value))
            }
            return String(value)
        }
    }
}

// MARK: - Audit types

extension AuditEntry {
    /// Fallback when raw bytes are unavailable (unit tests building entries from
    /// a dictionary, or a daemon that returned a shape we could not mirror).
    /// Field names follow the daemon's snake_case wire format.
    var canonicalJSONValue: AuditJSONValue {
        var fields: [AuditJSONValue.Field] = [
            .init(key: "id", value: .string(id)),
            .init(key: "ts", value: .string(ts)),
            .init(key: "host", value: .string(host)),
            .init(key: "command", value: .string(command)),
            .init(key: "exit_code", value: exitCode.map { .number(.integer(Int64($0))) } ?? .null),
            .init(key: "duration_ms", value: Self.durationJSON(durationMs)),
            .init(key: "risk_level", value: .string(riskLevel)),
            .init(key: "reason", value: reason.map { .string($0) } ?? .null),
            .init(key: "change_id", value: changeId.map { .string($0) } ?? .null),
            .init(key: "source", value: source.map { .string($0) } ?? .null),
            .init(key: "action", value: action.map { .string($0) } ?? .null),
            .init(key: "outcome", value: outcome.map { .string($0) } ?? .null),
            .init(key: "decision", value: decision.map { .string($0) } ?? .null),
            .init(key: "decided_by", value: decidedBy.map { .string($0) } ?? .null),
        ]
        if let original = originalCommand {
            fields.append(.init(key: "original_command", value: .string(original)))
        }
        if riskUnclassified == true {
            fields.append(.init(key: "risk_unclassified", value: .bool(true)))
        }
        return .object(fields)
    }

    private static func durationJSON(_ value: Double) -> AuditJSONValue {
        if value.isFinite, value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
            return .number(.integer(Int64(value)))
        }
        return .number(.double(value))
    }
}

enum AuditAppliedScope {
    static func summary(_ query: AuditQuery) -> String {
        var parts: [String] = []
        let host = query.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let agent = query.agent.trimmingCharacters(in: .whitespacesAndNewlines)
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let decision = query.decision.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty { parts.append(L("主机 \(host)")) }
        if !agent.isEmpty { parts.append(L("来源 \(agent)")) }
        if !decision.isEmpty { parts.append(L("决策 \(ReviewLabels.decision(decision))")) }
        if !search.isEmpty { parts.append(L("搜索 \(search)")) }
        if let since = query.since {
            parts.append(L("起始 \(since.formatted(date: .numeric, time: .shortened))"))
        }
        if let until = query.until {
            parts.append(L("结束 \(until.formatted(date: .numeric, time: .shortened))"))
        }
        return parts.isEmpty ? L("无服务端条件") : parts.joined(separator: " · ")
    }
}

// MARK: - Selection helpers

/// Pure selection rules: selection is keyed by record ID and always projected
/// back onto the currently visible rows in display order.
enum AuditSelection {
    static func visibleRows(_ rows: [AuditEntry], resultFilter: String) -> [AuditEntry] {
        guard !resultFilter.isEmpty else { return rows }
        return rows.filter { $0.result == resultFilter }
    }

    static func selectedRows(_ rows: [AuditEntry], resultFilter: String,
                             ids: Set<String>) -> [AuditEntry] {
        visibleRows(rows, resultFilter: resultFilter).filter { ids.contains($0.id) }
    }

    static func allSelected(_ rows: [AuditEntry], resultFilter: String, ids: Set<String>) -> Bool {
        let visible = visibleRows(rows, resultFilter: resultFilter)
        guard !visible.isEmpty else { return false }
        return visible.allSatisfy { ids.contains($0.id) }
    }

    static func toggleAll(_ ids: inout Set<String>, rows: [AuditEntry], resultFilter: String) {
        let visible = visibleRows(rows, resultFilter: resultFilter)
        guard !visible.isEmpty else {
            ids.removeAll()
            return
        }
        let visibleIDs = Set(visible.map(\.id))
        if visible.allSatisfy({ ids.contains($0.id) }) {
            ids.subtract(visibleIDs)
        } else {
            ids.formUnion(visibleIDs)
        }
    }

    /// Prune against the whole matching sample. Sorting or resizing the visible
    /// page can hide a selection, but changing the query never carries it over.
    static func prune(_ ids: Set<String>, rows: [AuditEntry], resultFilter: String) -> Set<String> {
        let visibleIDs = Set(visibleRows(rows, resultFilter: resultFilter).map(\.id))
        return ids.intersection(visibleIDs)
    }

    /// JSON array in display order. Each object is the daemon's original JSON
    /// object when available, so field names, explicit nulls and values survive.
    static func copyJSON(rows: [AuditEntry], resultFilter: String, ids: Set<String>,
                         rawByID: [String: AuditJSONValue]) -> String? {
        let targets = selectedRows(rows, resultFilter: resultFilter, ids: ids)
        guard !targets.isEmpty else { return nil }
        let values = targets.map { rawByID[$0.id] ?? $0.canonicalJSONValue }
        return AuditJSONValue.array(values).encodedString(pretty: true)
    }
}

// MARK: - Export

enum AuditExportScope: Equatable, Sendable {
    /// Daemon `/audit/export` with the applied server-side filters only.
    case server
    case localVisible
    case localSample
    case localSelected

    var label: String {
        switch self {
        case .server: L("服务端条件")
        case .localVisible: L("表格已显示项")
        case .localSample: L("全部匹配样本")
        case .localSelected: L("所选记录")
        }
    }
}

enum AuditExportFormat: String, CaseIterable, Identifiable, Sendable {
    case jsonl
    case csv

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var fileExtension: String { rawValue }
}

struct AuditExportSnapshot: Equatable, Sendable {
    let scope: AuditExportScope
    let query: AuditQuery
    let format: AuditExportFormat
    var reachedLimit = false
}

struct AuditExportReceipt: Equatable, Sendable {
    let scope: AuditExportScope
    let format: AuditExportFormat
    let count: Int
    let path: String
    let query: AuditQuery
    let reachedLimit: Bool
}

enum AuditExportFailure: Error, Equatable, Sendable {
    case cancelled
    case permissionDenied(Int)
    case unsupportedDaemon(Int)
    case daemonUnavailable
    case daemonChanged
    case superseded
    case server(status: Int?, message: String)
    case writeFailed(String)

    static func classify(_ error: Error) -> AuditExportFailure {
        if let failure = error as? AuditExportFailure { return failure }
        if let daemon = error as? DaemonError {
            if let status = daemon.status {
                switch status {
                case 401, 403: return .permissionDenied(status)
                case 404, 405: return .unsupportedDaemon(status)
                default: return .server(status: status, message: daemon.message)
                }
            }
            return .server(status: nil, message: daemon.message)
        }
        return .server(status: nil, message: error.localizedDescription)
    }

    var message: String {
        switch self {
        case .cancelled:
            return L("已取消导出，未写入文件。")
        case .permissionDenied(let status):
            return L("没有导出权限：daemon 拒绝导出（HTTP \(status)，需要管理员令牌）。未写入文件；可改用「导出当前可见项」。")
        case .unsupportedDaemon(let status):
            return L("当前 daemon 版本不支持导出接口（HTTP \(status)）。未写入文件；可改用「导出当前可见项」。")
        case .daemonUnavailable:
            return L("daemon 不可用，无法执行服务端导出。未写入文件；可改用「导出当前可见项」。")
        case .daemonChanged:
            return L("daemon 已切换，已丢弃旧的导出结果，未写入文件。")
        case .superseded:
            return L("筛选条件已变化，已取消之前的导出，未写入文件。")
        case .server(_, let message):
            return L("导出失败：\(message)。未写入文件。")
        case .writeFailed(let message):
            return L("无法写入文件：\(message)。")
        }
    }
}

enum AuditExportPolicy {
    static func serverAllowed(filters: AuditLocalFilters, online: Bool, loaded: Bool) -> Bool {
        filters.isEmpty && online && loaded
    }

    static func localAllowed(count: Int, busy: Bool) -> Bool {
        count > 0 && !busy
    }
}

enum AuditExport {
    /// Use the same cap as the queried sample and override the daemon default.
    static var limit: Int { AuditQuery.limit }
    static let csvHeader = "id,timestamp,host,command,exit_code,duration_ms,risk_level,reason,change_id,source"

    static let fieldOrder = [
        "id", "ts", "host", "command", "exit_code", "duration_ms", "risk_level",
        "reason", "change_id", "side_effect", "source", "action", "outcome",
        "decision", "decided_by", "original_command", "risk_unclassified",
    ]

    static func exportQueryItems(_ query: AuditQuery, format: AuditExportFormat) -> [URLQueryItem] {
        query.parameters + [URLQueryItem(name: "format", value: format.rawValue)]
    }

    static func encodedPath(_ path: String, query: [URLQueryItem]) -> String {
        guard !query.isEmpty else { return path }
        var components = URLComponents()
        components.path = path
        components.queryItems = query
        let encoded = (components.percentEncodedQuery ?? "")
            .replacingOccurrences(of: "+", with: "%2B")
        return encoded.isEmpty ? path : "\(path)?\(encoded)"
    }

    static func exportPath(_ query: AuditQuery, format: AuditExportFormat) -> String {
        encodedPath("/audit/export", query: exportQueryItems(query, format: format))
    }

    static func suggestedFilename(scope: AuditExportScope, format: AuditExportFormat,
                                  now: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let kind: String
        switch scope {
        case .server: kind = "filtered"
        case .localVisible: kind = "visible"
        case .localSample: kind = "sample"
        case .localSelected: kind = "selected"
        }
        return "agent2ssh-audit-\(kind)-\(formatter.string(from: now)).\(format.fileExtension)"
    }

    // MARK: Local export (current visible rows)

    static func localData(rows: [AuditEntry], rawByID: [String: AuditJSONValue],
                          format: AuditExportFormat) -> Data {
        switch format {
        case .jsonl:
            var text = ""
            for row in rows {
                let value = rawByID[row.id] ?? row.canonicalJSONValue
                if let line = value.encodedString(pretty: false) {
                    text += line
                    text += "\n"
                }
            }
            return Data(text.utf8)
        case .csv:
            var text = csvHeader + "\n"
            for row in rows {
                let raw = rawByID[row.id]
                let cells = csvCells(row: row, raw: raw)
                text += cells.map(csvEscape).joined(separator: ",")
                text += "\n"
            }
            return Data(text.utf8)
        }
    }

    static func csvCells(row: AuditEntry, raw: AuditJSONValue?) -> [String] {
        func rawText(_ key: String) -> String? {
            guard let value = raw?[key] else { return nil }
            return value.csvText
        }
        let id = rawText("id") ?? row.id
        let timestamp = rawText("ts") ?? row.ts
        let host = rawText("host") ?? row.host
        let command = rawText("command") ?? row.command
        let exit: String
        if let rawExit = raw?["exit_code"], rawExit != .null {
            exit = rawExit.csvText
        } else {
            exit = row.exitCode.map(String.init) ?? ""
        }
        let duration: String
        if let rawDuration = raw?["duration_ms"], rawDuration != .null {
            duration = rawDuration.csvText
        } else {
            duration = AuditJSONNumber.double(row.durationMs).text
        }
        let risk = rawText("risk_level") ?? row.riskLevel
        let reason = rawText("reason") ?? row.reason ?? ""
        let change = rawText("change_id") ?? row.changeId ?? ""
        let source = rawText("source") ?? row.source ?? ""
        return [id, timestamp, host, command, exit, duration, risk, reason, change, source]
    }

    /// RFC 4180 escaping, matching `csv_escape` in the daemon: comma, quote and
    /// line breaks force quoting, embedded quotes are doubled.
    static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
            return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }
        return value
    }

    // MARK: Counts & notices

    static func recordCount(data: Data, format: AuditExportFormat) -> Int {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return 0 }
        switch format {
        case .jsonl:
            return text.split(whereSeparator: \.isNewline).filter { !$0.isEmpty }.count
        case .csv:
            let records = csvRecordCount(text)
            return max(0, records - 1)
        }
    }

    /// Count RFC 4180 records, including quoted fields that contain newlines.
    static func csvRecordCount(_ text: String) -> Int {
        var records = 0
        var inQuotes = false
        var hasContent = false
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if inQuotes {
                if char == "\"" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\"" {
                        index = next
                    } else {
                        inQuotes = false
                    }
                }
                hasContent = true
            } else {
                switch char {
                case "\"":
                    inQuotes = true
                    hasContent = true
                case "\n":
                    if hasContent { records += 1 }
                    hasContent = false
                case "\r":
                    break
                default:
                    hasContent = true
                }
            }
            index = text.index(after: index)
        }
        if hasContent { records += 1 }
        return records
    }

    static func scopeLabel(_ scope: AuditExportScope, query: AuditQuery) -> String {
        switch scope {
        case .server:
            return L("服务端已应用条件「\(AuditAppliedScope.summary(query))」，最多 \(limit) 条")
        case .localVisible, .localSample, .localSelected:
            return scope.label
        }
    }

    static func receiptNotice(_ receipt: AuditExportReceipt) -> String {
        let message = L("已导出 \(receipt.count) 条到 \(receipt.path)（\(receipt.format.title)，\(scopeLabel(receipt.scope, query: receipt.query))）。")
        return receipt.reachedLimit ? message + L("已达样本上限，可能有更早的匹配项。") : message
    }
}

/// Owns the only in-flight export. Every run has a token; a newer run, a
/// daemon switch or a query change invalidates the token, and a late reply that
/// no longer owns the token is discarded before anything touches the disk.
@MainActor @Observable
final class AuditExportController {
    var busy = false
    private(set) var notice: String?
    private(set) var lastFailure: AuditExportFailure?
    private(set) var lastReceipt: AuditExportReceipt?

    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var task: Task<Void, Never>?

    func clearNotice() {
        guard !busy else { return }
        notice = nil
        lastFailure = nil
    }

    func start(
        snapshot: AuditExportSnapshot,
        rows: [AuditEntry],
        rawByID: [String: AuditJSONValue],
        instanceToken: UUID,
        currentInstance: @escaping @MainActor () -> UUID,
        savePanel: @escaping @MainActor (String, AuditExportFormat) -> URL?,
        fetchServer: @escaping @MainActor (AuditQuery, AuditExportFormat) async throws -> Data,
        write: @escaping @MainActor (Data, URL) throws -> Void = { data, url in
            try data.write(to: url, options: .atomic)
        }
    ) {
        guard !busy else { return }
        lastFailure = nil
        lastReceipt = nil
        notice = nil
        let suggested = AuditExport.suggestedFilename(scope: snapshot.scope, format: snapshot.format)
        let runToken = UUID()
        token = runToken
        busy = true
        let url = savePanel(suggested, snapshot.format)
        // The modal save panel runs its own event loop. A filter or instance
        // change during it must still invalidate this frozen scope.
        guard token == runToken else { return }
        guard currentInstance() == instanceToken else {
            busy = false
            finish(.daemonChanged)
            return
        }
        guard let url else {
            busy = false
            finish(.cancelled)
            return
        }
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.token == runToken {
                    self.busy = false
                    self.task = nil
                }
            }
            let data: Data
            switch snapshot.scope {
            case .localVisible, .localSample, .localSelected:
                data = await Task.detached {
                    AuditExport.localData(rows: rows, rawByID: rawByID, format: snapshot.format)
                }.value
            case .server:
                do {
                    data = try await fetchServer(snapshot.query, snapshot.format)
                } catch {
                    guard !Task.isCancelled, self.token == runToken else { return }
                    let failure = currentInstance() != instanceToken
                        ? AuditExportFailure.daemonChanged
                        : AuditExportFailure.classify(error)
                    self.finish(failure)
                    return
                }
            }
            guard !Task.isCancelled, self.token == runToken else { return }
            guard currentInstance() == instanceToken else {
                self.finish(.daemonChanged)
                return
            }
            do {
                try write(data, url)
            } catch {
                guard !Task.isCancelled, self.token == runToken else { return }
                self.finish(.writeFailed(error.localizedDescription))
                return
            }
            guard !Task.isCancelled, self.token == runToken else { return }
            let count = snapshot.scope == .server ? AuditExport.recordCount(data: data, format: snapshot.format) : rows.count
            let reachedLimit = snapshot.scope == .server ? count >= AuditExport.limit : snapshot.reachedLimit
            let receipt = AuditExportReceipt(scope: snapshot.scope, format: snapshot.format,
                                             count: count, path: url.path, query: snapshot.query,
                                             reachedLimit: reachedLimit)
            self.lastReceipt = receipt
            self.lastFailure = nil
            self.notice = AuditExport.receiptNotice(receipt)
        }
    }

    private func finish(_ failure: AuditExportFailure) {
        lastReceipt = nil
        lastFailure = failure
        notice = failure.message
    }

    /// Invalidate whatever is in flight. The token changes first, so a reply
    /// that lands later can neither write a file nor overwrite this notice.
    func cancelPending(reason: AuditExportFailure) {
        // A daemon switch resets the audit query as well, so the query-change
        // cancellation can land first. The more specific daemon-change reason
        // must still replace that generic "filters changed" notice.
        let promote = lastFailure == .superseded && reason == .daemonChanged
        let wasBusy = busy
        token = UUID()
        task?.cancel()
        task = nil
        guard wasBusy || promote else { return }
        busy = false
        finish(reason)
    }
}
