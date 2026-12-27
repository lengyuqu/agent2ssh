import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M10_05_PHASE"] != nil,
                "Run scripts/m10-05-live.py with a candidate app"))
@MainActor
struct M10DirectoryQueueLiveTests {
    private struct Manifest: Codable {
        let managed: UUID
        let terminal: UUID
        let managedIDs: [UUID]
        let terminalIDs: [UUID]
        let instance: String
    }

    @Test func betweenClientProcessesAndRealDaemonInstances() async throws {
        let env = ProcessInfo.processInfo.environment
        let phase = try #require(env["AGENT2SSH_M10_05_PHASE"])
        let root = URL(fileURLWithPath: try #require(env["AGENT2SSH_M10_05_ROOT"]))
        try #require(root.deletingLastPathComponent().resolvingSymlinksInPath().path == URL(fileURLWithPath: "/private/tmp", isDirectory: true).resolvingSymlinksInPath().path &&
                     root.lastPathComponent.hasPrefix("a2s-m10-05-"))
        let settings = try DaemonSettings()
        try #require(settings.directory.resolvingSymlinksInPath().path == root.appending(path: "profile").resolvingSymlinksInPath().path)
        let daemon = Daemon(settings: settings)
        let workspace = Workspace(daemon: daemon)
        workspace.configureWorkRecovery(profile: settings.directory)
        workspace.start()
        defer { workspace.stop() }
        try await wait("daemon and host") {
            workspace.available && workspace.sharedHostRoute("poc") != nil &&
                workspace.supportsShared("sftp.managed_transfers")
        }

        let manifestPath = root.appending(path: "queues.json")
        if phase == "seed" {
            let manifest = try await seed(workspace, daemon: daemon, root: root)
            try JSONEncoder().encode(manifest).write(to: manifestPath, options: .atomic)
        } else {
            try #require(phase == "resume")
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestPath))
            try await resume(manifest, workspace: workspace, root: root)
        }
    }

    private func seed(_ workspace: Workspace, daemon: Daemon, root: URL) async throws -> Manifest {
        let names = ["complete", "uncertain", "waiting"]
        let source = root.appending(path: "source")
        let managedTarget = root.appending(path: "managed")
        let terminalTarget = root.appending(path: "terminal")
        for folder in [source, managedTarget, terminalTarget] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        for name in names { try Data(name.utf8).write(to: source.appending(path: name)) }
        let revision = try #require(workspace.hostRevision)
        let route = try #require(workspace.sharedHostRoute("poc"))
        let instance = try #require(workspace.directoryQueueInstance)
        let selected = try LocalFiles.list(source.path).entries
        let draft = try await ManagedFilePlanner.build(workspace: workspace,
            source: ManagedFileBatchSource(endpoint: .local, directory: source.path,
                entries: selected, revision: revision), destination: .remote(route), destinationPath: managedTarget.path)
        let preview = try await ManagedFilePlanner.confirm(workspace: workspace, plan: draft, choices: [:])
        let files = try names.map { name in try #require(preview.files.first(where: { $0.relativePath == name })) }
        let plan = ManagedFileBatchPlan(source: preview.source, sourceDirectory: preview.sourceDirectory,
            destination: preview.destination, destinationDirectory: preview.destinationDirectory,
            revision: revision, directories: [], files: files)
        let store = workspace.directoryQueueRecovery
        var managed = try #require(try store.start(id: plan.id,
            plan: .managed(SavedManagedDirectory(plan, concurrency: 1)), serviceInstance: instance))
        managed[0] = .sent
        try store.save(managed)
        let accepted = try await workspace.sharedPost(ManagedTransfer.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision, body: files[0].request)
        try #require(ManagedFileBatchRun.matches(accepted, unit: files[0]))
        try await wait("managed transfer success") {
            let receipt = try? await workspace.sharedGet(ManagedTransfer.self,
                "/transfers/\(files[0].id.uuidString)", capability: "sftp.managed_transfers", revision: revision)
            return receipt?.status == "succeeded"
        }
        // Leave the first receipt pending in the native journal. The second
        // send marker models interruption at the send boundary without a receipt.
        managed[1] = .sent
        managed.paused = true
        try store.save(managed)

        let session = try await terminal(workspace)
        let terminalID = try #require(session.files.sessionID)
        let fingerprint = try #require(session.fingerprintSha256)
        let api = TerminalFileAPI(daemon: daemon, revision: revision, terminal: terminalID,
            capabilities: ["sftp.terminal.resume", "sftp.terminal.directory_copy"])
        let steps = try names.map { name in
            let local = source.appending(path: name)
            return DirectoryTransferStep(kind: .file, relativePath: name, source: local.path,
                destination: terminalTarget.appending(path: name).path,
                version: FileVersionHint(try LocalFiles.entry(local)), overwriteSHA256: nil)
        }
        let terminalRun = UUID()
        var terminal = try #require(try store.start(id: terminalRun, plan: .terminal(
            SavedTerminalDirectory(host: "poc", routeDigest: FileDraftRecord.routeSHA256(route),
                hostKey: fingerprint, name: "fixture directory", direction: .local,
                destination: terminalTarget.path, steps: steps, skipped: 0)), serviceInstance: instance))
        terminal[0] = .sent
        try store.save(terminal)
        let result = try await api.run(FileRequest(operation: .upload, path: steps[0].destination,
            localPath: steps[0].source, transferId: steps[0].id, replace: false, resume: true,
            directoryCopy: DirectoryCopyCondition(source: steps[0].version, overwriteHash: nil)))
        try #require(result.ok)
        terminal[0] = .succeeded
        terminal[1] = .sent
        try store.save(terminal)
        #expect(workspace.directoryQueueRecovery.saved.isEmpty)
        return Manifest(managed: plan.id, terminal: terminalRun, managedIDs: files.map(\.id),
                        terminalIDs: steps.map(\.id), instance: instance)
    }

    private func resume(_ manifest: Manifest, workspace: Workspace, root: URL) async throws {
        let store = workspace.directoryQueueRecovery
        let recovery = workspace.managedFileBatches.recovery
        #expect(workspace.directoryQueueInstance != manifest.instance)
        #expect(Set(store.saved.map(\.id)) == [manifest.managed, manifest.terminal])
        #expect(workspace.terminal == nil)
        #expect(!exists(root, "managed/waiting") && !exists(root, "terminal/waiting"))

        await recovery.inspect(manifest.managed, workspace: workspace)
        let checked = try #require(recovery.checks[manifest.managed], "\(recovery.errors)")
        #expect(checked.plan.files.map(\.id) == manifest.managedIDs)
        #expect(checked.progress[0] == .succeeded)
        #expect(checked.progress[1] == .unknown)
        #expect(!exists(root, "managed/waiting"))
        await recovery.inspect(manifest.managed, workspace: workspace, continuing: true)
        let run = try #require(workspace.managedFileBatches.runs.first, "\(recovery.errors)")
        try await wait("remaining managed transfer") { !run.running }
        #expect(run.rows.map(\.state) == [.succeeded, .unknown, .succeeded], "\(run.rows)")
        let revision = try #require(workspace.hostRevision)
        let receipts = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision)
        #expect(receipts.transfers.contains { $0.id == manifest.managedIDs[2] && $0.status == "succeeded" })
        #expect(!receipts.transfers.contains { $0.id == manifest.managedIDs[1] })

        let session = try await terminal(workspace)
        let files = session.files
        await files.inspectDirectoryQueue(manifest.terminal)
        #expect(files.directoryQueueChecked.contains(manifest.terminal), "\(files.directoryQueueErrors)")
        #expect(!exists(root, "terminal/waiting"))
        await files.inspectDirectoryQueue(manifest.terminal, continuing: true)
        await files.waitForWorkForTest()
        #expect(files.task?.files.map(\.id) == manifest.terminalIDs)
        #expect(files.task?.files.map(\.state) == [.done, .unconfirmed, .done], "\(files.status ?? "")")
        #expect(exists(root, "managed/waiting") && exists(root, "terminal/waiting"))
        #expect(!exists(root, "managed/uncertain") && !exists(root, "terminal/uncertain"))
    }

    private func terminal(_ workspace: Workspace) async throws -> TerminalSession {
        workspace.openTerminal(for: "poc")
        try await wait("terminal attachment") { workspace.terminal?.files.connected == true }
        return try #require(workspace.terminal)
    }

    private func exists(_ root: URL, _ path: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appending(path: path).path)
    }

    private func wait(_ label: String, _ predicate: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try await !predicate() {
            if .now > deadline { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
