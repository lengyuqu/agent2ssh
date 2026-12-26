import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Remote workflow routes and local file bytes")
struct RemoteWorkflowTests {
    @Test func terminalFilePayloadKeepsMacPathLocalAndPreservesBytes() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "local bytes")
        let bytes = Data([0, 255, 10, 128, 250])
        try bytes.write(to: source)
        let request = FileRequest(operation: .upload, path: "/remote/blob", localPath: source.path,
                                  transferId: UUID(), replace: false)
        let transfer = try await RemoteClientFile(request)
        let json = try JSONEncoder().encode(transfer.payload)
        let message = String(decoding: json, as: UTF8.self)
        #expect(!message.contains(source.path))
        #expect(Data(base64Encoded: try #require(transfer.payload.contentBase64)) == bytes)
        let receipt = try await transfer.finish(.init(ok: true, bytes: 5, contentBase64: nil))
        #expect(receipt.bytes == 5)
    }

    @Test func downloadChecksLengthAndRefusesConcurrentDestinationChanges() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "download bytes")
        let download = FileRequest(operation: .download, path: "/remote/blob", localPath: target.path,
                                   transferId: UUID(), replace: false)
        let transfer = try await RemoteClientFile(download)
        let bytes = Data([0, 255, 253])
        await #expect(throws: DaemonError.self) {
            _ = try await transfer.finish(.init(ok: true, bytes: 1, contentBase64: bytes.base64EncodedString()))
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        try Data("new destination".utf8).write(to: target)
        await #expect(throws: DaemonError.self) {
            _ = try await transfer.finish(.init(ok: true, bytes: 3, contentBase64: bytes.base64EncodedString()))
        }
        #expect(try Data(contentsOf: target) == Data("new destination".utf8))
        var replacement = download
        replacement.replace = true
        let confirmed = try await RemoteClientFile(replacement)
        _ = try await confirmed.finish(.init(ok: true, bytes: 3, contentBase64: bytes.base64EncodedString()))
        #expect(try Data(contentsOf: target) == bytes)
    }

    @Test func inventoryFreezesTheSelectedHostsCompleteRemoteRoute() throws {
        let data = Data(#"""
        {"hosts":[{"name":"target","host":"remote.example","jump_host":"jump","proxy_id":"proxy"}],
         "routes":[{"host":"target","profiles":[
           {"name":"target","host":"remote.example","jump_host":"jump","proxy_id":"proxy"},
           {"name":"jump","host":"jump.example","user":"fixture"}],
           "proxies":[{"id":"proxy","name":"proxy","protocol":"http","host":"proxy.example","port":8080}]}]}
        """#.utf8)
        let routes = try Daemon.decode(RemoteWorkflowInventory.self, from: data).hostRoutes()
        let route = try #require(routes["target"])
        #expect(route.profiles.map(\.name) == ["target", "jump"])
        #expect(route.proxies.map(\.host) == ["proxy.example"])
        #expect(routes["jump"] == nil)
        let payload = RemoteEditorRoutePayload(route: route)
        #expect(payload.proxies.first?.port == 8080)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "a2s-workflow-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}
