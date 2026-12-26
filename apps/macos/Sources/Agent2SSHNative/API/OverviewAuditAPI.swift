import Foundation

enum OverviewAuditAPI {
    static func fetch(daemon: Daemon, revision: UUID, window: OverviewAuditWindow) async throws -> OverviewAuditSample {
        let rows = try await daemon.get([AuditEntry].self, "/audit", query: window.query, revision: revision)
        return OverviewAuditSample(rows: rows, window: window)
    }
}
