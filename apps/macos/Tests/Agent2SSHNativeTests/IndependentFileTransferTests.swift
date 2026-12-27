import Foundation
import Testing
@testable import Agent2SSHNative

struct IndependentFileTransferTests {
    @Test func sameHostDirectoryValidationUsesPathComponentsAndRawNames() throws {
        let folder = FileEntry(name: "tree", kind: .directory, size: nil, modifiedUnix: nil)
        let regular = FileEntry(name: "file", kind: .regular, size: 1, modifiedUnix: nil)
        for invalid in ["/origin", "/origin/tree", "/origin/tree/nested"] {
            #expect(throws: DaemonError.self) {
                try ManagedFileCopyLocation.validateSameHostPaths(source: "/origin",
                    entries: [folder, regular], destination: invalid)
            }
        }
        for valid in ["/origin/tree-neighbor", "/other", "/origin/file"] {
            try ManagedFileCopyLocation.validateSameHostPaths(source: "/origin",
                entries: [folder, regular], destination: valid)
        }
        let composed = FileEntry(name: "\u{00e9}", kind: .directory, size: nil, modifiedUnix: nil)
        try ManagedFileCopyLocation.validateSameHostPaths(source: "/origin",
            entries: [composed], destination: "/origin/e\u{0301}")
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M10_03_LOCAL"] != nil,
                              "Run scripts/m10-03-live.py against the isolated loopback fixture"))
@MainActor
struct IndependentFileTransferLiveTests {
    @Test func sameHostTreeCopiesThroughLocalAndSelectedServices() async throws {
        let env = ProcessInfo.processInfo.environment
        let localRoot = URL(fileURLWithPath: try #require(env["AGENT2SSH_M10_03_LOCAL"]))
        let peerRoot = URL(fileURLWithPath: try #require(env["AGENT2SSH_M10_03_PEER"]))
        try #require(localRoot.path.hasPrefix("/private/tmp/a7-02-"))
        try #require(peerRoot.path.hasPrefix("/private/tmp/a7-02-"))

        let local = Workspace(daemon: Daemon(settings: try DaemonSettings()))
        local.start()
        defer { local.stop() }
        try await until("local route") { local.available && local.sharedHostRoute("poc") != nil }
        await local.remoteWorkflow.refreshRegistry()
        let registry = try #require(local.remoteWorkflow.registry)
        let peer = try await local.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { peer.stop() }
        for (workspace, root) in [(local, localRoot), (peer, peerRoot)] {
            try await check(workspace, root: root)
        }
    }

    private func check(_ workspace: Workspace, root: URL) async throws {
        try #require(workspace.supportsShared(ManagedFileCopyLocation.sameHostCapability))
        let revision = try #require(workspace.hostRevision)
        let left = IndependentFilePaneModel(workspace: workspace)
        let right = IndependentFilePaneModel(workspace: workspace)
        let origin = root.appending(path: "tree-origin")
        let destination = root.appending(path: "tree-destination")
        let returnPath = root.appending(path: "tree-return")
        let empty = origin.appending(path: "目录/empty")
        for path in [empty, destination, returnPath] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let data = Data([0, 255, 2, 3, 128])
        try data.write(to: origin.appending(path: "one.bin"))
        try data.write(to: origin.appending(path: "目录/nested.bin"))
        left.select(.host("poc"))
        right.select(.host("poc"))
        try await until("initial pane listing") { left.currentLocation != nil && right.currentLocation != nil }
        left.navigate(to: origin.path)
        right.navigate(to: destination.path)
        try await until("selected pane listings") { left.currentLocation != nil && right.currentLocation != nil }
        let file = try #require(left.browser.entries.first { $0.name == "one.bin" })
        let drag = IndependentFileDragSession()
        let onlyFile = try #require(drag.start(entry: file, from: left, to: right))
        #expect(!drag.accepts(from: left, to: left))
        #expect(drag.take(onlyFile, from: right, to: left) == nil)
        let fileIntent = try #require(drag.take(onlyFile, from: left, to: right))
        #expect(fileIntent.source.entries.map(\.name) == ["one.bin"])
        #expect(drag.take(onlyFile, from: left, to: right) == nil)
        #expect(fileIntent.isCurrent(from: left, to: right))
        right.browser.showHidden.toggle()
        #expect(!fileIntent.isCurrent(from: left, to: right))
        right.browser.showHidden.toggle()

        left.browser.selection = Set(left.browser.entries.map(\.id))
        let token = try #require(drag.start(entry: file, from: left, to: right))
        let stale = try #require(drag.take(token, from: left, to: right))
        #expect(stale.source.entries.count == 2)
        right.navigate(to: returnPath.path)
        try await until("changed destination") { right.currentLocation != nil }
        #expect(!stale.isCurrent(from: left, to: right))
        await left.previewTransfer(to: right, intent: stale)
        #expect(left.error != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: returnPath.path).isEmpty)

        let endpoint = try #require(left.endpoint)
        let selection = try #require(left.transferSource())
        for invalid in [origin.path, empty.path] {
            await #expect(throws: DaemonError.self) {
                try await ManagedFilePlanner.build(workspace: workspace, source: selection,
                    destination: endpoint, destinationPath: invalid)
            }
        }

        let cancelledPlanPreview = try await ManagedFilePlanner.build(workspace: workspace, source: selection,
            destination: endpoint, destinationPath: returnPath.path)
        let cancelledPlan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: cancelledPlanPreview, choices: [:])
        let cancelled = workspace.managedFileBatches.start(cancelledPlan, concurrency: 1, workspace: workspace)
        cancelled.cancelRemaining()
        try await until("cancel before dispatch") { !cancelled.running }
        #expect(cancelled.rows.allSatisfy { $0.state == .cancelled })
        #expect(try FileManager.default.contentsOfDirectory(atPath: returnPath.path).isEmpty)

        let forwardPreview = try await ManagedFilePlanner.build(workspace: workspace, source: selection,
            destination: endpoint, destinationPath: destination.path)
        let forward = try await ManagedFilePlanner.confirm(workspace: workspace, plan: forwardPreview, choices: [:])
        try await complete(forward, in: workspace, destination: destination, bytes: data)
        right.navigate(to: destination.path)
        left.navigate(to: returnPath.path)
        try await until("reverse pane listings") { right.currentLocation != nil && left.currentLocation != nil }
        right.browser.selection = Set(right.browser.entries.map(\.id))
        let reverse = try #require(IndependentFileTransferIntent(from: right, to: left))
        let reversePlanPreview = try await ManagedFilePlanner.build(workspace: workspace, source: reverse.source,
            destination: reverse.destination, destinationPath: reverse.destinationDirectory)
        let reversePlan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: reversePlanPreview, choices: [:])
        try await complete(reversePlan, in: workspace, destination: returnPath, bytes: data)
        let report = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision)
        let copied = forward.files.map(\.id) + reversePlan.files.map(\.id)
        for id in copied {
            #expect(report.transfers.count(where: { $0.id == id && $0.status == "succeeded" }) == 1)
        }
        #expect(!report.transfers.contains { row in cancelledPlan.files.contains { $0.id == row.id } })
    }

    private func complete(_ plan: ManagedFileBatchPlan, in workspace: Workspace,
                          destination: URL, bytes: Data) async throws {
        #expect(plan.isSameHostCopy)
        #expect(plan.routes.count == 1)
        #expect(plan.files.count == 2 && plan.directories.count == 2)
        let run = workspace.managedFileBatches.start(plan, concurrency: 2, workspace: workspace)
        try await until("same-host tree copy") { !run.running }
        #expect(run.error == nil, "\(run.error ?? "")")
        #expect(run.completed == plan.itemCount,
                "\(run.rows.map { $0.error ?? $0.state.rawValue })")
        #expect(try Data(contentsOf: destination.appending(path: "one.bin")) == bytes)
        #expect(try Data(contentsOf: destination.appending(path: "目录/nested.bin")) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.appending(path: "目录/empty").path).isEmpty)
    }

    private func until(_ label: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(40))
        }
    }
}
