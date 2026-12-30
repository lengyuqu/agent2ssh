import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct L2PeerTransferTests {
    private let capabilities: Set<String> = ["sftp.terminal", "sftp.terminal.directory_copy", "sftp.browser.attach"]

    private func fixture() throws -> (Workspace, TerminalSession, TerminalSession, TerminalSession) {
        let daemon = Daemon(settings: try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": NSTemporaryDirectory(), "AGENT2SSH_DAEMON_ADDR": "127.0.0.1:50123"
        ]))
        let workspace = Workspace()
        let host = Host(name: "local", host: "127.0.0.1")
        workspace.seedForTest(hosts: [host, Host(name: "b", host: "127.0.0.2")], capabilities: capabilities)
        let revision = try #require(workspace.hostRevision)
        let local = try #require(workspace.tabs.openLocal())
        local.handleControl("""
            {"type":"connected","target_kind":"local","host":"local","shell":"sh","terminal_id":"\(UUID())"}
            """, daemon: daemon, revision: revision, capabilities: capabilities)
        let first = workspace.tabs.insert(host)
        let second = workspace.tabs.insert(host)
        for pane in [first, second] {
            pane.recoveryRouteDigest = workspace.sharedHostRoute(host.name).map(FileDraftRecord.routeSHA256)
            pane.handleControl("""
                {"type":"connected","fingerprint_sha256":"fixture","terminal_id":"\(UUID())"}
                """, daemon: daemon, revision: revision, capabilities: capabilities)
        }
        return (workspace, local, first, second)
    }

    @Test func sameAliasIsTypedAndTwoAttachmentsCannotReplaceEachOther() throws {
        let (workspace, local, first, second) = try fixture()
        defer { workspace.tabs.endAll() }
        let targets = LocalTerminalPeerTarget.choices(local, in: workspace)
        #expect(targets.compactMap { $0.loan?.pane } == [first.id, second.id])
        #expect(targets.filter { $0.loan == nil }.map(\.name) == ["local", "b"])
        #expect(Set(targets.map(\.id)).count == 4)
        #expect(LocalTerminalPeerTarget.choices(first, in: workspace).isEmpty)
        #expect(local.files.sessionID == nil)
        let original = try #require(targets.first { $0.loan?.pane == first.id })
        workspace.tabs.activate(second)
        workspace.selected = "b"
        #expect(original.resolve(local, in: workspace)?.host.name == "local")
        #expect(original.resolve(local, in: Workspace()) == nil)
        first.close()
        let replacement = workspace.tabs.insert(workspace.hosts[0], reopening: first)
        #expect(replacement.number == first.number)
        #expect(original.resolve(local, in: workspace) == nil)
        #expect(second.canUseFiles)
        #expect(LocalTerminalPeerTarget.choices(local, in: workspace).compactMap { $0.loan?.pane } == [second.id])
    }

    @Test func staleMenuActionKeepsTheCurrentPeerAndItsListing() async throws {
        let (workspace, local, first, second) = try fixture()
        defer { workspace.tabs.endAll() }
        let targets = LocalTerminalPeerTarget.choices(local, in: workspace)
        let original = try #require(targets.first { $0.loan?.pane == first.id })
        let stale = try #require(targets.first { $0.loan?.pane == second.id })
        let peer = LocalTerminalPeerBinding(original, session: local, workspace: workspace)
        local.files.localPeer = peer
        let api = PeerProbe(revision: original.revision, terminal: try #require(first.files.sessionID))
        try peer.bind(api, hostKey: "fixture")
        while peer.files.remote.loading { await Task.yield() }
        #expect(peer.current && peer.files.remote.settled)
        second.close()
        LocalTerminalPeerBinding.select(stale, session: local, workspace: workspace)
        #expect(local.files.localPeer === peer)
        #expect(!peer.closed && peer.current && peer.files.remote.settled)
        #expect(workspace.actionError != nil)
    }

    @Test func invalidatedServiceAndRouteRejectBothKinds() throws {
        let (workspace, local, first, _) = try fixture()
        defer { workspace.tabs.endAll() }
        let targets = LocalTerminalPeerTarget.choices(local, in: workspace)
        first.recoveryRouteDigest = "changed"
        #expect(targets.first { $0.loan?.pane == first.id }?.resolve(local, in: workspace) == nil)
        workspace.seedForTest(hosts: workspace.hosts, capabilities: capabilities)
        #expect(targets.allSatisfy { $0.resolve(local, in: workspace) == nil })
        workspace.seedForTest(hosts: [], capabilities: capabilities)
        #expect(LocalTerminalPeerTarget.choices(local, in: workspace).isEmpty)
    }

    @Test func twoListingsAndExactSelectionAreRequiredForBothDirections() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "空 文件"
        try Data().write(to: directory.appending(path: name))
        let local = FileBrowser(path: directory.path)
        let remote = FileBrowser(path: "/remote")
        local.load(directory.path) { try LocalFiles.list($0) }
        while local.loading { await Task.yield() }
        local.selection = [Data(name.utf8)]
        #expect(LocalTerminalPeerIntent(.local, local: local, remote: remote) == nil)
        remote.load("/remote") { FileListing(path: $0, entries: local.entries) }
        while remote.loading { await Task.yield() }
        remote.selection = local.selection
        let upload = try #require(LocalTerminalPeerIntent(.local, local: local, remote: remote))
        let download = try #require(LocalTerminalPeerIntent(.remote, local: local, remote: remote))
        #expect(upload.plan.destination == download.plan.source && upload.plan.source == download.plan.destination)
        #expect(upload.plan.entries.first?.size == 0)
        local.filter = "空"
        #expect(!upload.matches(local: local, remote: remote))
        local.filter = ""
        remote.selection = []
        #expect(!download.matches(local: local, remote: remote))
        remote.selection = local.selection
        remote.draft = "/other"
        #expect(!upload.matches(local: local, remote: remote))
        remote.draft = "/remote"
        remote.load("/failed") { _ in throw CancellationError() }
        while remote.loading { await Task.yield() }
        #expect(!download.matches(local: local, remote: remote))
    }

    @Test func previewUsesOnlyBorrowedIdentityAndClosingBorrowerLeavesLenderAlone() async throws {
        let (workspace, local, first, _) = try fixture()
        defer { workspace.tabs.endAll() }
        let target = try #require(LocalTerminalPeerTarget.choices(local, in: workspace).first)
        let id = try #require(first.files.sessionID)
        let api = PeerProbe(revision: target.revision, terminal: id)
        let peer = LocalTerminalPeerBinding(target, session: local, workspace: workspace)
        local.files.localPeer = peer
        #expect(throws: DirectoryQueueIssue.self) {
            try peer.bind(PeerProbe(revision: target.revision, terminal: target.sourceTerminal), hostKey: "fixture")
        }
        try peer.bind(api, hostKey: "fixture")
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: root.appending(path: "source"))
        local.files.navigate(.local, root.path)
        while local.files.local.loading || peer.files.remote.loading { await Task.yield() }
        local.files.local.selection = [Data("source".utf8)]
        first.files.remote.draft = "/other draft"
        local.files.showsLocalPeer = true
        workspace.tabs.activate(local)
        let source = try #require(local.files.local.selectedFile)
        let stale = try #require(peer.beginDrag(.local, entry: source))
        peer.files.remote.draft = "/new target"
        peer.finishDrag(.local, id: stale)
        #expect(peer.files.directoryPreview == nil && !peer.transferring)
        peer.files.remote.returnToListedDirectory()
        let cancelled = try #require(peer.beginDrag(.local, entry: source))
        #expect(peer.dropID(on: .remote) == cancelled && peer.dropID(on: .local) == nil)
        peer.cancelDrag(cancelled)
        #expect(peer.dropID(on: .remote) == nil)
        let fresh = try #require(peer.beginDrag(.local, entry: source))
        peer.cancelDrag(cancelled)
        peer.finishDrag(.local, id: stale)
        #expect(!peer.transferring)
        peer.finishDrag(.local, id: fresh)
        #expect(first.files.running && local.files.transferring)
        await peer.files.waitForWorkForTest()
        let preview = try #require(peer.files.directoryPreview)
        #expect(preview.terminal == id && preview.plan.destination == "/remote")
        #expect(preview.singleFile?.name == "source" && preview.singleFile?.size == 1)
        #expect(!first.files.running && !local.files.transferring)
        #expect(first.files.remote.draft == "/other draft" && first.files.task == nil)
        #expect(local.files.sessionID == nil)
        local.close()
        peer.confirm(preview, choices: [:])
        #expect(peer.closed && peer.files.task == nil && peer.files.directoryPreview == nil)
        #expect(first.files.sessionID == id && first.files.connected)
        #expect(await api.writes == 0)
    }
}

private actor PeerProbe: TerminalFileTransport {
    nonisolated let revision: UUID
    nonisolated let terminal: UUID
    nonisolated let capabilities: Set<String> = ["sftp.terminal.directory_copy"]
    nonisolated let supportsPreview = false
    nonisolated let supportsResume = true
    private(set) var writes = 0
    init(revision: UUID, terminal: UUID) {
        self.revision = revision
        self.terminal = terminal
    }
    func list(_ path: String) async throws -> FileListing { FileListing(path: "/remote", entries: []) }
    func run(_ request: FileRequest) async throws -> FileResult { writes += 1; throw CancellationError() }
    func read(_ path: String, maxBytes: UInt64) async throws -> FileReadResult { throw CancellationError() }
    func progress(_ id: UUID) async throws -> FileProgress { throw CancellationError() }
    func cancel(_ id: UUID) async throws {}
}
