import Foundation
import Testing
@testable import Agent2SSHNative

private func task(_ id: String, request: String? = nil, batch: String? = nil,
                  host: String = "duplicate-host", source: String = "native",
                  status: String = "queued", dispatched: Bool = false, unknown: Bool = false) -> SharedTask {
    SharedTask(taskId: id, requestId: request, batchRequestId: batch, host: host, source: source,
               command: "private command marker", status: status, finished: false,
               dispatched: dispatched, outcomeUnknown: unknown, stdoutBytes: 0, stderrBytes: 0)
}

@Test func m07605FiltersStatusSeparatelyFromDispatch() {
    let rows = [
        task("approval", status: "waiting_approval"),
        task("active", status: "running", dispatched: true),
        task("stopping", status: "cancelling", dispatched: true),
        task("failure", status: "failed"),
        task("timed-out", status: "timed_out", dispatched: true),
        task("unknown", status: "unknown"),
        task("flagged", status: "failed", unknown: true),
        task("success", status: "succeeded", dispatched: true),
        task("rejected", status: "rejected"),
        task("cancelled", status: "cancelled"),
        task("queued")
    ]

    #expect(rows.filter(SharedTaskStatusFilter.waitingApproval.includes).map(\.id) == ["approval"])
    #expect(rows.filter(SharedTaskStatusFilter.running.includes).map(\.id) == ["active"])
    #expect(rows.filter(SharedTaskStatusFilter.failed.includes).map(\.id) == ["failure"])
    #expect(rows.filter(SharedTaskStatusFilter.unconfirmed.includes).map(\.id) == ["timed-out", "unknown", "flagged"])
    #expect(rows.filter(SharedTaskStatusFilter.cancelling.includes).map(\.id) == ["stopping"])
    #expect(rows.filter(SharedTaskStatusFilter.succeeded.includes).map(\.id) == ["success"])
    #expect(rows.filter(SharedTaskStatusFilter.rejected.includes).map(\.id) == ["rejected"])
    #expect(rows.filter(SharedTaskStatusFilter.cancelled.includes).map(\.id) == ["cancelled"])
    #expect(rows.filter(SharedTaskStatusFilter.queued.includes).map(\.id) == ["queued"])
    #expect(rows.filter(SharedTaskStatusFilter.all.includes).count == rows.count)
}

@Test func m07605SearchesOnlyTaskMetadataAndCombinesWithStatus() {
    let row = task("job-identifier", request: "request-identifier", batch: "batch-identifier",
                   host: "Build-Host", source: "MCP-Client", status: "waiting_approval")
    for query in ["job-IDENTIFIER", " request-identifier ", "batch-identifier", "build-host", "mcp-client"] {
        #expect(SharedTaskFilter(search: query, status: .waitingApproval).includes(row))
        #expect(!SharedTaskFilter(search: query, status: .running).includes(row))
    }
    #expect(!SharedTaskFilter(search: "private command marker").includes(row))
    #expect(!SharedTaskFilter(search: "  ").isActive)
}

@Test func m07605LocatesExactTaskDespiteDuplicateHostAndCrossedIDs() throws {
    let id = "aa9b1e4c-f95d-49cc-b373-cb8d237ff014"
    let wanted = task(id, status: "running")
    let sameHost = task("different-task", request: id, batch: id, status: "waiting_approval")
    let rows = [sameHost, wanted]

    #expect(McpTaskLocation.accepts(id))
    #expect(SharedTask.exactTask("duplicate-host", in: rows) == nil)
    #expect(SharedTask.exactTask(id, in: [sameHost]) == nil)
    #expect(SharedTask.exactTask(id, in: [wanted, task(id, host: "other-host")]) == nil)
    let located = try #require(SharedTask.exactTask(id, in: rows))
    #expect(located == wanted)

    var filters = SharedTaskFilter(search: "different-task", status: .waitingApproval)
    #expect(rows.filter(filters.includes) == [sameHost])
    filters.reveal(located)
    #expect(!filters.isActive)
    #expect(rows.filter(filters.includes).contains(wanted))
    filters.status = .running
    filters.reveal(located)
    #expect(filters.status == .running)
}

@Test func m07605RecoversSingleSubmissionByExactTypedReceipt() {
    let wanted = task("one", request: "receipt")
    let collisions = [
        task("receipt"),
        task("two", batch: "receipt"),
        task("three", request: "receipt", source: "mcp"),
        task("four", request: "receipt", host: "other-host")
    ]
    #expect(SharedTask.submissionReceipt("receipt", host: wanted.host, source: wanted.source,
                                        in: collisions + [wanted]) == wanted)
    #expect(SharedTask.submissionReceipt("receipt", host: wanted.host, source: wanted.source,
                                        in: [wanted, task("five", request: "receipt")]) == nil)
}

@Test func m07605TaskReferencesCarryTypedIDsAndService() throws {
    let row = task("task-1", request: "request-1", batch: "batch-1")
    let reference = AgentOperationReference.task(row, service: "east")
    let fields = try #require(JSONSerialization.jsonObject(with: Data(reference.copyText.utf8)) as? [String: String])
    #expect(fields == ["id": "task-1", "request_id": "request-1", "batch_request_id": "batch-1",
                       "host": row.host, "source": row.source, "service": "east",
                       "service_kind": "registered", "type": "task"])
    #expect(reference != .task(row, service: "west"))
    #expect(reference != .task(task(row.id, host: "another-host"), service: "east"))

    let local = AgentOperationReference.task(task("task-2"), service: nil)
    let localFields = try #require(JSONSerialization.jsonObject(with: Data(local.copyText.utf8)) as? [String: String])
    #expect(localFields["service_kind"] == "local")
    #expect(localFields["request_id"] == nil)
    #expect(localFields["batch_request_id"] == nil)
}

@Test func m07605ReadsOutputAndFinalResultWithTheirTaskIdentity() throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let body = """
        {
            "task_id": "task-1", "request_id": "request-1", "batch_request_id": null,
            "host": "build", "source": "mcp", "command": "test",
            "status": "unknown", "finished": true, "dispatched": true,
            "outcome_unknown": true, "stdout_bytes": 1, "stderr_bytes": 0,
            "stdout": {"offset": 0, "next_offset": 1, "retained_from": 0, "gap": false,
                       "has_more": false, "content_base64": "YQ=="},
            "stderr": {"offset": 0, "next_offset": 0, "retained_from": 0, "gap": false,
                       "has_more": false, "content_base64": ""},
            "result": null, "error": {"code": "remote_outcome_unknown", "message": "Unknown"}
        }
        """

    let page = try decoder.decode(SharedTaskDetailResponse<SharedTaskOutput>.self, from: Data(body.utf8))
    let result = try decoder.decode(SharedTaskDetailResponse<SharedTaskResult>.self, from: Data(body.utf8))
    #expect(page.task == result.task)
    #expect(page.task.id == "task-1")
    #expect(page.task.requestId == "request-1")
    #expect(page.task.requiresResultVerification)
    #expect(page.payload.stdout.nextOffset == page.task.stdoutBytes)
    #expect(result.payload.error?.code == "remote_outcome_unknown")
}
