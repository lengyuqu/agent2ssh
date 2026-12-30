import AppKit
import Testing
@testable import Agent2SSHNative

/// Non-window live suite. The two-sshd fixture checks connection counts before
/// acknowledging each phase, so reconnects cannot pass as attachment reuse.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_L2_PEER_ROOT"] != nil,
                "Requires isolated sftp-smoke fixture and relay counter checks"))
@MainActor
struct L2PeerTransferLiveTests {
    private func until(_ event: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !check() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out: " + event) }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func realBorrowedAndIndependentConnections() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_L2_PEER_ROOT"])
        // Retain /private/tmp for the daemon's physical transfer paths.
        let root = URL(fileURLWithPath: path)
        let settings = try DaemonSettings()
        try #require(root.lastPathComponent.hasPrefix("a2sf-") && root.deletingLastPathComponent().path == "/private/tmp")
        try #require(settings.directory.resolvingSymlinksInPath().path == root.appending(path: "profile").resolvingSymlinksInPath().path)
        try #require(settings.baseURL.host == "127.0.0.1")
        let service = Daemon(settings: settings)
        let health = try await service.prepare()
        await service.cancel()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == settings.directory.resolvingSymlinksInPath().path)
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.configureWorkRecovery(profile: settings.directory)
        workspace.start()
        defer { workspace.stop() }
        try await until("hosts") { workspace.available && workspace.hosts.count == 2 && workspace.eventStreamOnline }
        func checkpoint(_ name: String) async throws {
            try Data().write(to: root.appending(path: name))
            try await until("relay counter: " + name) { FileManager.default.fileExists(atPath: root.appending(path: name + ".ok").path) }
        }
        func ssh(_ name: String) async throws -> TerminalSession {
            workspace.openTerminal(for: name, newTab: true)
            let pane = try #require(workspace.terminal)
            try await until("ssh " + name) { pane.canUseFiles || pane.isClosed }
            try #require(pane.canUseFiles, "\(pane.error ?? "missing SSH attachment")")
            return pane
        }
        let first = try await ssh("a")
        let second = try await ssh("a")
        let other = try await ssh("b")
        let source = root.appending(path: "项目 files")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        workspace.openLocalTerminal(environmentID: "local", startDirectory: source.path)
        let local = try #require(workspace.terminal)
        try await until("local") { local.isLocalShell && local.isAttached }
        try #require(local.files.sessionID == nil)
        try #require(local.initialLocalDirectory?.path == source.path)
        local.files.loadLocalInitial(local.initialLocalDirectory)
        try await until("project directory") { local.files.local.isSettled(at: source.path) }
        let output = root.appending(path: "output")
        let name = "中文 data.bin"
        let content = Data([0, 1, 255, 3, 4])
        let empty = "empty"
        let slow = "cancel.dat"
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try content.write(to: source.appending(path: name))
        try Data().write(to: source.appending(path: empty))
        try Data(repeating: 42, count: 16 * 1024 * 1024).write(to: source.appending(path: slow))
        let a = root.appending(path: "a/remote")
        let b = root.appending(path: "b/remote")
        first.files.refresh(.remote)
        try await until("lender listing") { first.files.remote.settled }
        first.files.remote.selection = [Data("fixture-a.txt".utf8)]
        let selected = first.files.remote.selection
        let targets = LocalTerminalPeerTarget.choices(local, in: workspace)
        try #require(targets.compactMap { $0.loan?.pane } == [first.id, second.id, other.id])
        try await checkpoint("attached")

        func bindPeer(_ target: LocalTerminalPeerTarget) async throws -> LocalTerminalPeerBinding {
            LocalTerminalPeerBinding.select(target, session: local, workspace: workspace)
            let peer = try #require(local.files.localPeer)
            try await until("peer listing") { !peer.opening && !peer.files.remote.loading }
            try #require(peer.current && peer.files.remote.settled, "\(peer.issue ?? peer.files.remote.error ?? "missing listing")")
            return peer
        }
        func navigate(_ url: URL) async throws {
            local.files.navigate(.local, url.path)
            try await until("local listing") { local.files.local.isSettled(at: url.path) }
        }
        func preview(_ peer: LocalTerminalPeerBinding, _ side: FileSide, _ names: [String]) async throws -> DirectoryTransferPreview {
            let browser = side == .local ? local.files.local : peer.files.remote
            browser.selection = Set(names.map { Data($0.utf8) })
            peer.prepare(side)
            try await until("preview") { !peer.transferring }
            return try #require(peer.files.directoryPreview, "\(peer.issue ?? peer.files.status ?? "missing preview")")
        }
        func finish(_ peer: LocalTerminalPeerBinding, _ preview: DirectoryTransferPreview) async throws {
            peer.confirm(preview, choices: [:])
            try await until("transfer") {
                !peer.transferring && !peer.files.remote.loading && !local.files.local.loading
            }
            try #require(peer.files.task?.state == .finished, "\(peer.issue ?? peer.files.status ?? "missing task")")
        }

        let peer = try await bindPeer(targets[0])
        try #require(peer.files.sessionID == first.files.sessionID)
        try #require(peer.files.remote.path == a.path)
        try await navigate(source)
        let refused = try await preview(peer, .local, [name])
        local.files.local.filter = "data"
        peer.confirm(refused, choices: [:])
        try await until("changed selection") { !peer.transferring }
        #expect(peer.files.task == nil && !FileManager.default.fileExists(atPath: a.appending(path: name).path))
        local.files.local.filter = ""
        let upload = try await preview(peer, .local, [name, empty])
        workspace.tabs.activate(other)
        workspace.selected = "b"
        try await finish(peer, upload)
        #expect(try Data(contentsOf: a.appending(path: name)) == content)
        #expect(try Data(contentsOf: a.appending(path: empty)).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.appending(path: name).path))
        #expect(first.files.remote.selection == selected && first.files.task == nil)
        let conflict = try await preview(peer, .local, [name])
        try #require(conflict.conflicts.count == 1)
        try await finish(peer, conflict)
        try #require(peer.files.task?.skippedAll == true)
        #expect(try Data(contentsOf: a.appending(path: name)) == content)
        try await navigate(output)
        let download = try await preview(peer, .remote, [name, empty])
        try await finish(peer, download)
        #expect(try Data(contentsOf: output.appending(path: name)) == content)
        #expect(try Data(contentsOf: output.appending(path: empty)).isEmpty)

        try await navigate(source)
        let large = try await preview(peer, .local, [slow])
        peer.confirm(large, choices: [:])
        try await until("observable progress") { (peer.files.progress?.bytes ?? 0) > 0 || !peer.transferring }
        try #require(peer.transferring && first.files.running && local.files.transferring)
        print("Borrowed transfer progress", peer.files.progress?.bytes ?? 0)
        peer.cancel()
        try await until("cancel and destination refresh") { !peer.transferring && !peer.files.remote.loading }
        #expect(!FileManager.default.fileExists(atPath: a.appending(path: slow).path))
        #expect(peer.files.task?.state != .finished)
        let parkedID = try #require(peer.files.task?.id)
        let small = "while-paused.txt"
        try content.write(to: source.appending(path: small))
        try await navigate(source)
        let next = try await preview(peer, .local, [small])
        try #require(peer.parked.map(\.task.id) == [parkedID])
        try await finish(peer, next)
        #expect(try Data(contentsOf: a.appending(path: small)) == content)
        peer.restore(parkedID)
        try #require(peer.files.task?.id == parkedID && peer.files.canContinueDirectory)
        peer.resume(parkedID)
        try await until("resumed after another transfer") { !peer.transferring && !peer.files.remote.loading }
        try #require(peer.files.task?.state == .finished, "\(peer.issue ?? peer.files.status ?? "resume")")
        #expect(try Data(contentsOf: a.appending(path: slow)) == Data(contentsOf: source.appending(path: slow)))
        print("Verified parked 16 MiB transfer, intervening upload and byte-identical resume")
        peer.close()
        first.files.refresh(.remote)
        try await until("B remains live") { !first.files.remote.loading }
        try #require(first.canUseFiles && first.files.remote.error == nil)
        try await checkpoint("borrowed")

        let owned = try await bindPeer(try #require(targets.first { $0.loan == nil && $0.name == "b" }))
        try #require(owned.files.sessionID != other.files.sessionID && owned.files.remote.path == b.path)
        let ownUpload = try await preview(owned, .local, [name])
        try await finish(owned, ownUpload)
        #expect(try Data(contentsOf: b.appending(path: name)) == content)
        try FileManager.default.removeItem(at: output.appending(path: name))
        try await navigate(output)
        let ownDownload = try await preview(owned, .remote, [name])
        try await finish(owned, ownDownload)
        #expect(try Data(contentsOf: output.appending(path: name)) == content)
        try await checkpoint("owned")
        let original = try await bindPeer(targets[0])
        let pending = try await preview(original, .remote, ["fixture-a.txt"])
        first.close()
        workspace.openTerminal(for: "a", reopening: first)
        let replacement = try #require(workspace.terminal)
        try await until("new ssh") { replacement.canUseFiles }
        original.confirm(pending, choices: [:])
        try #require(!original.current && original.files.task == nil && original.files.directoryPreview == nil)
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: "fixture-a.txt").path))
        let again = try #require(LocalTerminalPeerTarget.choices(local, in: workspace).first { $0.loan?.pane == second.id })
        let approvalPeer = try await bindPeer(again)
        let approvalName = "approval-disconnect.bin"
        try content.write(to: source.appending(path: approvalName))
        try await navigate(source)
        let waiting = try await preview(approvalPeer, .local, [approvalName])
        approvalPeer.confirm(waiting, choices: [:])
        try await checkpoint("pending")
        let originalID = try #require(approvalPeer.files.task?.id)
        local.close()
        try await checkpoint("closed")
        try await until("cancel pending write") { !approvalPeer.transferring }
        try #require(approvalPeer.files.task?.id == originalID && approvalPeer.files.task?.state != .finished)
        #expect(!FileManager.default.fileExists(atPath: a.appending(path: approvalName).path))
        second.files.refresh(.remote)
        try await until("source closed") { !second.files.remote.loading }
        try #require(second.canUseFiles && second.files.remote.settled && second.files.remote.error == nil)
        try await checkpoint("disconnect")
    }
}
