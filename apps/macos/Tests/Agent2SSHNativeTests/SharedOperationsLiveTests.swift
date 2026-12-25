import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_ROOT"] != nil,
                              "Run scripts/shared-core-live.py"))
@MainActor
struct SharedOperationsLiveTests {
    private var root: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_ROOT"]!)
    }

    private func online() async throws -> Workspace {
        try #require(root.path.hasPrefix("/private/tmp/a2s-sh-"))
        let workspace = Workspace()
        workspace.start()
        try await until("workspace online") {
            workspace.available && workspace.hosts.contains { $0.name == "poc" }
        }
        return workspace
    }

    private func until(_ label: String, timeout: Double = 60,
                       _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while try await !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "Timeout: " + label) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func capture<V: View>(_ view: V, name: String) async throws {
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_EVIDENCE"]))
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 720, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Agent2SSH Shared Core Fixture"
        let hosting = NSHostingView(rootView: view.frame(width: 720, height: 520).background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = frame
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .seconds(2))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: evidence.appending(path: name + ".png"))
        #expect(png.count > 5000)
    }

    @Test func retainedConnectionAndSessionUsage() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let revision = workspace.hostRevision
        workspace.retain("poc", connect: true)
        try await until("retained connection") {
            workspace.connections.contains { $0.host == "poc" && $0.healthy }
        }
        let result = try await workspace.executeSingle(ExecutionRequest(host: "poc", command: "printf retained"), timeout: 60)
        #expect(result.stdout == "retained")
        let connections = try await workspace.sharedGet([Connection].self, "/connections",
            capability: "connections.reconnect", revision: revision)
        let connection = try #require(connections.first { $0.host == "poc" })
        #expect((connection.reusedChannels ?? 0) > 0)
        #expect(connection.attempt?.phases.isEmpty == false)
        await workspace.refreshLocalEnvironments()
        struct Opened: Decodable, Sendable { let id: String }
        func open(_ reuse: String? = nil) async throws -> Opened {
            var body: [String: JSONValue] = ["host": .string("poc"), "source": .string("native")]
            if let reuse { body["reuse_session_id"] = .string(reuse) }
            return try await workspace.sharedPost(Opened.self, "/sessions",
                capability: "sessions.usage", revision: revision, body: JSONValue.object(body))
        }
        let opened = try await open()
        let another = try await open()
        let reused = try await open(opened.id)
        #expect(reused.id == opened.id)
        do {
            _ = try await open()
            Issue.record("Third session should be refused at the configured limit")
        } catch let error as DaemonError {
            #expect(error.status == 429)
        }
        let usage = try await workspace.sharedGet(SessionOccupancy.self, "/sessions/usage",
            capability: "sessions.usage", revision: revision)
        #expect(usage.sessions.count == 2)
        #expect(usage.counts.contains { $0.count == 2 && $0.limit == 2 })
        #expect(usage.sessions.contains { $0.id.uuidString.lowercased() == opened.id.lowercased() && $0.source == "native" })
        try await capture(SessionOccupancyView(workspace: workspace), name: "session-usage")
        try await capture(ConnectionDiagnosticsView(workspace: workspace), name: "connection-diagnostics")
        workspace.sessions.load()
        try await until("session listed") { workspace.sessions.persistent.contains { $0.id == opened.id } }
        let staleClose = await workspace.sessions.close(persistent: opened.id, expectedRevision: UUID())
        if case .failure(let failure) = staleClose { #expect(failure == .instanceChanged) }
        else { Issue.record("Close with stale revision should fail") }
        let closed = await workspace.sessions.close(persistent: opened.id)
        if case .failure(let failure) = closed { Issue.record("Close failed: \(failure)") }
        let remaining = try await workspace.sharedGet(SessionOccupancy.self, "/sessions/usage",
            capability: "sessions.usage", revision: revision)
        #expect(remaining.sessions.map { $0.id.uuidString.lowercased() } == [another.id.lowercased()])
        _ = await workspace.sessions.close(persistent: another.id)
        workspace.reconnectRetained("poc")
        try await until("reconnect completed") {
            workspace.connections.contains { $0.host == "poc" && $0.healthy && $0.attempt?.finished == true }
        }
    }

    @Test func backgroundTasksAndGroupedBatch() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let revision = workspace.hostRevision
        var request = ExecutionRequest(host: "poc", command: "printf '中文'; sleep 1; printf end; printf err >&2")
        request.requestId = UUID().uuidString
        let row = try await workspace.sharedPost(SharedTask.self, "/tasks",
            capability: "exec.tasks", revision: revision, body: request)
        let route = "/tasks/" + DaemonSettings.pathSegment(row.id)
        try await until("task finished") {
            try await workspace.sharedGet(SharedTask.self, route, capability: "exec.tasks", revision: revision).finished
        }
        let output = try await workspace.sharedPost(SharedTaskOutput.self, route + "/output",
            capability: "exec.tasks", revision: revision,
            body: SharedTaskOutputQuery(stdoutOffset: 0, stderrOffset: 0))
        var stdout = SharedOutputBuffer()
        var stderr = SharedOutputBuffer()
        try stdout.append(output.stdout)
        try stderr.append(output.stderr)
        #expect(stdout.text == "中文end")
        #expect(stderr.text == "err")
        let result = try await workspace.sharedGet(SharedTaskResult.self, route + "/result",
            capability: "exec.tasks", revision: revision)
        #expect(result.result?.exitCode == 0)
        let duplicate = try await workspace.sharedPost(SharedTask.self, "/tasks",
            capability: "exec.tasks", revision: revision, body: request)
        #expect(row.id == duplicate.id)
        do {
            _ = try await workspace.executeSingle(ExecutionRequest(host: "poc", command: "printf partial; sleep 4", timeoutSecs: 1), timeout: 30)
            Issue.record("Expected remote command deadline")
        } catch let error as DaemonError {
            #expect(error.executionFailure?.stdout == "partial")
            #expect(error.executionFailure?.outputComplete == false)
        }
        let timedBatch = try await workspace.executeBatch(ExecMultiRequest(hosts: ["poc", "poc-b"],
            command: "printf partial; sleep 4", timeoutSecs: 1), timeout: 30)
        #expect(timedBatch.results.count == 2)
        #expect(timedBatch.results.allSatisfy { $0.errorDetails?.stdout == "partial" && $0.errorDetails?.outputComplete == false })
        let batch = try await workspace.executeBatch(ExecMultiRequest(hosts: ["poc", "poc-b"], command: "printf group"), timeout: 60)
        #expect(batch.results.count == 2)
        #expect(batch.results.allSatisfy { $0.result?.stdout == "group" })
        var multi = ExecMultiRequest(hosts: ["poc", "poc-b"], command: "printf background")
        multi.requestId = UUID().uuidString
        let tasks = try await workspace.sharedPost(SharedMultiTaskResult.self, "/tasks/multi",
            capability: "exec.multi_tasks", revision: revision, body: multi)
        #expect(tasks.results.compactMap(\.task).count == 2)
        if workspace.supportsShared("exec.tasks.batch_lookup") {
            let id = try #require(multi.requestId)
            let path = "/tasks/batches/" + DaemonSettings.pathSegment(id)
            let report = try await workspace.sharedGet(SharedBatchLookup.self, path,
                capability: "exec.tasks.batch_lookup", revision: revision,
                query: [URLQueryItem(name: "source", value: "native")])
            #expect(report.requestId == id && report.results.count == 2)
            #expect(report.results.allSatisfy { $0.task?.batchRequestId == id })
            let routes = try ["poc", "poc-b"].map { try #require(workspace.sharedHostRoute($0)) }
            let submission = TaskSubmission.batch(multi, try #require(UUID(uuidString: id)), try #require(revision), routes)
            try await capture(SharedTasksView(workspace: workspace, submission: submission), name: "background-batch-lookup")
        }
        let stop = try await workspace.sharedPost(SharedTask.self, "/tasks",
            capability: "exec.tasks", revision: revision,
            body: ExecutionRequest(host: "poc", command: "sleep 30"))
        let stopRoute = "/tasks/" + DaemonSettings.pathSegment(stop.id)
        _ = try await workspace.sharedPost(SharedTask.self, stopRoute + "/stop", capability: "exec.tasks", revision: revision)
        try await until("stopped task") {
            try await workspace.sharedGet(SharedTask.self, stopRoute, capability: "exec.tasks", revision: revision).finished
        }
        try await capture(SharedTasksView(workspace: workspace), name: "background-tasks")
    }

    @Test func managedTransferAndBatchFileOperations() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let revision = workspace.hostRevision
        let source = root.appending(path: "source.bin")
        let target = root.appending(path: "remote.bin")
        let recovered = root.appending(path: "download.bin")
        let bytes = Data((0..<256).map(UInt8.init)).repeated(65536)
        try bytes.write(to: source)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        func transfer(_ operation: String, localPath: String, remote: String) async throws -> ManagedTransfer {
            let id = UUID()
            let request = ManagedTransferRequest(host: "poc", operation: operation, path: remote, localPath: localPath,
                transferId: id, replace: false)
            let row = try await workspace.sharedPost(ManagedTransfer.self, "/transfers",
                capability: "sftp.managed_transfers", revision: revision, body: request)
            let route = "/transfers/" + row.id.uuidString
            try await until("transfer started") {
                let progress = try await workspace.sharedGet(ManagedTransfer.self, route,
                    capability: "sftp.managed_transfers", revision: revision)
                return progress.bytes > 65536 && progress.status == "running"
            }
            _ = try await workspace.sharedPost(ManagedTransfer.self, route + "/pause",
                capability: "sftp.managed_transfers", revision: revision)
            try await until("transfer paused") {
                try await workspace.sharedGet(ManagedTransfer.self, route,
                    capability: "sftp.managed_transfers", revision: revision).status == "paused"
            }
            _ = try await workspace.sharedPost(ManagedTransfer.self, route + "/resume",
                capability: "sftp.managed_transfers", revision: revision)
            try await until("resumed transfer is progressing") {
                let resumed = try await workspace.sharedGet(ManagedTransfer.self, route,
                    capability: "sftp.managed_transfers", revision: revision)
                return resumed.status == "running" && resumed.bytes > resumed.resumedFrom + 65536
            }
            // Sever the actual SSH TCP connection after confirming a partial.
            let marker = root.appending(path: "disconnect")
            try Data().write(to: marker)
            try await until("relay cut") { !FileManager.default.fileExists(atPath: marker.path) }
            try await until("transfer interrupted") {
                let failed = try await workspace.sharedGet(ManagedTransfer.self, route,
                    capability: "sftp.managed_transfers", revision: revision)
                if failed.status == "unknown" { throw DaemonError(message: "Ambiguous publication: " + (failed.error ?? "")) }
                return failed.status == "failed"
            }
            _ = try await workspace.sharedPost(ManagedTransfer.self, route + "/resume",
                capability: "sftp.managed_transfers", revision: revision)
            var finished: ManagedTransfer?
            try await until("transfer finished") {
                let row = try await workspace.sharedGet(ManagedTransfer.self, route,
                    capability: "sftp.managed_transfers", revision: revision)
                if row.status == "succeeded" { finished = row; return true }
                if row.status == "failed" || row.status == "unknown" { throw DaemonError(message: row.error ?? row.status) }
                return false
            }
            let result = try #require(finished)
            #expect(result.resumedFrom > 0)
            #expect(result.sha256 == digest)
            return result
        }
        _ = try await transfer("upload", localPath: source.path, remote: target.path)
        _ = try await transfer("download", localPath: recovered.path, remote: target.path)
        #expect(try Data(contentsOf: recovered) == bytes)
        try await capture(ManagedTransfersView(workspace: workspace), name: "managed-transfers")
        let batchId = UUID()
        let report = try await workspace.sharedPost(SFTPBatchReport.self, "/sftp/batch",
            capability: "sftp.batch", revision: revision, body: SFTPBatchRequest(batchId: batchId, items: [
                .init(host: "poc", operation: "stat", path: target.path),
                .init(host: "poc", operation: "stat", path: root.appending(path: "absent").path),
                .init(host: "poc", operation: "file", path: target.path, action: "checksum"),
            ]))
        #expect(report.finished)
        #expect(report.results.map(\.ok) == [true, false, true])
        let queried = try await workspace.sharedGet(SFTPBatchReport.self, "/sftp/batch/" + batchId.uuidString,
            capability: "sftp.batch", revision: revision)
        #expect(queried.results.map(\.ok) == [true, false, true])

        let approvalFile = root.appending(path: "batch-approval.txt")
        try Data("fixture".utf8).write(to: approvalFile)
        let route = try #require(workspace.sharedHostRoute("poc"))
        let selection = BatchFileSelection(route: route, revision: try #require(revision),
            directory: root.path, entries: [FileEntry(name: approvalFile.lastPathComponent,
                kind: .regular, size: 7, modifiedUnix: nil)])
        _ = NSApplication.shared
        let model = workspace.sharedFiles.openBatch(workspace: workspace, selection: selection) {}
        let window = try #require(NSApplication.shared.windows.first { $0.title == L("远程文件批处理") })
        #expect(window.sheetParent == nil)
        model.action = "delete"
        let pending = Task { await model.start() }
        try await until("batch approval") {
            workspace.approvals.contains { $0.command.contains(approvalFile.lastPathComponent) }
        }
        #expect(model.busy)
        #expect(window.delegate?.windowShouldClose?(window) == false)
        let approval = try #require(workspace.approvals.first { $0.command.contains(approvalFile.lastPathComponent) })
        workspace.respond(to: approval.id, approve: true)
        await pending.value
        #expect(model.report?.results.first?.ok == true)
        #expect(!FileManager.default.fileExists(atPath: approvalFile.path))
        window.performClose(nil)
    }

    @Test func forwardControlAndIncrementalMigration() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let revision = workspace.hostRevision
        let port = try #require(Int(ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_SSH_PORT"] ?? ""))
        let rule = ForwardRule(id: UUID(), host: "poc", direction: .local, bindPort: 0, targetHost: "127.0.0.1",
            targetPort: port, name: "shared-forward", groupId: nil, via: nil)
        _ = try await workspace.sharedPost(JSONValue.self, "/forwards/control", capability: "forwards.control",
            revision: revision, body: ForwardControlRequest(action: "save", ids: nil, rule: rule, autoStart: true))
        let changedRule = ForwardRule(id: rule.id, host: rule.host, direction: rule.direction, bindPort: rule.bindPort,
            targetHost: rule.targetHost, targetPort: rule.targetPort == 65535 ? 65534 : rule.targetPort + 1,
            name: rule.name, groupId: rule.groupId, via: rule.via)
        do {
            _ = try await workspace.sharedPost(ForwardSaveResult.self, "/forwards/control",
                capability: "forwards.control.save_current", revision: revision,
                body: ForwardControlRequest(action: "save_current", ids: nil, rule: changedRule, autoStart: true))
            Issue.record("Stale current-rule save should be refused")
        } catch let error as DaemonError {
            #expect(error.status == 400)
            #expect(error.message.contains("definition changed"))
        }
        let unchanged = try await workspace.sharedGet([ForwardRule].self, "/forwards",
            capability: "forwards.control", revision: revision)
        #expect(unchanged.contains(rule))
        let saved = try await workspace.sharedPost(ForwardSaveResult.self, "/forwards/control",
            capability: "forwards.control.save_current", revision: revision,
            body: ForwardControlRequest(action: "save_current", ids: nil, rule: rule, autoStart: true))
        #expect(saved.rule == rule && saved.autoStart)
        for action in ["start", "probe", "restart", "stop", "remove"] {
            let report = try await workspace.sharedPost(ForwardControlReport.self, "/forwards/control",
                capability: "forwards.control", revision: revision, body: ForwardControlRequest(action: action, ids: [rule.id]))
            #expect(report.results.first?.result?.ok == true, "\(action): \(report.results.first?.error?.text ?? "")")
            if action == "probe" { #expect(report.results.first?.result?.targetProbe?.reachable == true) }
        }
        let path = root.appending(path: "migration.json")
        let backup: [String: Any] = [
            "hosts": [
                ["id": "mig-a", "label": "migration-a", "hostname": "127.0.0.1", "port": 22, "username": "fixture"],
                ["id": "mig-b", "label": "migration-b", "hostname": "127.0.0.1", "port": 23, "username": "fixture"],
            ],
            "keys": [], "snippets": [], "customGroups": [], "portForwardingRules": [],
        ]
        try JSONSerialization.data(withJSONObject: backup).write(to: path)
        var request = NetcattyImportRequest(path: path.path, dryRun: true, service: nil, skipCredentials: true, incremental: true)
        let preview = try await workspace.importNetcatty(request, revision: revision)
        #expect(preview.hostsDispositions?.count == 2)
        #expect(!workspace.hosts.contains { $0.name == "migration-a" })
        request.selectedIndices = [0]
        let selected = try await workspace.importNetcatty(request, revision: revision)
        request.expectedPlan = selected.planToken
        try #require(request.expectedPlan != nil)
        request.dryRun = false
        let result = try await workspace.importNetcatty(request, revision: revision)
        #expect(result.hostsImported == ["migration-a"])
        #expect(result.hostsDispositions?.first(where: { $0.recordIndex == 1 })?.disposition == "not_selected")
        #expect(!workspace.hosts.contains { $0.name == "migration-b" })
        do {
            _ = try await workspace.importNetcatty(request, revision: revision)
            Issue.record("Target changed; old migration token should be refused")
        } catch let error as DaemonError {
            #expect(error.status == 409)
        }
        let original = try #require(workspace.hosts.first { $0.name == "migration-a" })
        let frozenRoute = try #require(workspace.sharedHostRoute(original.name))
        var edited = original
        edited.port = 2201
        try await workspace.writeHost(HostWrite(original: original, profile: edited, password: nil, passphrase: nil), revision: revision)
        do {
            try await workspace.verifySharedHostRoutes([frozenRoute], revision: revision)
            Issue.record("Edited routing profile should invalidate a confirmed operation")
        } catch let error as DaemonError {
            #expect(error.kind == .diagnostic)
        }
        var changed = backup
        var records = try #require(backup["hosts"] as? [[String: Any]])
        records[0]["port"] = 2202
        changed["hosts"] = records
        try JSONSerialization.data(withJSONObject: changed).write(to: path)
        var conflict = NetcattyImportRequest(path: path.path, dryRun: true, service: nil, skipCredentials: true, incremental: true)
        let conflictPreview = try await workspace.importNetcatty(conflict, revision: revision)
        #expect(conflictPreview.hostsDispositions?.first?.disposition == "conflict")
        conflict.selectedIndices = [0]
        conflict.copyConflicts = [0]
        let copyPreview = try await workspace.importNetcatty(conflict, revision: revision)
        #expect(copyPreview.hostsDispositions?.first?.disposition == "imported")
        conflict.expectedPlan = copyPreview.planToken
        conflict.dryRun = false
        let copied = try await workspace.importNetcatty(conflict, revision: revision)
        #expect(copied.hostsImported.count == 1)
        #expect(workspace.hosts.first { $0.name == "migration-a" }?.port == 2201)
    }

    @Test func snippetParametersAndRuntimePlaybook() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let revision = workspace.hostRevision
        // The editor's normal save path also preserves the new parameter
        // fields. Do not cancel or double-submit a write when the list refreshes.
        try await until("snippet store bound") { workspace.snippets.bindingRevision == revision }
        let storedRequest = SnippetRequest(name: "review-param", command: "printf {{word}}",
            description: nil, favorite: true,
            params: [SnippetParameter(name: "word", description: "fixture", default: "", required: true)])
        let savedSnippetResult: Result<Void, any Error> = await withCheckedContinuation { continuation in
            workspace.snippets.save(storedRequest, expectedRevision: revision) { continuation.resume(returning: $0) }
            #expect(workspace.snippets.mutating)
            workspace.snippets.save(SnippetRequest(name: "review-duplicate", command: "echo wrong", description: nil),
                                    expectedRevision: revision) { duplicate in
                if case .success = duplicate { Issue.record("Concurrent snippet write should have been refused") }
            }
            workspace.snippets.reload()
        }
        try savedSnippetResult.get()
        try await until("snippet save and deferred reload complete") {
            !workspace.snippets.mutating && !workspace.snippets.loading &&
            workspace.snippets.snippets.contains { $0.name == "review-param" }
        }
        let saved = try #require(workspace.snippets.snippets.first { $0.name == "review-param" })
        #expect(saved.favorite == true && saved.params?.first?.default == "")
        #expect(!workspace.snippets.snippets.contains { $0.name == "review-duplicate" })
        workspace.snippets.delete(saved.name, expectedRevision: UUID()) { deleted in
            if case .success = deleted { Issue.record("Old snippet instance should not mutate the current store") }
        }
        #expect(workspace.snippets.snippets.contains { $0.name == "review-param" })

        let snippet = Snippet(name: "shared-snippet", command: "printf {{word}}", description: nil,
            favorite: true, params: [SnippetParameter(name: "word", description: nil, default: "hello", required: true)])
        _ = try await workspace.sharedPost(JSONValue.self, "/snippets", capability: "snippets.params",
            revision: revision, body: snippet)
        let preview = try await workspace.sharedPost(SnippetResolution.self, "/snippets/run",
            capability: "snippets.params", revision: revision,
            body: SnippetRunRequest(name: snippet.name, hosts: ["poc"], params: ["word": "hello"], preview: true, expectedSnippet: snippet))
        #expect(preview.command == "printf hello")
        let run = try await workspace.sharedPost(SnippetRunResult.self, "/snippets/run",
            capability: "snippets.params", revision: revision,
            body: SnippetRunRequest(name: snippet.name, hosts: ["poc"], params: ["word": "hello"], preview: false, expectedSnippet: preview.snippet))
        #expect(run.result.results.first?.result?.stdout == "hello")
        let document = PlaybookDocument(raw: .object([
            "name": .string("shared-runtime"), "description": .string(""), "steps": .array([]),
            "advanced_steps": .array([
                .object(["command": .string("printf hello"), "capture_stdout_as": .string("word")]),
                .object(["command": .string("printf %s {{word}}")]),
            ]),
        ]))
        _ = try await workspace.savePlaybook(document)
        let stored = try #require(try await workspace.listPlaybooks().first { $0.name == document.name })
        let dry = try await workspace.dryRun(playbook: stored.name, params: [:], expected: stored)
        #expect(dry.steps.last?.runtimeVariables == ["word"])
        #expect(dry.steps.last?.unresolvedPlaceholders.isEmpty == true)
        let result = try await workspace.runPlaybook(PlaybookRunRequest(playbook: stored.name, host: "poc",
            expectedPlaybook: stored.raw), stepCount: 2)
        #expect(result.success)
        #expect(result.stepsCompleted.last?.result?.stdout == "hello")
    }
}

private extension Data {
    func repeated(_ count: Int) -> Data {
        var result = Data(capacity: self.count * count)
        for _ in 0..<count { result.append(self) }
        return result
    }
}
