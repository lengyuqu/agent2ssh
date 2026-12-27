import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M9_03_SOURCE"] != nil,
                              "Run scripts/m9-03-live.py with the isolated loopback fixture"))
@MainActor
struct M903RemoteTreeLiveTests {
    @Test func previewsAndDispatchesAWholeRemoteTreeInTwoGroups() async throws {
        let env = ProcessInfo.processInfo.environment
        let source = try #require(env["AGENT2SSH_M9_03_SOURCE"])
        let destination = try #require(env["AGENT2SSH_M9_03_DESTINATION"])
        try #require(source.hasPrefix("/private/tmp/a7-02-"))
        try #require(destination.hasPrefix("/private/tmp/a7-02-"))

        let local = Workspace(daemon: Daemon(settings: try DaemonSettings()))
        local.start()
        defer { local.stop() }
        try await until { local.available }
        await local.remoteWorkflow.refreshRegistry()
        let registry = try #require(local.remoteWorkflow.registry)
        let selected = try await local.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { selected.stop() }
        let tree = ManagedFilePlanner.remoteTreeCapability
        try #require(selected.supportsShared(tree))
        if env["AGENT2SSH_M9_03_LEGACY"] == "True" {
            let old = try await local.remoteWorkspace(alias: "legacy-peer", registry: registry.revision)
            defer { old.stop() }
            #expect(old.supportsShared("sftp.managed_exchange"))
            #expect(!old.supportsShared(tree))
        }

        let revision = try #require(selected.hostRevision)
        let origin = try #require(selected.sharedHostRoute("poc"))
        let target = try #require(selected.sharedHostRoute("other-ssh"))
        #expect(origin.host.port != target.host.port)
        let from = try await ManagedFilePlanner.list(workspace: selected, endpoint: .remote(origin),
            path: source, revision: revision, resolve: true)
        let selection = ManagedFileBatchSource(endpoint: .remote(origin), directory: from.path,
            entries: from.entries, revision: revision)
        let preview = try await ManagedFilePlanner.build(workspace: selected, source: selection,
            destination: .remote(target), destinationPath: destination)
        let plan = try await ManagedFilePlanner.confirm(workspace: selected, plan: preview, choices: [:])
        #expect(plan.files.count == 35)
        #expect(plan.directories.count == 2)
        #expect(plan.dispatchGroupCount == 2)

        let run = selected.managedFileBatches.start(plan, concurrency: 3, workspace: selected)
        var highestConcurrency = 0
        var firstGroupDrained = true
        let firstIDs = Set(plan.files.prefix(32).map(\.id))
        let secondIDs = Set(plan.files.dropFirst(32).map(\.id))
        try await until(timeout: 150) {
            highestConcurrency = max(highestConcurrency, run.activeCount)
            if run.rows.contains(where: { secondIDs.contains($0.id) && $0.transfer != nil }) {
                firstGroupDrained = firstGroupDrained &&
                    run.rows.filter { firstIDs.contains($0.id) }.allSatisfy { $0.state == .succeeded }
            }
            return !run.running
        }
        #expect(highestConcurrency >= 2 && highestConcurrency <= 3)
        #expect(firstGroupDrained)
        #expect(run.dispatchGroup == 2)
        #expect(run.completed == plan.itemCount)
        #expect(run.error == nil, "\(run.error ?? "")")
        #expect(run.rows.allSatisfy { $0.transfer?.sha256?.utf8.count == 64 },
                "\(run.rows.filter { $0.state != .succeeded }.map { $0.error ?? $0.state.rawValue })")

        let cancelledDestination = URL(fileURLWithPath: destination).deletingLastPathComponent()
            .appending(path: "cancelled-tree")
        try FileManager.default.createDirectory(at: cancelledDestination, withIntermediateDirectories: false)
        let cancelledPreview = try await ManagedFilePlanner.build(workspace: selected, source: selection,
            destination: .remote(target), destinationPath: cancelledDestination.path)
        let cancelledPlan = try await ManagedFilePlanner.confirm(workspace: selected, plan: cancelledPreview, choices: [:])
        let cancelled = selected.managedFileBatches.start(cancelledPlan, concurrency: 1, workspace: selected)
        try await until { cancelled.activeCount == 1 }
        cancelled.cancelRemaining()
        try await until { !cancelled.running }
        let cancelledIDs = Set(cancelled.rows.filter { $0.state == .cancelled }.map(\.id))
        #expect(cancelledIDs.count >= 34)
        let history = try await selected.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision)
        #expect(history.transfers.allSatisfy { !cancelledIDs.contains($0.id) })

        let repeated = try await ManagedFilePlanner.build(workspace: selected, source: selection,
            destination: .remote(target), destinationPath: destination)
        #expect(repeated.preview?.tree.conflicts.count == 35)
        let skipped = try await ManagedFilePlanner.confirm(workspace: selected, plan: repeated, choices: [:])
        #expect(skipped.itemCount == 0)

    }

    private func until(timeout: Double = 15, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw DaemonError(message: "M9-03 fixture operation timed out")
            }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
