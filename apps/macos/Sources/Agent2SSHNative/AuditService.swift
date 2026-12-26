import Foundation

/// Audit HTTP wiring. `getRaw` keeps the exact response bytes so the typed rows
/// and the original JSON objects come from the same reply, never two reads that
/// could disagree about a concurrent write.
enum AuditService {
    struct Rows {
        let entries: [AuditEntry]
        let raw: [String: AuditJSONValue]
    }

    static func fetchRows(daemon: Daemon, revision: UUID, query: AuditQuery) async throws -> Rows {
        let path = AuditExport.encodedPath("/audit", query: query.parameters)
        let data = try await daemon.getRaw(path, revision: revision, timeout: 60)
        let entries = try Daemon.decode([AuditEntry].self, from: data)
        return Rows(entries: entries, raw: decodeRawRows(data))
    }

    static func decodeRawRows(_ data: Data) -> [String: AuditJSONValue] {
        guard let values = try? JSONDecoder().decode([AuditJSONValue].self, from: data) else {
            return [:]
        }
        var map: [String: AuditJSONValue] = [:]
        for value in values {
            guard let id = value["id"]?.stringValue else { continue }
            map[id] = value
        }
        return map
    }

    static func export(daemon: Daemon, revision: UUID, query: AuditQuery,
                       format: AuditExportFormat) async throws -> Data {
        let path = AuditExport.exportPath(query, format: format)
        return try await daemon.getRaw(path, revision: revision, timeout: 60)
    }
}
