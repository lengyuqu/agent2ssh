import Foundation
import Testing
@testable import Agent2SSHNative

@Suite("Remote streaming files")
struct RemoteStreamFilesTests {
    private let expectedRoute = RemoteEditorRoutePayload(route: SharedHostRoute(
        alias: "peer", hosts: [Host(name: "peer", host: "127.0.0.1")], proxies: []
    )!)

    @Test func uploadResumesAtAcknowledgedBytesAfterLostReply() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "private Mac source")
        let data = Data(repeating: 0xe4, count: 16 * 1024 * 1024 + 37)
        try data.write(to: path)
        let transfer = FileRequest(operation: .upload, path: "/peer/destination", localPath: path.path,
                                   transferId: UUID(), replace: false)
        let peer = SimulatedStream(contents: data, privatePath: path.path, loseSecondPage: true)
        let client = RemoteStreamFiles()
        let exchange: RemoteStreamFiles.Exchange = { try await peer.exchange($0) }
        do {
            _ = try await client.run(transfer, route: expectedRoute, exchange: exchange)
            Issue.record("The lost reply should require verification")
        } catch let error as DaemonError {
            #expect(error.kind == .resultUnknown)
        }
        if case .staged = try await client.verify(try #require(transfer.transferId), exchange: exchange) {}
        else { Issue.record("The staged file should be available to resume") }
        let receipt = try await client.run(transfer, route: expectedRoute, exchange: exchange)
        let confirmed = UInt64(RemoteStreamFiles.pageSize * 2)
        #expect(receipt.resumedFrom == confirmed)
        #expect(receipt.bytes == UInt64(data.count) - confirmed)
        #expect(await peer.offsets == stride(from: 0, to: data.count, by: RemoteStreamFiles.pageSize).map(UInt64.init))
    }

    @Test func downloadPublishesCompleteBytesAndRefusesAChangedDestination() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let dest = folder.appending(path: "private Mac download")
        let data = Data(repeating: 0x9a, count: RemoteStreamFiles.pageSize * 2 + 87)
        let request = FileRequest(operation: .download, path: "/peer/source", localPath: dest.path,
                                  transferId: UUID(), replace: false)
        let peer = SimulatedStream(contents: data, privatePath: dest.path)
        let client = RemoteStreamFiles()
        let result = try await client.run(request, route: expectedRoute) { try await peer.exchange($0) }
        #expect(result.bytes == UInt64(data.count))
        #expect(try Data(contentsOf: dest) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [dest.lastPathComponent])

        let external = Data("a separate edit after the transfer started".utf8)
        let racing = SimulatedStream(contents: data, privatePath: dest.path, onFinish: {
            try external.write(to: dest, options: .atomic)
        })
        var replacement = request
        replacement.replace = true
        replacement.transferId = UUID()
        await #expect(throws: DaemonError.self) {
            _ = try await client.run(replacement, route: expectedRoute) { try await racing.exchange($0) }
        }
        #expect(try Data(contentsOf: dest) == external)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}

private actor SimulatedStream {
    let contents: Data
    let privatePath: String
    let loseSecondPage: Bool
    let onFinish: @Sendable () throws -> Void
    private(set) var offsets: [UInt64] = []
    private var cursor: UInt64 = 0
    private var finished = false

    init(contents: Data, privatePath: String, loseSecondPage: Bool = false,
         onFinish: @escaping @Sendable () throws -> Void = {}) {
        self.contents = contents
        self.privatePath = privatePath
        self.loseSecondPage = loseSecondPage
        self.onFinish = onFinish
    }

    func exchange(_ request: RemoteStreamFiles.Request) throws -> RemoteStreamFiles.Reply {
        let wire = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        #expect(!wire.contains(privatePath))
        switch request.operation {
        case .begin, .status, .verify, .pause, .resume:
            return reply()
        case .recover:
            Issue.record("The attachment-only client should use the legacy resume operation")
            return reply()
        case .uploadChunk:
            let offset = try #require(request.offset)
            let encoded = try #require(request.contentBase64)
            let data = try #require(Data(base64Encoded: encoded))
            #expect(offset == cursor)
            #expect(data.count <= RemoteStreamFiles.pageSize)
            #expect(data == contents[Int(offset)..<(Int(offset) + data.count)])
            offsets.append(offset)
            cursor += UInt64(data.count)
            if loseSecondPage, offsets.count == 2 {
                throw DaemonError(message: "fixture dropped acknowledged response", kind: .resultUnknown)
            }
            return reply()
        case .downloadChunk:
            let offset = try #require(request.offset)
            #expect(offset == cursor)
            let end = min(contents.count, Int(offset) + RemoteStreamFiles.pageSize)
            let page = contents[Int(offset)..<end]
            offsets.append(offset)
            cursor = UInt64(end)
            return reply(data: page, offset: offset)
        case .finish:
            if let sha256 = request.sha256 {
                #expect(sha256 == RemoteTextEncoding.sha256Hex(contents))
            }
            try onFinish()
            finished = true
            return reply()
        }
    }

    private func reply(data: Data? = nil, offset: UInt64? = nil) -> RemoteStreamFiles.Reply {
        .init(ok: true, status: finished ? .finished : .staged, bytes: cursor, total: UInt64(contents.count),
              resumedFrom: cursor, offset: offset, nextOffset: data == nil ? nil : cursor,
              contentBase64: data?.base64EncodedString(), sha256: data.map(RemoteTextEncoding.sha256Hex),
              recoverable: nil)
    }
}
