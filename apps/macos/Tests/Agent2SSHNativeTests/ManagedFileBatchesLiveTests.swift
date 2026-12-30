import AppKit
import CryptoKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_FILE_BATCH_ROOT"] != nil,
                              "Run scripts/shared-core-live.py --file-batches against two sshd servers"))
@MainActor
struct ManagedFileBatchesLiveTests {
    private let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_FILE_BATCH_ROOT"] ?? "")
    private let peer = URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_FILE_PEER_ROOT"] ?? "")

    private func online() async throws -> Workspace {
        try #require(root.path.hasPrefix("/private/tmp/a2s-sh-"))
        try #require(peer.deletingLastPathComponent().path == root.path)
        let workspace = Workspace()
        workspace.start()
        try await until("workspace online") {
            workspace.available && workspace.hosts.contains { $0.name == "poc" } &&
                workspace.hosts.contains { $0.name == "poc-b" }
        }
        return workspace
    }

    private func until(_ label: String, timeout: Double = 100, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(timeout)
        while try await !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "Timeout: " + label) }
            try await Task.sleep(for: .milliseconds(120))
        }
    }

    private func file(_ path: URL, seed: UInt8, size: Int = 8 * 1024 * 1024) throws -> Data {
        let bytes = Data(repeating: seed, count: size)
        try bytes.write(to: path)
        return bytes
    }

    private func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func capture<V: View>(_ view: V, name: String) async throws {
        let evidence = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGENT2SSH_SHARED_LIVE_EVIDENCE"]))
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 720, height: 600)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Agent2SSH Parallel File Fixture"
        let hosting = NSHostingView(rootView: view.frame(width: 720, height: 600).background(Color(nsColor: .windowBackgroundColor)))
        hosting.frame = frame
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(500))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: evidence.appending(path: name + ".png"))
        #expect(png.count > 5000)
    }

    private func completed(_ run: ManagedFileBatchRun, label: String) async throws {
        try await until(label) { !run.running }
        #expect(run.error == nil, "\(run.error ?? "")")
        #expect(run.rows.allSatisfy { $0.state == .succeeded },
            "\(run.rows.map { ($0.unit.relativePath, $0.state.rawValue, $0.error ?? "") })")
        #expect(run.rows.allSatisfy { $0.transfer?.phase == "completed" })
        #expect(run.completed == run.plan.itemCount)
    }

    @Test func parallelUploadAndDownloadDirectoryBatchWithPauseAndResume() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let route = try #require(workspace.sharedHostRoute("poc"))
        let revision = try #require(workspace.hostRevision)
        let source = root.appending(path: "parallel-source")
        let nested = source.appending(path: "文件夹")
        let remote = root.appending(path: "parallel-remote")
        let download = root.appending(path: "parallel-download")
        for directory in [source, nested, remote, download] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let names = ["a.bin", "带 空格.bin", "文件夹/c.bin"]
        for (index, name) in names.enumerated() { _ = try file(source.appending(path: name), seed: UInt8(index + 1)) }
        let entries = try LocalFiles.list(source.path).entries
        let from = ManagedFileBatchSource(endpoint: .local, directory: source.path, entries: entries, revision: revision)
        let preview = try await ManagedFilePlanner.build(workspace: workspace, source: from, destination: .remote(route), destinationPath: remote.path)
        let plan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: preview, choices: [:])
        #expect(plan.files.count == 3 && plan.directories.count == 1)
        let run = workspace.managedFileBatches.start(plan, concurrency: 3, workspace: workspace)
        let ids = Set(plan.files.map(\.id))
        try await until("actual two simultaneous uploading channels") {
            let report = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
                capability: "sftp.managed_transfers", revision: revision)
            return report.transfers.filter { ids.contains($0.id) && $0.status == "running" && $0.bytes > 0 }.count >= 2
        }
        try await capture(ManagedTransfersView(workspace: workspace), name: "parallel-upload-active")
        run.pause()
        try await until("batch paused") { !run.running }
        #expect(run.rows.contains { $0.state == .paused })
        let pausedIDs = run.rows.filter { $0.state == .paused }.map(\.id)
        run.start(workspace: workspace)
        try await completed(run, label: "parallel upload resumed")
        #expect(run.rows.filter { pausedIDs.contains($0.id) }.allSatisfy { ($0.transfer?.resumedFrom ?? 0) > 0 })
        for name in names {
            #expect(try Data(contentsOf: source.appending(path: name)) == Data(contentsOf: remote.appending(path: name)))
        }

        let remoteEntries = try await ManagedFilePlanner.list(workspace: workspace, endpoint: .remote(route), path: remote.path, revision: revision)
        let downloadPreview = try await ManagedFilePlanner.build(workspace: workspace,
            source: ManagedFileBatchSource(endpoint: .remote(route), directory: remote.path, entries: remoteEntries.entries, revision: revision),
            destination: .local, destinationPath: download.path)
        let downloadPlan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: downloadPreview, choices: [:])
        let downloadRun = workspace.managedFileBatches.start(downloadPlan, concurrency: 2, workspace: workspace)
        let downloadIDs = Set(downloadPlan.files.map(\.id))
        try await until("actual two simultaneous downloads") {
            let report = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
                capability: "sftp.managed_transfers", revision: revision)
            return report.transfers.filter { downloadIDs.contains($0.id) && $0.status == "running" && $0.bytes > 0 }.count == 2
        }
        try await completed(downloadRun, label: "parallel download")
        for name in names {
            #expect(try Data(contentsOf: source.appending(path: name)) == Data(contentsOf: download.appending(path: name)))
        }
        try await capture(ManagedTransfersView(workspace: workspace), name: "parallel-completed")

        // Cancel a larger selection while three channels are active; queued
        // IDs must never appear in the daemon's registry.
        let cancelDir = root.appending(path: "parallel-cancel")
        try FileManager.default.createDirectory(at: cancelDir, withIntermediateDirectories: true)
        let cancelPreview = try await ManagedFilePlanner.build(workspace: workspace, source: from,
            destination: .remote(route), destinationPath: cancelDir.path)
        let cancelPlan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: cancelPreview, choices: [:])
        let cancel = workspace.managedFileBatches.start(cancelPlan, concurrency: 1, workspace: workspace)
        try await until("first file active") { cancel.rows.contains { $0.state == .running && ($0.transfer?.bytes ?? 0) > 0 } }
        cancel.cancelRemaining()
        try await until("cancelled batch settled") { !cancel.running }
        let cancelled = Set(cancel.rows.filter { $0.state == .cancelled }.map(\.id))
        #expect(cancelled.count == 2)
        let report = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision)
        #expect(report.transfers.allSatisfy { !cancelled.contains($0.id) })
    }

    @Test func crossHostDirectoryCopyAndInterruptedDestinationResume() async throws {
        let workspace = try await online()
        defer { workspace.stop() }
        let fromRoute = try #require(workspace.sharedHostRoute("poc"))
        let toRoute = try #require(workspace.sharedHostRoute("poc-b"))
        try #require(fromRoute.host.port != toRoute.host.port)
        let revision = try #require(workspace.hostRevision)
        let source = root.appending(path: "exchange-source")
        let directory = source.appending(path: "中文目录")
        let destination = peer.appending(path: "exchange-target")
        for path in [source, directory, destination] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let data = try file(source.appending(path: "copy.bin"), seed: 42, size: 12 * 1024 * 1024)
        let nested = try file(directory.appending(path: "空 格.txt"), seed: 43, size: 4 * 1024 * 1024)
        let original = Data("original destination".utf8)
        try original.write(to: destination.appending(path: "copy.bin"))
        let entries = try await ManagedFilePlanner.list(workspace: workspace, endpoint: .remote(fromRoute), path: source.path, revision: revision)
        let from = ManagedFileBatchSource(endpoint: .remote(fromRoute), directory: source.path, entries: entries.entries, revision: revision)
        let preview = try await ManagedFilePlanner.build(workspace: workspace, source: from, destination: .remote(toRoute), destinationPath: destination.path)
        let replace = try #require(preview.preview?.tree.conflicts.first { $0.path == "copy.bin" })
        let plan = try await ManagedFilePlanner.confirm(workspace: workspace, plan: preview, choices: [replace.id: .overwrite])
        #expect(plan.isExchange && plan.replacements.count == 1 && plan.files.count == 2)
        let copyID = try #require(plan.files.first { $0.relativePath == "copy.bin" }?.id)
        let run = workspace.managedFileBatches.start(plan, concurrency: 2, workspace: workspace)
        try await until("source copied, uploading to separate destination") {
            run.rows.contains { $0.id == copyID && $0.transfer?.phase == "uploading" &&
                $0.transfer?.status == "running" && ($0.transfer?.bytes ?? 0) > 1_048_576 }
        }
        #expect(try Data(contentsOf: destination.appending(path: "copy.bin")) == original)
        try await capture(ManagedTransfersView(workspace: workspace), name: "exchange-active")
        // Cut only the target relay; the source and destination use distinct
        // sshd ports/keys, and the verified local stage survives this failure.
        let marker = root.appending(path: "disconnect")
        try Data("destination".utf8).write(to: marker)
        try await until("destination relay cut") { !FileManager.default.fileExists(atPath: marker.path) }
        try await until("exchange failure settled") { !run.running }
        let interrupted = try #require(run.rows.first { $0.id == copyID })
        #expect(interrupted.state == .failed)
        #expect(try Data(contentsOf: destination.appending(path: "copy.bin")) == original)
        run.start(workspace: workspace)
        try await completed(run, label: "same-ID exchange resumed")
        let copied = try #require(run.rows.first { $0.id == copyID }?.transfer)
        #expect(copied.id == copyID)
        #expect(copied.resumedFrom > 0)
        #expect(copied.sha256 == digest(data))
        #expect(try Data(contentsOf: destination.appending(path: "copy.bin")) == data)
        #expect(try Data(contentsOf: destination.appending(path: "中文目录/空 格.txt")) == nested)
        // A completed receipt cannot be submitted again, even with replace.
        do {
            _ = try await workspace.sharedPost(ManagedTransfer.self, "/transfers", capability: "sftp.managed_transfers",
                revision: revision, body: plan.files.first { $0.id == copyID }!.request)
            Issue.record("Completed exchange ID must not republish")
        } catch let error as DaemonError { #expect(error.status == 409) }
        try await capture(ManagedTransfersView(workspace: workspace), name: "exchange-completed")

        // A destination authorization refusal precedes reservation or source
        // file transfer, even though the source host is accessible.
        let approvalSource = source.appending(path: "copy-approval.bin")
        let approvalTarget = destination.appending(path: "copy-approval.bin")
        try Data("approval fixture".utf8).write(to: approvalSource)
        let deniedId = UUID()
        let deniedRequest = ManagedTransferRequest(host: "poc", operation: "exchange", path: approvalSource.path,
            localPath: nil, transferId: deniedId, replace: false, destinationHost: "poc-b", destinationPath: approvalTarget.path,
            expectedRoutes: plan.routes.map(RemoteEditorRoutePayload.init))
        let deniedTask = Task {
            try await workspace.sharedPost(ManagedTransfer.self, "/transfers", capability: "sftp.managed_exchange",
                revision: revision, body: deniedRequest, timeout: 60)
        }
        try await until("destination approval") {
            workspace.approvals.contains { $0.host == "poc-b" && $0.command.contains("copy-approval.bin") }
        }
        let beforeApproval = try await workspace.sharedGet(ManagedTransferList.self, "/transfers",
            capability: "sftp.managed_transfers", revision: revision)
        #expect(!beforeApproval.transfers.contains { $0.id == deniedId })
        let approval = try #require(workspace.approvals.first { $0.host == "poc-b" && $0.command.contains("copy-approval.bin") })
        workspace.respond(to: approval.id, approve: false)
        do {
            _ = try await deniedTask.value
            Issue.record("Destination approval rejection must not launch a transfer")
        } catch let error as DaemonError { #expect(error.kind == .response) }
        #expect(!FileManager.default.fileExists(atPath: approvalTarget.path))
    }
}
