import Foundation
import Testing
@testable import Agent2SSHNative

struct M074InspectorTests {
    @Test func selectedTaskUpdatesByIDAndExpiresWithoutSelectingAnotherTask() throws {
        let running = try task(id: "selected", status: "running", finished: false)
        let finished = try task(id: "selected", status: "succeeded", finished: true)
        let sameHost = try task(id: "other", status: "running", finished: false)
        var selection = InspectorTaskSelection()

        #expect(selection.rows == nil)
        selection.update([running, sameHost])
        #expect(selection.selected == nil)
        selection.select("selected")
        #expect(selection.selected == running)

        selection.update([sameHost, finished])
        #expect(selection.selected == finished)

        selection.update([sameHost])
        #expect(selection.selected == nil)
        #expect(selection.selectionExpired)
        selection.update([finished, sameHost])
        #expect(selection.selected == nil)
        selection.select("other")
        #expect(selection.selected == sameHost)
        #expect(!selection.selectionExpired)
    }

    @Test func onlyTasksInThisSnapshotCanBeSelected() throws {
        var selection = InspectorTaskSelection()
        let fixture = try task(id: "other", status: "queued", finished: false)
        selection.select("other")
        #expect(selection.selectedID == nil)

        selection.update([])
        #expect(selection.rows?.isEmpty == true)
        selection.update([fixture])
        selection.select("unknown")
        #expect(selection.selectedID == nil)

        selection.select("other")
        #expect(selection.selected == fixture)
        selection.select(nil)
        #expect(selection.selectedID == nil)
        #expect(!selection.selectionExpired)
    }

    @Test func inspectorKeepsApprovalStateAndReadsThroughSharedTaskScope() throws {
        let inspector = try repairSource("Views/WorkbenchInspector.swift")
        #expect(inspector.contains("inspectorTabVisible: showApprovals"))
        #expect(inspector.contains(".accessibilityHidden(!showApprovals)"))
        #expect(inspector.contains("workspace.reviewPendingCount.formatted()"))
        let workspace = try repairSource("Workspace.swift")
        #expect(workspace.contains("var reviewPendingCount: Int { approvals.count + privilegePendingCount }"))
        #expect(inspector.contains("workspace.sharedGet(SharedTaskList.self, \"/tasks\""))
        #expect(inspector.contains("revision: scope.revision"))
        #expect(inspector.contains("scope == SharedTaskServiceScope(workspace)"))
        #expect(inspector.contains("SharedTaskDetail(workspace: workspace, row: row, readOnly: true)"))
        #expect(!inspector.contains("workspace.sharedPost"))
        #expect(!inspector.contains("workspace.mcpTaskLocation"))
    }

    private func task(id: String, status: String, finished: Bool) throws -> SharedTask {
        try Daemon.decode(SharedTask.self, from: Data("""
            {"task_id":"\(id)","host":"fixture","source":"native","command":"printf fixture",
             "status":"\(status)","finished":\(finished),"dispatched":true,
             "outcome_unknown":false,"stdout_bytes":0,"stderr_bytes":0}
            """.utf8))
    }
}
