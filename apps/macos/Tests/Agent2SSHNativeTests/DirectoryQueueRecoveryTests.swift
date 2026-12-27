import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct DirectoryQueueRecoveryTests {
    @Test func encryptedJournalRestoresResolvedPathsAndTransferIDsWithinTheOriginalService() throws {
        let profile = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let route = try #require(SharedHostRoute(alias: "fixture",
            hosts: [Host(name: "fixture", host: "127.0.0.1")], proxies: []))
        let id = UUID()
        let request = ManagedTransferRequest(host: "fixture", operation: "upload", path: "/target/kept (1).txt",
            localPath: "/source/kept.txt", transferId: id, replace: false,
            expectedRoutes: [RemoteEditorRoutePayload(route: route)],
            directoryCopy: DirectoryCopyCondition(source: FileVersionHint(
                FileEntry(name: "kept.txt", kind: .regular, size: 7, modifiedUnix: 14)), overwriteHash: nil))
        let plan = ManagedFileBatchPlan(source: .local, sourceDirectory: "/source",
            destination: .remote(route), destinationDirectory: "/target", revision: UUID(),
            directories: ["/target/empty"], files: [ManagedFileUnit(request: request, relativePath: "kept.txt", size: 7)])
        let store = DirectoryQueueRecovery()
        store.configure(profile: profile, remoteKey: "alpha")
        var checkpoint = try #require(try store.start(id: plan.id,
            plan: .managed(SavedManagedDirectory(plan, concurrency: 2)), serviceInstance: "original"))
        let initial = try #require(store.profile).appending(path: "native-file-transfer-recovery")
        let key = try Data(contentsOf: initial.appending(path: "key-v1"))
        #expect(key.count == 32)
        let envelope = try Data(contentsOf: initial.appending(path: plan.id.uuidString + ".queue-plan-v1"))
        #expect(envelope.range(of: Data(request.path.utf8)) == nil)
        #expect(envelope.range(of: Data(id.uuidString.utf8)) == nil)
        checkpoint[0] = .sent
        checkpoint.directoriesCompleted = 1
        checkpoint.paused = true
        try store.save(checkpoint)
        #expect(store.saved.isEmpty)

        let other = DirectoryQueueRecovery()
        other.configure(profile: profile, remoteKey: "beta")
        #expect(other.saved.isEmpty)
        let reopened = DirectoryQueueRecovery()
        reopened.configure(profile: profile, remoteKey: "alpha")
        let saved = try #require(reopened.saved.first)
        #expect(saved.id == plan.id)
        #expect(saved.progress[0] == .sent)
        #expect(saved.progress.paused)
        #expect(saved.progress.completed == 1)
        #expect(saved.progress.serviceInstance == "original")
        let workspace = Workspace()
        workspace.seedForTest(hosts: route.profiles)
        let revision = try #require(workspace.hostRevision)
        guard case let .managed(managed) = saved.record.plan else { Issue.record("Wrong recovery kind"); return }
        let restored = try managed.resolve(id: saved.id, workspace: workspace, revision: revision)
        #expect(restored.id == plan.id)
        #expect(restored.revision != plan.revision)
        #expect(restored.files.first?.request == request)

        workspace.seedForTest(hosts: [Host(name: "fixture", host: "127.0.0.2")])
        #expect(throws: DirectoryQueueIssue.self) {
            try managed.resolve(id: saved.id, workspace: workspace, revision: revision)
        }
        try reopened.discard(saved.id)
        reopened.reload()
        #expect(reopened.saved.isEmpty)
        #expect(try Data(contentsOf: initial.appending(path: "key-v1")) == key)
    }

    @Test func lostProgressCannotTurnAnAttemptIntoUnsentWork() throws {
        let profile = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let store = DirectoryQueueRecovery()
        store.configure(profile: profile, remoteKey: nil)
        let id = UUID()
        let record = SavedTerminalDirectory(host: "fixture", routeDigest: String(repeating: "a", count: 64),
            hostKey: "fixture-key", name: "folder", direction: .local, destination: "/target",
            steps: [DirectoryTransferStep(kind: .createDirectory, relativePath: "folder",
                source: "/source/folder", destination: "/target/folder",
                version: FileVersionHint(FileEntry(name: "folder", kind: .directory, size: nil, modifiedUnix: nil)),
                overwriteSHA256: nil)], skipped: 0)
        _ = try store.start(id: id, plan: .terminal(record), serviceInstance: "original")
        let checkpoint = profile.appending(path: "native-file-transfer-recovery").appending(path: id.uuidString + ".queue-progress-v1")
        try FileManager.default.removeItem(at: checkpoint)

        let reopened = DirectoryQueueRecovery()
        reopened.configure(profile: profile, remoteKey: nil)
        #expect(reopened.saved.isEmpty)
        #expect(reopened.issue != nil)
    }

    @Test func ordinaryQueueDoesNotReplayFinishedOrUncertainFileAcrossModelReopen() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let names = ["finished", "uncertain", "unsent"]
        for name in names { try Data(name.utf8).write(to: source.appending(path: name)) }
        let steps = try names.map { name in
            let path = source.appending(path: name)
            return DirectoryTransferStep(kind: .file, relativePath: name, source: path.path,
                destination: "/remote/" + name, version: FileVersionHint(try LocalFiles.entry(path)), overwriteSHA256: nil)
        }
        let digest = String(repeating: "a", count: 64)
        let saved = SavedTerminalDirectory(host: "fixture", routeDigest: digest, hostKey: "fixture-key",
            name: "folder", direction: .local, destination: "/remote", steps: steps, skipped: 0)
        let original = DirectoryQueueRecovery()
        original.configure(profile: root, remoteKey: nil)
        let id = UUID()
        var checkpoint = try #require(try original.start(id: id, plan: .terminal(saved), serviceInstance: "old"))
        checkpoint[0] = .succeeded
        checkpoint[1] = .sent
        try original.save(checkpoint)

        let reopened = DirectoryQueueRecovery()
        reopened.configure(profile: root, remoteKey: nil)
        let files = TerminalFiles()
        let api = QueueProbe()
        files.bindDirectoryRecovery(reopened, host: "fixture", routeDigest: digest, instance: "new") { digest }
        files.bind(api, hostKey: "new-key")
        await files.inspectDirectoryQueue(id)
        #expect(files.directoryQueueErrors[id] != nil)
        #expect(await api.requests().isEmpty)

        files.bind(api, hostKey: "fixture-key")
        await files.inspectDirectoryQueue(id)
        #expect(files.directoryQueueChecked.contains(id))
        #expect(reopened.saved.first?.progress[1] == .unknown)
        #expect(await api.requests().isEmpty)
        await files.inspectDirectoryQueue(id, continuing: true)
        await files.waitForWorkForTest()
        let requests = await api.requests()
        #expect(requests.map(\.path) == ["/remote/unsent"])
        #expect(requests.first?.transferId == steps[2].id)
        #expect(reopened.saved.first?.progress.completed == 2)
        #expect(reopened.saved.first?.progress.unresolved == 1)
        #expect(files.savedDirectoryQueues.map(\.id) == [id])

        files.discardDirectoryQueue(id)
        reopened.reload()
        #expect(reopened.saved.isEmpty)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: "a2s-queue-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

private actor QueueProbe: TerminalFileTransport {
    nonisolated let revision = UUID()
    nonisolated let terminal = UUID()
    nonisolated let capabilities: Set<String> = ["sftp.terminal.directory_copy"]
    nonisolated let supportsResume = true
    nonisolated let supportsPreview = false
    private var writes: [FileRequest] = []

    func list(_ path: String) async throws -> FileListing { FileListing(path: path, entries: []) }
    func run(_ request: FileRequest) async throws -> FileResult {
        writes.append(request)
        return FileResult(ok: true, bytes: 1, resumedFrom: nil)
    }
    func requests() -> [FileRequest] { writes }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { throw CancellationError() }
    func progress(_ id: UUID) async throws -> FileProgress { throw CancellationError() }
    func cancel(_ id: UUID) async throws {}
}
