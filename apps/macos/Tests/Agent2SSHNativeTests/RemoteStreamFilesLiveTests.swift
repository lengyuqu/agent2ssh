import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Native large file workflow over two real services")
struct RemoteStreamFilesLiveTests {
    private static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M6_FILES_FIXTURE"]

    @Test(.enabled(if: RemoteStreamFilesLiveTests.fixture != nil))
    func nativeServicePublishesResumedUploadAndDownload() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture), isDirectory: true)
        let local = Daemon(settings: try DaemonSettings())
        let health = try await local.prepare()
        let registry = try await #require(DaemonManagementCLI.bundled()).registry()
        let (remote, binding) = try await local.bindRemoteWorkflow(
            alias: "qa-peer", registry: registry.revision, revision: #require(health.revision))
        let revision = try #require(binding.health.revision)
        let extensions = try #require(binding.fileExtensions)
        #expect(extensions.contains(RemoteStreamFiles.capability))
        let inventory = RemoteWorkflowInventory(hosts: binding.hosts, routes: binding.routes)
        let expected = RemoteEditorRoutePayload(route: try #require(try inventory.hostRoutes()["poc"]))
        let socketSession = Daemon.session(requestTimeout: 15, resourceTimeout: 120)
        defer { socketSession.invalidateAndCancel() }
        let request = try await remote.terminalRequest(host: "poc", revision: revision)
        let socket = socketSession.webSocketTask(with: request)
        socket.resume()
        struct Connected: Decodable { let type: String; let terminalId: UUID }
        guard case .string(let control) = try await socket.receive() else {
            Issue.record("The selected service did not open a terminal")
            return
        }
        let connected = try Daemon.decode(Connected.self, from: Data(control.utf8))
        #expect(connected.type == "connected")
        let files = TerminalFileAPI(daemon: remote, revision: revision, terminal: connected.terminalId,
                                    capabilities: Set(extensions), remoteHost: "poc", expectedRoute: expected)
        #expect(files.supportsResume)
        let localDirectory = root.appending(path: "local/files")
        let peerDirectory = root.appending(path: "peer/files")
        let origin = localDirectory.appending(path: "native opaque source")
        let landed = peerDirectory.appending(path: "native uploaded 远端.bin")
        let received = localDirectory.appending(path: "native downloaded 远端.bin")
        let payload = Data(repeating: 0xa7, count: 17 * 1024 * 1024 + 153)
        try payload.write(to: origin)

        let upload = FileRequest(operation: .upload, path: landed.path, localPath: origin.path,
                                 transferId: UUID(), replace: false)
        let uploadReceipt = try await interruptAndContinue(files, upload, finalPath: landed)
        #expect(uploadReceipt.resumedFrom ?? 0 > 0)
        #expect((uploadReceipt.resumedFrom ?? 0) + (uploadReceipt.bytes ?? 0) == UInt64(payload.count))
        #expect(try Data(contentsOf: landed) == payload)
        #expect(!FileManager.default.fileExists(atPath: localDirectory.appending(path: landed.lastPathComponent).path))

        let download = FileRequest(operation: .download, path: landed.path, localPath: received.path,
                                   transferId: UUID(), replace: false)
        let downloadReceipt = try await interruptAndContinue(files, download, finalPath: received)
        #expect(downloadReceipt.resumedFrom ?? 0 > 0)
        #expect((downloadReceipt.resumedFrom ?? 0) + (downloadReceipt.bytes ?? 0) == UInt64(payload.count))
        #expect(try Data(contentsOf: received) == payload)
        print("PASS native upload resumed at \(uploadReceipt.resumedFrom ?? 0), download at \(downloadReceipt.resumedFrom ?? 0)")
    }

    private func interruptAndContinue(_ files: TerminalFileAPI, _ request: FileRequest,
                                      finalPath: URL) async throws -> FileResult {
        let id = try #require(request.transferId)
        let first = Task { try await files.run(request) }
        defer { first.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        var stoppedAt: UInt64 = 0
        while ContinuousClock.now < deadline {
            if let progress = try? await files.progress(id), progress.bytes > 0 {
                stoppedAt = progress.bytes
                try await files.cancel(id)
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(stoppedAt > 0)
        do {
            _ = try await first.value
            Issue.record("The interrupted attempt completed instead of pausing")
        } catch let error as DaemonError {
            #expect(error.status == 410)
        }
        #expect(!FileManager.default.fileExists(atPath: finalPath.path))
        let receipt = try await files.run(request)
        #expect(receipt.resumedFrom ?? 0 >= stoppedAt)
        return receipt
    }
}
