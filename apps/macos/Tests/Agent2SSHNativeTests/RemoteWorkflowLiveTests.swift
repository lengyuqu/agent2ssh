import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Native remote workflow with two isolated daemons")
struct RemoteWorkflowLiveTests {
    private static let fixture = ProcessInfo.processInfo.environment["AGENT2SSH_M5_05_FIXTURE"]

    @Test(.enabled(if: RemoteWorkflowLiveTests.fixture != nil))
    func nativeClientUsesTheSelectedInstanceForTerminalFilesAndExecution() async throws {
        let root = URL(fileURLWithPath: try #require(Self.fixture), isDirectory: true)
        let settings = try DaemonSettings()
        let cli = try #require(DaemonManagementCLI.bundled())
        let local = Daemon(settings: settings)
        let health = try await local.prepare()
        let localRevision = try #require(health.revision)
        let localHosts = try await local.get([Agent2SSHNative.Host].self, "/hosts", revision: localRevision)
        let registry = try await cli.registry()
        let (remote, binding) = try await local.bindRemoteWorkflow(alias: "qa-peer",
                                                                  registry: registry.revision,
                                                                  revision: localRevision)
        let revision = try #require(binding.health.revision)
        #expect(binding.terminal && binding.files)
        #expect(health.instanceId != binding.health.instanceId)
        for host in binding.hosts {
            #expect(localHosts.first(where: { $0.name == host.name })?.port != host.port)
        }
        let inventory = try await remote.get(RemoteWorkflowInventory.self, "/access", revision: revision)
        let routes = try inventory.hostRoutes()
        let terminal = try await remote.terminalRequest(host: "poc", revision: revision)
        let socketSession = Daemon.session(requestTimeout: 12, resourceTimeout: 20)
        defer { socketSession.invalidateAndCancel() }
        let socket = socketSession.webSocketTask(with: terminal)
        socket.resume()
        let announcement = try await socket.receive()
        guard case .string(let control) = announcement else {
            Issue.record("Missing terminal announcement")
            return
        }
        struct Connected: Decodable { let type: String; let terminalId: UUID }
        let connected = try Daemon.decode(Connected.self, from: Data(control.utf8))
        #expect(connected.type == "connected")
        try await socket.send(.data(Data("echo native-pty >> events; cat service.txt\r".utf8)))
        let peer = root.appending(path: "peer/files")
        let events = peer.appending(path: "events")
        for _ in 0..<30 {
            if (try? String(contentsOf: events, encoding: .utf8)) == "native-pty\n" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try String(contentsOf: events, encoding: .utf8) == "native-pty\n")

        let files = TerminalFileAPI(daemon: remote, revision: revision, terminal: connected.terminalId,
                                    capabilities: ["sftp.terminal"], remoteHost: "poc")
        let listing = try await files.list(".")
        #expect(listing.path == peer.path)
        #expect(listing.entries.contains { $0.name == "bytes 远程.bin" })
        let target = root.appending(path: "received.bin")
        let copied = try await files.run(FileRequest(operation: .download,
                                                       path: peer.appending(path: "bytes 远程.bin").path,
                                                       localPath: target.path, transferId: UUID()))
        let bytes = try Data(contentsOf: target)
        #expect(bytes == (try Data(contentsOf: peer.appending(path: "bytes 远程.bin"))))
        #expect(copied.bytes == UInt64(bytes.count))
        let uploaded = try await files.run(FileRequest(operation: .upload,
                                                         path: peer.appending(path: "native-upload.bin").path,
                                                         localPath: target.path, transferId: UUID()))
        #expect(uploaded.bytes == UInt64(bytes.count))
        #expect(try Data(contentsOf: peer.appending(path: "native-upload.bin")) == bytes)

        let names = ["poc", "poc-b"]
        let expected = try names.map { name in RemoteEditorRoutePayload(route: try #require(routes[name])) }
        let preview = try await remote.post(ExecPreview.self, "/exec/preview",
                                           body: ExecPreviewRequest(host: "poc", command: "cat service.txt"),
                                           revision: revision)
        #expect(preview.targets.map(\.host) == ["poc"])
        let batch = ExecMultiRequest(hosts: names, command: "echo native-batch >> events; cat service.txt",
                                     strictPreflight: true, grouped: true, expectedRoutes: expected)
        let result = try await remote.post(ExecMultiBatchResult.self, "/exec-multi", body: batch,
                                           revision: revision, timeout: 12)
        #expect(Set(result.results.map(\.host)) == Set(names))
        #expect(result.results.allSatisfy { $0.result?.stdout == "peer\n" })
        let localEvents = root.appending(path: "local/files/events")
        #expect(!FileManager.default.fileExists(atPath: localEvents.path))
        let commandCount = try String(contentsOf: events, encoding: .utf8)
            .split(separator: "\n").filter { $0 == "native-batch" }.count
        #expect(commandCount == 2)
        let submitted = try await remote.post(SharedTask.self, "/tasks",
                                              body: ExecutionRequest(host: "poc", command: "cat service.txt",
                                                                     requestId: UUID().uuidString,
                                                                     expectedRoute: expected[0]),
                                              revision: revision)
        #expect(submitted.source == "native-remote")
        for _ in 0..<30 {
            let current = try await remote.get(SharedTask.self, "/tasks/\(submitted.id)", revision: revision)
            if current.finished {
                #expect(current.status == "succeeded")
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let observed = try await remote.get(SharedTaskList.self, "/tasks", revision: revision)
        #expect(observed.tasks.contains { $0.id == submitted.id && $0.finished })
    }
}
