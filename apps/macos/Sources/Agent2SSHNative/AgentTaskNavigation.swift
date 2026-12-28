import Foundation

extension Workspace {
    /// An inspector action can locate a task only on the same presented
    /// workspace and daemon revision. Do not resolve by host or by command.
    @MainActor
    func stageInspectorTask(_ row: SharedTask, from scope: SharedTaskServiceScope) -> Bool {
        guard isPresentedService, supportsShared(SharedJobsSection.exec.capability),
              let revision = hostRevision, scope == SharedTaskServiceScope(self),
              McpTaskLocation.accepts(row.id) else { return false }
        sharedJobsSection = .exec
        mcpTaskLocation = McpTaskLocation(id: row.id, revision: revision)
        return true
    }
}
