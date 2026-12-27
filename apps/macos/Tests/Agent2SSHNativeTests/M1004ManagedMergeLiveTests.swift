import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M10_04_ROOT"] != nil,
                              "Run scripts/m10-04-live.py with isolated loopback services"))
@MainActor
struct M1004ManagedMergeLiveTests {
    private let env = ProcessInfo.processInfo.environment
    private var legacy: Bool { env["AGENT2SSH_M10_04_LEGACY"] == "1" }
    private let fm = FileManager.default

    @Test func mergesOnSelectedServiceAndPreservesBatchBoundaries() async throws {
        guard !legacy else { return }
        let roots = try fixtureRoots()
        let workspace = try await online()
        defer { workspace.stop() }
        await workspace.remoteWorkflow.refreshRegistry()
        let registry = try #require(workspace.remoteWorkflow.registry)
        let peer = try await workspace.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { peer.stop() }
        #expect(peer.supportsShared(ManagedFilePlanner.previewCapability))
        let origin = try #require(peer.sharedHostRoute("poc"))
        let target = try #require(peer.sharedHostRoute("other-ssh"))
        #expect(origin.host.port != target.host.port)

        let source = roots.source.appending(path: "merge-source")
        let destination = roots.destination.appending(path: "merge-destination")
        let originalTree = source.appending(path: "目录 tree")
        let targetTree = destination.appending(path: "目录 tree")
        try mkdir(originalTree.appending(path: "nested/as-directory"))
        try mkdir(originalTree.appending(path: "nested/empty"))
        try mkdir(targetTree.appending(path: "nested"))
        let nested = originalTree.appending(path: "nested")
        let targetNested = targetTree.appending(path: "nested")
        let contents = Data(repeating: 45, count: 32_768)
        for index in 0..<32 {
            try contents.write(to: nested.appending(path: "number-\(index).bin"))
        }
        try write("new overwrite", nested.appending(path: "overwrite.txt"))
        try write("new copy", nested.appending(path: "copy.txt"))
        try write("skip this", nested.appending(path: "skip.txt"))
        try write("inside renamed directory", nested.appending(path: "as-directory/inside.txt"))
        try write("old overwrite", targetNested.appending(path: "overwrite.txt"))
        try write("old copy", targetNested.appending(path: "copy.txt"))
        try write("previous copy", targetNested.appending(path: "copy (1).txt"))
        try write("leave as-is", targetNested.appending(path: "skip.txt"))
        try write("unrelated bytes", targetNested.appending(path: "unrelated.txt"))
        try fm.createSymbolicLink(at: targetNested.appending(path: "as-directory"),
                                 withDestinationURL: nested.appending(path: "empty"))
        try fm.createSymbolicLink(at: nested.appending(path: "source-link"),
                                 withDestinationURL: targetNested.appending(path: "skip.txt"))
        let before = try Set(fm.contentsOfDirectory(atPath: targetNested.path))
        let from = try await selection(peer, endpoint: .remote(origin), source)
        let draft = try await ManagedFilePlanner.build(workspace: peer, source: from,
            destination: .remote(target), destinationPath: destination.path)
        let preview = try #require(draft.preview)
        let conflicts = Dictionary(uniqueKeysWithValues: preview.tree.conflicts.map { ($0.path, $0) })
        let prefix = "目录 tree/nested/"
        let overwrite = try #require(conflicts[prefix + "overwrite.txt"])
        let copy = try #require(conflicts[prefix + "copy.txt"])
        let type = try #require(conflicts[prefix + "as-directory"])
        #expect(type.destination == .symlink && !type.options.contains(.overwrite))
        #expect(conflicts[prefix + "source-link"]?.options == [.skip])
        #expect(try Set(fm.contentsOfDirectory(atPath: targetNested.path)) == before)
        #expect(try read(targetNested.appending(path: "overwrite.txt")) == "old overwrite")
        let choices: [Int: DirectoryTransferPreview.Decision] = [overwrite.id: .overwrite, copy.id: .keepBoth, type.id: .keepBoth]
        let stepIDs = Set(try preview.tree.resolve(choices).steps.filter { $0.kind == .file }.map(\.id))
        let plan = try await ManagedFilePlanner.confirm(workspace: peer, plan: draft, choices: choices)
        #expect(plan.id == draft.id && plan.preview == nil)
        #expect(plan.files.count == 35 && plan.dispatchGroupCount == 2)
        #expect(Set(plan.files.map(\.id)) == stepIDs)
        #expect(plan.replacements.count == 1 && plan.replacements.first?.request.directoryCopy?.overwriteHash != nil)
        #expect(plan.directories.count == 2)
        let renamedFile = try #require(plan.files.first { $0.relativePath == prefix + "copy.txt" })
        #expect(renamedFile.request.path == nested.appending(path: "copy.txt").path)
        #expect(renamedFile.request.destinationPath == targetNested.appending(path: "copy (2).txt").path)

        let run = peer.managedFileBatches.start(plan, concurrency: 3, workspace: peer)
        let firstIDs = Set(plan.files.prefix(32).map(\.id))
        let secondIDs = Set(plan.files.dropFirst(32).map(\.id))
        var secondAfterFirst = true
        try await until("two groups completed") {
            if run.rows.contains(where: { secondIDs.contains($0.id) && $0.transfer != nil }) {
                secondAfterFirst = secondAfterFirst &&
                    run.rows.filter { firstIDs.contains($0.id) }.allSatisfy { $0.state == .succeeded }
            }
            return !run.running
        }
        #expect(secondAfterFirst && run.dispatchGroup == 2)
        #expect(run.completed == plan.itemCount, "\(run.rows.compactMap(\.error))")
        #expect(run.rows.allSatisfy { $0.transfer?.sha256?.utf8.count == 64 })
        #expect(try read(targetNested.appending(path: "overwrite.txt")) == "new overwrite")
        #expect(try read(targetNested.appending(path: "copy.txt")) == "old copy")
        #expect(try read(targetNested.appending(path: "copy (1).txt")) == "previous copy")
        #expect(try read(targetNested.appending(path: "copy (2).txt")) == "new copy")
        #expect(try read(targetNested.appending(path: "as-directory (1)/inside.txt")) == "inside renamed directory")
        #expect(try read(targetNested.appending(path: "skip.txt")) == "leave as-is")
        #expect(try read(targetNested.appending(path: "unrelated.txt")) == "unrelated bytes")
        #expect(try fm.destinationOfSymbolicLink(atPath: targetNested.appending(path: "as-directory").path) == nested.appending(path: "empty").path)
        #expect(try fm.contentsOfDirectory(atPath: targetNested.appending(path: "empty").path).isEmpty)
        #expect(!fm.fileExists(atPath: targetNested.appending(path: "source-link").path))

        let cancelTarget = roots.destination.appending(path: "merge-cancel")
        try mkdir(cancelTarget)
        let cancelDraft = try await ManagedFilePlanner.build(workspace: peer, source: from,
            destination: .remote(target), destinationPath: cancelTarget.path)
        let cancelled = try await ManagedFilePlanner.confirm(workspace: peer, plan: cancelDraft, choices: [:])
        let stopped = peer.managedFileBatches.start(cancelled, concurrency: 1, workspace: peer)
        try await until("one exchange active before cancellation") { stopped.activeCount == 1 }
        stopped.cancelRemaining()
        try await until("cancelled batch settled") { !stopped.running }
        let pendingIDs = Set(stopped.rows.filter { $0.state == .cancelled }.map(\.id))
        #expect(pendingIDs.count >= 33)
        let history = try await peer.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: plan.revision)
        #expect(history.transfers.allSatisfy { !pendingIDs.contains($0.id) })
    }

    @Test func uploadsAndDownloadsWithFrozenOverwriteAndNoClobber() async throws {
        guard !legacy else { return }
        let roots = try fixtureRoots()
        let workspace = try await online()
        defer { workspace.stop() }
        #expect(workspace.supportsShared(ManagedFilePlanner.previewCapability))
        let route = try #require(workspace.sharedHostRoute("poc"))
        let directions: [(String, ManagedFileEndpoint, ManagedFileEndpoint)] = [
            ("upload", .local, .remote(route)),
            ("download", .remote(route), .local)
        ]
        for (label, sourceEndpoint, targetEndpoint) in directions {
            let source = roots.destination.appending(path: label + "-source")
            let destination = roots.destination.appending(path: label + "-destination")
            try mkdir(source.appending(path: "same/empty"))
            try mkdir(destination.appending(path: "same"))
            let sourceFile = source.appending(path: "same/changes.txt")
            let targetFile = destination.appending(path: "same/changes.txt")
            try write("want", sourceFile)
            try write("orig", targetFile)
            try write("sentinel", destination.appending(path: "same/keep.txt"))
            let from = try await selection(workspace, endpoint: sourceEndpoint, source)
            func preview() async throws -> (ManagedFileBatchPlan, Int) {
                let plan = try await ManagedFilePlanner.build(workspace: workspace, source: from,
                    destination: targetEndpoint, destinationPath: destination.path)
                return (plan, try #require(plan.preview?.tree.conflicts.first?.id))
            }

            let (stale, staleID) = try await preview()
            let originalDate = try #require(fm.attributesOfItem(atPath: targetFile.path)[.modificationDate] as? Date)
            try write("new!", targetFile)
            try fm.setAttributes([.modificationDate: originalDate], ofItemAtPath: targetFile.path)
            do {
                _ = try await ManagedFilePlanner.confirm(workspace: workspace, plan: stale, choices: [staleID: .overwrite])
                Issue.record("Changed target passed confirmation")
            } catch let error as DaemonError {
                #expect(error.localizedDescription.contains(targetFile.path))
            }
            #expect(try read(targetFile) == "new!")
            #expect(!fm.fileExists(atPath: destination.appending(path: "same/empty").path))

            let (fresh, freshID) = try await preview()
            let immutable = try await ManagedFilePlanner.confirm(workspace: workspace, plan: fresh, choices: [freshID: .overwrite])
            let confirmedDate = try #require(fm.attributesOfItem(atPath: targetFile.path)[.modificationDate] as? Date)
            try write("late", targetFile)
            try fm.setAttributes([.modificationDate: confirmedDate], ofItemAtPath: targetFile.path)
            let rejected = workspace.managedFileBatches.start(immutable, concurrency: 2, workspace: workspace)
            try await until("late \(label) change refused") { !rejected.running }
            #expect(try read(targetFile) == "late")
            #expect(rejected.rows.first?.state == .failed)
            #expect(rejected.rows.first?.error?.contains("changed since the directory preview") == true)

            let (final, finalID) = try await preview()
            let confirmed = try await ManagedFilePlanner.confirm(workspace: workspace, plan: final, choices: [finalID: .overwrite])
            let run = workspace.managedFileBatches.start(confirmed, concurrency: 2, workspace: workspace)
            try await until("\(label) completed") { !run.running }
            #expect(run.completed == confirmed.itemCount, "\(run.error ?? "") \(run.rows.compactMap(\.error))")
            #expect(try read(targetFile) == "want")
            #expect(try read(destination.appending(path: "same/keep.txt")) == "sentinel")
            #expect(try fm.contentsOfDirectory(atPath: destination.appending(path: "same/empty").path).isEmpty)
        }
    }

    @Test func pausesAndResumesTheSameGuardedRun() async throws {
        guard !legacy else { return }
        let roots = try fixtureRoots()
        let workspace = try await online()
        defer { workspace.stop() }
        let route = try #require(workspace.sharedHostRoute("poc"))
        let source = roots.destination.appending(path: "pause-source")
        let destination = roots.destination.appending(path: "pause-target")
        try mkdir(source.appending(path: "folder"))
        try mkdir(destination.appending(path: "folder"))
        let fromFile = source.appending(path: "folder/primary")
        let targetFile = destination.appending(path: "folder/primary")
        let payload = Data(repeating: 9, count: 20 * 1_024 * 1_024)
        try payload.write(to: fromFile)
        try write("also queued", source.appending(path: "folder/queued"))
        try write("original", targetFile)
        let from = try await selection(workspace, endpoint: .local, source)
        let preview = try await ManagedFilePlanner.build(workspace: workspace, source: from,
            destination: .remote(route), destinationPath: destination.path)
        let conflict = try #require(preview.preview?.tree.conflicts.first)
        let plan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: preview, choices: [conflict.id: .overwrite])
        let run = workspace.managedFileBatches.start(plan, concurrency: 1, workspace: workspace)
        try await until("active guarded file") { run.activeCount == 1 }
        run.pause()
        try await until("guarded queue paused") { !run.running }
        #expect(run.canContinue)
        let ids = Set(run.rows.map(\.id))
        #expect(ids == Set(plan.files.map(\.id)))
        run.start(workspace: workspace)
        try await until("same queue resumed") { !run.running }
        #expect(run.completed == plan.itemCount, "\(run.rows.compactMap(\.error))")
        #expect(Set(run.rows.compactMap { $0.transfer?.id }) == ids)
        #expect(try Data(contentsOf: targetFile) == payload)
        #expect(try read(destination.appending(path: "folder/queued")) == "also queued")
    }

    @Test func legacyDaemonKeepsSafeParallelCopies() async throws {
        guard legacy else { return }
        let root = try fixtureRoot()
        let workspace = try await online()
        defer { workspace.stop() }
        #expect(!workspace.supportsShared(ManagedFilePlanner.previewCapability))
        let route = try #require(workspace.sharedHostRoute("poc"))
        let source = root.appending(path: "legacy-source")
        let target = root.appending(path: "legacy-target")
        try mkdir(source)
        try mkdir(target)
        try write("new", source.appending(path: "same.txt"))
        try write("old", target.appending(path: "same.txt"))
        let from = try await selection(workspace, endpoint: .local, source)
        let draft = try await ManagedFilePlanner.build(workspace: workspace, source: from,
            destination: .remote(route), destinationPath: target.path)
        let conflict = try #require(draft.preview?.tree.conflicts.first)
        #expect(conflict.options == [.skip, .keepBoth])
        let plan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: draft, choices: [conflict.id: .keepBoth])
        #expect(plan.files.first?.request.directoryCopy == nil)
        let run = workspace.managedFileBatches.start(plan, concurrency: 2, workspace: workspace)
        try await until("legacy copy completed") { !run.running }
        #expect(run.completed == 1, "\(run.rows.compactMap(\.error))")
        #expect(try read(target.appending(path: "same.txt")) == "old")
        #expect(try read(target.appending(path: "same (1).txt")) == "new")
    }

    private func selection(_ workspace: Workspace, endpoint: ManagedFileEndpoint, _ path: URL) async throws -> ManagedFileBatchSource {
        let revision = try #require(workspace.hostRevision)
        let listing = try await ManagedFilePlanner.list(workspace: workspace, endpoint: endpoint,
            path: path.path, revision: revision, resolve: true)
        return ManagedFileBatchSource(endpoint: endpoint, directory: listing.path, entries: listing.entries, revision: revision)
    }

    private func online() async throws -> Workspace {
        let workspace = Workspace(daemon: Daemon(settings: try DaemonSettings()))
        workspace.start()
        try await until("workspace online") { workspace.available && workspace.sharedHostRoute("poc") != nil }
        return workspace
    }

    private func fixtureRoot() throws -> URL {
        let value = try #require(env["AGENT2SSH_M10_04_ROOT"])
        try #require(value.hasPrefix("/private/tmp/a7-02-"))
        return URL(fileURLWithPath: value)
    }

    private func fixtureRoots() throws -> (source: URL, destination: URL) {
        let root = try fixtureRoot()
        let source = try #require(env["AGENT2SSH_M10_04_REMOTE_SOURCE"])
        let destination = try #require(env["AGENT2SSH_M10_04_REMOTE_TARGET"])
        try #require(source.hasPrefix(root.path + "/") && destination.hasPrefix(root.path + "/"))
        return (URL(fileURLWithPath: source), URL(fileURLWithPath: destination))
    }

    private func mkdir(_ url: URL) throws { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    private func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    private func until(_ label: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(120)
        while !condition() {
            guard ContinuousClock.now < end else { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
