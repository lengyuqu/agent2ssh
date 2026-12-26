import Foundation
import Testing
@testable import Agent2SSHNative

/// The live harness starts this same client in two separate processes and uses
/// the actual remote-workflow proxy, held SSH terminal and OpenSSH SFTP server.
@Suite struct StreamRecoveryLiveTests {
    private struct Fixture: Decodable, Sendable {
        let phase: String
        let endpoint: URL
        let token: String
        let profile: URL
        let localPath: String
        let remotePath: String
        let route: RemoteEditorRoutePayload
        let id: UUID
        let upload: Bool
        let offset: UInt64
        let trace: URL
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["M8_02_MODEL_FIXTURE"] != nil))
    func liveClient() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["M8_02_MODEL_FIXTURE"])
        let fixture = try Daemon.decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let scope = StreamRecoveryScope(profile: fixture.profile, service: String(repeating: "a", count: 64))
        let streams = RemoteStreamFiles()
        _ = FileManager.default.createFile(atPath: fixture.trace.path, contents: nil)
        let tracer = try FileHandle(forWritingTo: fixture.trace)
        defer { try? tracer.close() }

        let exchange: RemoteStreamFiles.Exchange = { request in
            let offset = request.offset.map(String.init) ?? "-"
            try tracer.write(contentsOf: Data("\(request.operation.rawValue) \(offset)\n".utf8))
            try tracer.synchronize()
            if fixture.phase == "interrupt",
               request.operation == .uploadChunk || request.operation == .downloadChunk,
               request.offset == fixture.offset {
                try tracer.write(contentsOf: Data("ready-for-sigkill\n".utf8))
                try tracer.synchronize()
                try await Task.sleep(for: .seconds(90))
                throw CancellationError()
            }

            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            var http = URLRequest(url: fixture.endpoint)
            http.httpMethod = "POST"
            http.setValue("application/json", forHTTPHeaderField: "Content-Type")
            http.setValue("Bearer " + fixture.token, forHTTPHeaderField: "Authorization")
            http.httpBody = try encoder.encode(request)
            let (data, raw) = try await URLSession.shared.data(for: http)
            let status = try #require(raw as? HTTPURLResponse).statusCode
            guard status == 200 else {
                let message = String(decoding: data, as: UTF8.self)
                throw DaemonError(message: "HTTP \(status): \(message)", status: status, kind: .response)
            }
            return try Daemon.decode(RemoteStreamFiles.Reply.self, from: data)
        }

        if fixture.phase == "interrupt" {
            let request = FileRequest(operation: fixture.upload ? .upload : .download,
                                      path: fixture.remotePath, localPath: fixture.localPath,
                                      transferId: fixture.id, replace: false)
            _ = try await streams.run(request, route: fixture.route, scope: scope, exchange: exchange)
            Issue.record("the fixture completed without being interrupted")
        } else {
            let saved = try #require(scope.disk.scan().records.first { $0.id == fixture.id })
            #expect(saved.confirmed.offset == fixture.offset)
            let inspection = try await streams.inspect(saved, route: fixture.route, scope: scope, exchange: exchange)
            #expect(inspection.canResume && !inspection.finished && inspection.bytes == fixture.offset)
            let result = try await streams.run(saved.request, route: fixture.route, scope: scope,
                                               restoring: saved, exchange: exchange)
            #expect(result.ok && result.resumedFrom == fixture.offset)
            #expect(result.bytes == inspection.total - fixture.offset)
            #expect(try scope.disk.scan().records.isEmpty)
        }
    }
}
