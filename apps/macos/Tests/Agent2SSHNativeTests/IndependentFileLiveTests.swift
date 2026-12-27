import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct IndependentFileLiveTests {
    private nonisolated static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M10_02_FIXTURE"]

    @Test(.enabled(if: IndependentFileLiveTests.fixture != nil))
    func filePaneUsesSelectedDaemonWithoutPTYAndRejectsExpiredTargets() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture))
        try #require(root.path.hasPrefix("/private/tmp/a5-"))
        let localRoot = root.appending(path: "local/files")
        let peerRoot = root.appending(path: "peer/files")
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        try await independentFilesUntil { workspace.available && workspace.sharedHostRoute("poc") != nil }
        let localPane = try await remotePane(workspace, path: localRoot.path)
        try await select("service.txt", in: localPane)
        #expect(localPane.preview.content == .text("local\n"))
        let verifiedLocal = try #require(localPane.endpoint?.route)

        let registry = try await #require(DaemonManagementCLI.bundled()).registry()
        let remote = try await workspace.remoteWorkspace(alias: "qa-peer", registry: registry.revision)
        defer { remote.stop() }
        let remotePane = try await remotePane(remote, path: peerRoot.path)
        try await select("service.txt", in: remotePane)
        #expect(remotePane.preview.content == .text("peer\n"))
        #expect(remotePane.endpoint?.route?.host.port != verifiedLocal.host.port)
        #expect(workspace.tabs.live.isEmpty && remote.tabs.live.isEmpty)

        await localPane.perform(try #require(localPane.prepareChange(.mkdir)), name: "local-created")
        try await checkListing(localPane, expected: "local-created")
        #expect(FileManager.default.fileExists(atPath: localRoot.appending(path: "local-created").path))
        #expect(!FileManager.default.fileExists(atPath: peerRoot.appending(path: "local-created").path))
        await remotePane.perform(try #require(remotePane.prepareChange(.mkdir)), name: "peer-created")
        try await checkListing(remotePane, expected: "peer-created")
        remotePane.browser.selection = [Data("peer-created".utf8)]
        await remotePane.perform(try #require(remotePane.prepareChange(.rename)), name: "peer-renamed")
        try await checkListing(remotePane, expected: "peer-renamed")
        #expect(FileManager.default.fileExists(atPath: peerRoot.appending(path: "peer-renamed").path))
        #expect(!FileManager.default.fileExists(atPath: localRoot.appending(path: "peer-renamed").path))

        remotePane.browser.selection = [Data("approval-reject.txt".utf8)]
        let reject = try #require(remotePane.prepareChange(.delete))
        await remotePane.perform(reject)
        try await independentFilesUntil { !remotePane.browser.loading }
        #expect(remotePane.error?.localizedCaseInsensitiveContains("reject") == true,
                "Unexpected rejection: \(remotePane.error ?? "")")
        #expect(FileManager.default.fileExists(atPath: peerRoot.appending(path: "approval-reject.txt").path))
        remotePane.browser.selection = [Data("approval-allow.txt".utf8)]
        await remotePane.perform(try #require(remotePane.prepareChange(.delete)))
        try await independentFilesUntil { !remotePane.browser.loading }
        #expect(remotePane.error == nil, "\(remotePane.error ?? "")")
        #expect(!FileManager.default.fileExists(atPath: peerRoot.appending(path: "approval-allow.txt").path))
        #expect(workspace.tabs.live.isEmpty && remote.tabs.live.isEmpty)

        try await existingTerminalContinues(workspace, pane: localPane, root: localRoot)

        remotePane.browser.selection = [Data("peer-renamed".utf8)]
        let stale = try #require(remotePane.prepareChange(.rename))
        try "# Remove only the synthetic registration\n".write(
            to: root.appending(path: "local/profile/remotes.toml"), atomically: true, encoding: .utf8)
        await remotePane.perform(stale, name: "must-not-exist")
        #expect(remotePane.error?.contains("Remote service registration changed") == true && remotePane.error?.contains("409") == true, "\(remotePane.error ?? "")")
        #expect(FileManager.default.fileExists(atPath: peerRoot.appending(path: "peer-renamed").path))
        #expect(!FileManager.default.fileExists(atPath: peerRoot.appending(path: "must-not-exist").path))
    }

    private func remotePane(_ workspace: Workspace, path: String) async throws -> IndependentFilePaneModel {
        let pane = IndependentFilePaneModel(workspace: workspace)
        pane.select(.host("poc"))
        pane.navigate(to: path)
        try await independentFilesUntil { !pane.browser.loading }
        try #require(pane.currentLocation != nil, "\(pane.error ?? pane.browser.error ?? "")")
        return pane
    }

    private func select(_ name: String, in pane: IndependentFilePaneModel) async throws {
        pane.browser.selection = [Data(name.utf8)]
        try #require(pane.canPreviewFile)
        pane.openPreview()
        try await independentFilesUntil { !pane.preview.loading }
    }

    private func checkListing(_ pane: IndependentFilePaneModel, expected name: String) async throws {
        try await independentFilesUntil { !pane.browser.loading }
        try #require(pane.error == nil, "\(pane.error ?? "")")
        try #require(pane.browser.visible.contains { $0.name == name }, "Missing \(name)")
    }

    private func existingTerminalContinues(_ workspace: Workspace, pane: IndependentFilePaneModel, root: URL) async throws {
        let (daemon, revision) = try workspace.managementService(true, revision: workspace.hostRevision)
        let session = Daemon.session(requestTimeout: 10, resourceTimeout: 30)
        defer { session.invalidateAndCancel() }
        let request = try await daemon.terminalRequest(host: "poc", revision: revision)
        let socket = session.webSocketTask(with: request)
        socket.resume()
        struct Connected: Decodable { let type: String; let terminalId: UUID }
        guard case let .string(frame) = try await socket.receive() else {
            Issue.record("The fixture did not open its terminal")
            return
        }
        let connected = try Daemon.decode(Connected.self, from: Data(frame.utf8))
        try #require(connected.type == "connected")
        try await socket.send(.data(Data("export M10_02_KEEP=alive\r".utf8)))

        await pane.perform(try #require(pane.prepareChange(.mkdir)), name: "with-terminal-open")
        try await checkListing(pane, expected: "with-terminal-open")
        try await socket.send(.data(Data("printf '%s' \"$M10_02_KEEP\" > session-state\r".utf8)))
        let marker = root.appending(path: "session-state")
        try await independentFilesUntil { (try? String(contentsOf: marker, encoding: .utf8)) == "alive" }
        socket.cancel(with: .normalClosure, reason: nil)
    }
}
