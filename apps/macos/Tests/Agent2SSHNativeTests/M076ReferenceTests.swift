import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M076ReferenceTests {
    private let task = SharedTask(taskId: UUID().uuidString + "." + UUID().uuidString,
        requestId: "request", batchRequestId: "batch", host: "same-host", source: "mcp",
        command: "echo NOT_IN_REFERENCE", status: "succeeded", finished: true, dispatched: true,
        outcomeUnknown: false, stdoutBytes: 42, stderrBytes: 0)

    @Test func referenceSeparatesNamespacesAndExcludesCommandAndOutput() throws {
        let remote = AgentOperationReference.task(task, service: "local")
        let local = AgentOperationReference.task(task, service: nil)
        #expect(remote.copyText != local.copyText)
        let fields = try JSONDecoder().decode([String: String].self, from: Data(remote.copyText.utf8))
        #expect(fields == ["service_kind": "registered", "service": "local", "id": task.id, "type": "task",
                           "request_id": "request", "batch_request_id": "batch", "host": "same-host", "source": "mcp"])
        #expect(!local.copyText.contains("NOT_IN_REFERENCE"))
    }

    @Test func batchReferenceKeepsHostBoundariesWithoutInventingOneTarget() throws {
        let run = AgentOperationReference(kind: .localRun, id: "run", service: nil,
                                          host: "", source: "native", hosts: ["host,a", "主机"])
        let value = try JSONSerialization.jsonObject(with: Data(run.copyText.utf8))
        let fields = try #require(value as? [String: Any])
        #expect(fields["host"] == nil)
        #expect(fields["hosts"] as? [String] == ["host,a", "主机"])
        #expect(fields["request_id"] == nil)
    }

    @Test func originalReferenceDoesNotTurnIntoAnAuditRecordOrSurviveAServiceChange() {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["exec.tasks"])
        let reference = AgentOperationReference.task(task, service: nil)
        let scope = SharedTaskServiceScope(workspace)
        let query = AuditPrefill(host: task.host, source: task.source, origin: reference, originScope: scope)
        #expect(query.isCurrent(in: workspace))
        #expect(query.origin?.kind == .task)
        #expect(!AuditPrefill(host: "other", source: task.source, origin: reference,
                              originScope: scope).isCurrent(in: workspace))
        workspace.seedForTest(capabilities: ["exec.tasks"])
        #expect(!query.isCurrent(in: workspace))
    }

    @Test func leavingTheAuditModuleKeepsOnlyTheCurrentServicesUnsubmittedSearch() {
        let binding = AuditRelatedQuery.ServiceBinding(service: nil, instance: UUID(), revision: UUID())
        let other = AuditRelatedQuery.ServiceBinding(service: nil, instance: UUID(), revision: binding.revision)
        var state = AuditRelatedQuery()
        var saved = AuditRelatedQuery.Snapshot()
        saved.draft.host = "unsubmitted"
        saved.identifier.text = "original-id"
        state.remember(saved, binding: binding)
        #expect(state.takeSavedView(binding: binding, applied: .init()) == saved)
        #expect(state.takeSavedView(binding: binding, applied: .init()) == nil)
        state.remember(saved, binding: binding)
        #expect(state.takeSavedView(binding: other, applied: .init()) == nil)
        state.remember(saved, binding: binding)
        #expect(state.takeSavedView(binding: binding, applied: saved.draft) == nil)
    }

    @Test func onlyAnExactLiveScopeCanStageNavigation() {
        let first = Workspace()
        let other = Workspace()
        for item in [first, other] { item.seedForTest(capabilities: ["exec.tasks"]) }
        let scope = SharedTaskServiceScope(first)
        #expect(!other.stageInspectorTask(task, from: scope))
        #expect(other.mcpTaskLocation == nil)
        #expect(first.stageInspectorTask(task, from: scope))
        #expect(first.mcpTaskLocation?.id == task.id)
        #expect(first.mcpTaskLocation?.revision == first.hostRevision)
        let initial = first.mcpTaskLocation
        #expect(first.stageInspectorTask(task, from: scope))
        #expect(initial != first.mcpTaskLocation)
        first.mcpTaskLocation = nil
        first.seedForTest(capabilities: ["exec.tasks"])
        #expect(!first.stageInspectorTask(task, from: scope))
        first.seedForTest(online: false, capabilities: ["exec.tasks"])
        #expect(!first.stageInspectorTask(task, from: SharedTaskServiceScope(first)))
        #expect(first.mcpTaskLocation == nil)
    }
}
