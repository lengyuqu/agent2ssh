import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07606InspectorTests {
    @Test func locatesOnlyTheSelectedTaskIDInTheOriginalService() throws {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["exec.tasks"])
        let scope = SharedTaskServiceScope(workspace)
        let selected = try task("selected", request: "request-for-selected", status: "queued")
        let updated = try task("selected", request: "request-for-selected", status: "running")
        let sameHost = try task("other", request: "selected", status: "running")
        var selection = InspectorTaskSelection()
        selection.update([sameHost, selected], scope: scope)
        selection.select(selected.id)
        selection.update([sameHost, updated], scope: scope)

        var destinations: [SharedTask] = []
        let didNavigate = selection.navigate(selected, from: scope, currentScope: scope, canRead: true) { row, destination in
            #expect(destination == scope)
            destinations.append(row)
        }

        #expect(didNavigate)
        #expect(destinations == [updated])
        #expect(selection.selected == updated)
    }

    @Test func sameTaskAndHostInAnotherServiceCannotBeUsed() throws {
        let local = Workspace()
        let registered = Workspace()
        let owner = RemoteWorkflowStore(management: nil)
        local.seedForTest(capabilities: ["exec.tasks"])
        registered.seedForTest(capabilities: ["exec.tasks"])
        registered.seedRegisteredPresentationForTest(alias: "fixture-service", workflow: owner,
                                                     settingsAllowed: false, trustedTransport: false)
        let localScope = SharedTaskServiceScope(local)
        let remoteScope = SharedTaskServiceScope(registered)
        let row = try task("same-id")
        var selection = InspectorTaskSelection()
        selection.update([row], scope: localScope)
        selection.select(row.id)

        #expect(registered.isPresentedService)
        let mismatch = selection.navigate(row, from: localScope, currentScope: remoteScope, canRead: true) { _, _ in
            Issue.record("Invoked navigation for a different service")
        }
        #expect(!mismatch)

        let fromOtherSnapshot = selection.navigate(row, from: remoteScope, currentScope: remoteScope, canRead: true) { _, _ in
            Issue.record("Invoked navigation with a snapshot from another service")
        }
        #expect(!fromOtherSnapshot)

        selection.update([row], scope: remoteScope)
        #expect(selection.selected == nil)
        #expect(selection.selectionExpired)
        selection.select(row.id)
        let original = selection.navigate(row, from: remoteScope, currentScope: remoteScope, canRead: true) { result, scope in
            #expect(result.id == row.id)
            #expect(scope == remoteScope)
        }
        #expect(original)
    }

    @Test func changedRevisionOrUnavailableServiceCannotNavigate() throws {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["exec.tasks"])
        let scope = SharedTaskServiceScope(workspace)
        let row = try task("selected")
        var selection = InspectorTaskSelection()
        selection.update([row], scope: scope)
        selection.select(row.id)

        let unavailable = selection.navigate(row, from: scope, currentScope: scope, canRead: false) { _, _ in
            Issue.record("Invoked navigation while the service was unavailable")
        }
        #expect(!unavailable)

        workspace.seedForTest(capabilities: ["exec.tasks"])
        let newScope = SharedTaskServiceScope(workspace)
        #expect(newScope.instance == scope.instance)
        #expect(newScope.revision != scope.revision)
        let changed = selection.navigate(row, from: scope, currentScope: newScope, canRead: true) { _, _ in
            Issue.record("Invoked navigation from a previous revision")
        }
        #expect(!changed)
    }

    @Test func navigationRequiresALoadedFreshSnapshotAndAnExistingSelection() throws {
        let workspace = Workspace()
        workspace.seedForTest(capabilities: ["exec.tasks"])
        let scope = SharedTaskServiceScope(workspace)
        let row = try task("selected")
        let sameHost = try task("other")
        let reject: (SharedTask, SharedTaskServiceScope) -> Void = { _, _ in
            Issue.record("Invoked navigation without a current selection")
        }
        var selection = InspectorTaskSelection()

        #expect(!selection.navigate(row, from: scope, currentScope: scope, canRead: true, action: reject))

        selection.update([row, sameHost], scope: scope)
        selection.select(row.id)
        selection.invalidateSnapshot()
        #expect(selection.selected == row)
        #expect(!selection.navigate(row, from: scope, currentScope: scope, canRead: true, action: reject))

        selection.update([sameHost], scope: scope)
        #expect(selection.selectionExpired)
        #expect(!selection.navigate(row, from: scope, currentScope: scope, canRead: true, action: reject))
        selection.update([row, sameHost], scope: scope)
        #expect(!selection.navigate(row, from: scope, currentScope: scope, canRead: true, action: reject))
    }

    @Test func duplicateIDsAndChangedTaskIdentityInvalidateSelection() throws {
        let original = try task("selected")
        let differentHost = try task(original.id, host: "another-host")
        let differentSource = try task(original.id, source: "cli")
        let differentRequest = try task(original.id, request: "new-request")
        let differentBatch = try task(original.id, batch: "new-batch")
        for rows in [[original, original], [differentHost], [differentSource], [differentRequest], [differentBatch]] {
            var selection = InspectorTaskSelection()
            selection.update([original])
            selection.select(original.id)
            selection.update(rows)
            #expect(selection.selected == nil)
            #expect(selection.selectionExpired)
        }
    }

    @Test func pendingRowsComeFirstAndOrderWithinEachStatusGroupIsStable() throws {
        let finished = try task("finished", status: "succeeded", finished: true)
        let running = try task("running", status: "running")
        let queued = try task("queued", status: "queued")
        let awaitingApproval = try task("approval", status: "waiting_approval")
        let cancelling = try task("cancelling", status: "cancelling")
        let unconfirmed = try task("unconfirmed", status: "unknown", finished: true, unknown: true)
        let summary = InspectorTaskSummary([finished, running, queued, unconfirmed, awaitingApproval, cancelling])

        #expect(summary.pending == [queued, awaitingApproval])
        #expect(summary.active == [running, cancelling])
        #expect(summary.unconfirmed == [unconfirmed])
        #expect(summary.completed == [finished])
        #expect(summary.ordered == [queued, awaitingApproval, running, cancelling, unconfirmed, finished])
    }

    @Test func inspectorActionsUseReadOnlyDetailAndNavigationCallbacks() throws {
        let source = try repairSource("Views/WorkbenchInspector.swift")

        #expect(source.contains("navigate(row, action: locateJob)"))
        #expect(source.contains("workbench-inspector-task-audit"))
        #expect(source.contains("SharedTaskDetail(workspace: workspace, row: row, readOnly: true)"))
        #expect(!source.contains("workspace.sharedPost"))
        #expect(!source.contains("workspace.mcpTaskLocation"))
    }

    private func task(_ id: String, host: String = "shared-host", source: String = "native",
                      request: String = "original-request", batch: String = "original-batch",
                      status: String = "running", finished: Bool = false, unknown: Bool = false) throws -> SharedTask {
        try Daemon.decode(SharedTask.self, from: Data("""
            {"task_id":"\(id)","host":"\(host)","source":"\(source)","command":"printf fixture",
             "request_id":"\(request)","batch_request_id":"\(batch)",
             "status":"\(status)","finished":\(finished),"dispatched":true,
             "outcome_unknown":\(unknown),"stdout_bytes":0,"stderr_bytes":0}
            """.utf8))
    }
}
