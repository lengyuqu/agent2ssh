import Foundation
import Testing
@testable import Agent2SSHNative

/// Run with scripts/m075-files-live.py. Each endpoint is a real local sshd
/// whose SFTP root can also be inspected out of band by the fixture.
@MainActor
struct M075FileWorkflowLiveTests {
    private nonisolated static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M075_ROOT"]

    @Test(.enabled(if: M075FileWorkflowLiveTests.fixture != nil, "Run scripts/m075-files-live.py"))
    func recheckAndRoundTripOnTheOriginalPane() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture))
        try #require(root.path.hasPrefix("/private/tmp/a2s-pm03-"))
        let source = root.appending(path: "home")
        let target = root.appending(path: "beta/remote")
        let other = root.appending(path: "alpha/remote")
        let name = "版本 075.txt"
        let local = source.appending(path: name)
        let remote = target.appending(path: name)
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await independentFilesUntil { workspace.available && workspace.hostsLoaded }
        workspace.openTerminal(for: "beta")
        try await independentFilesUntil { workspace.terminal?.files.connected == true }
        let pane = try #require(workspace.terminal)
        let files = pane.files
        files.navigate(.local, source.path)
        files.navigate(.remote, target.path)
        try await independentFilesUntil {
            files.local.isSettled(at: source.path) && files.remote.isSettled(at: target.path)
        }
        let entry = try #require(files.local.entries.first { $0.name == name })
        let payload = try #require(files.dragPayload(.local, entries: [entry], host: pane.host))
        let plan = try files.planDrop(payload, targetSide: .remote)
        files.transfer(plan, host: pane.host)
        await files.waitForWorkForTest()
        let before = try #require(files.fileConflict?.comparison)
        #expect(before.source.fingerprint != before.destination.fingerprint)
        #expect(files.task == nil)
        // Simulate a peer saving different bytes after the first comparison.
        try Data("remote-B".utf8).write(to: remote)
        files.confirmFileConflict()
        await files.waitForWorkForTest()
        let after = try #require(files.fileConflict?.comparison)
        #expect(before.destination.fingerprint != after.destination.fingerprint)
        #expect(files.task == nil)
        #expect(try Data(contentsOf: remote) == Data("remote-B".utf8))

        files.confirmFileConflict()
        await files.waitForWorkForTest()
        try #require(files.task?.state == .finished, "\(files.status ?? "")")
        #expect(try Data(contentsOf: remote) == Data(contentsOf: local))
        #expect(try Data(contentsOf: other.appending(path: name)) == Data("untouched".utf8))
        let download = source.appending(path: "download")
        files.navigate(.local, download.path)
        try await independentFilesUntil {
            files.remote.isSettled(at: target.path) && files.local.isSettled(at: download.path)
        }
        #expect(throws: (any Error).self) { try files.planDrop(payload, targetSide: .remote) }
        let current = try #require(files.remote.entries.first { $0.name == name })
        let reverse = try files.plan(.remote, entries: [current])
        files.transfer(reverse, host: pane.host)
        await files.waitForWorkForTest()
        try #require(files.task?.state == .finished, "\(files.status ?? "")")
        #expect(files.task?.host == "beta")
        #expect(files.task?.direction == .remote)
        #expect(try Data(contentsOf: download.appending(path: name)) == Data(contentsOf: local))
    }
}
