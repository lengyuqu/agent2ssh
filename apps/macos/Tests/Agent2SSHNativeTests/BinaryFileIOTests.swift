import Foundation
import Testing
@testable import Agent2SSHNative

struct BinaryFileIOTests {
    private func target() throws -> RemoteEditorTarget {
        let host = Agent2SSHNative.Host(name: "a", host: "127.0.0.1", user: "fixture", port: 2222, keyPath: nil)
        let route = try #require(SharedHostRoute(alias: host.name, hosts: [host], proxies: []))
        return RemoteEditorTarget(paneID: UUID(), attachmentID: nil, originTitle: host.name, host: host.name,
                                  path: "/tmp/空 格.bin", name: "空 格.bin", revision: UUID(), route: route)
    }

    @Test func base64PreservesBinaryBytesAndRejectsBrokenOrOversizedInput() throws {
        let value = try BinaryFileContent(base64: "AP8A\r\nCg==")
        #expect(value.bytes == Data([0, 255, 0, 10]))
        for bad in ["", " ", "??==", "YQ==%", "AA=A", "a", "Zh=="] {
            #expect(throws: DaemonError.self) { try BinaryFileContent(base64: bad) }
        }
        #expect(throws: DaemonError.self) {
            try BinaryFileContent(bytes: Data(count: RemoteEditorLimits.maxBytes + 1))
        }
    }

    @Test func createOmitsDigestAndAppendChecksCombinedContentAndExactRoute() throws {
        let file = try target()
        let before = try BinaryFileContent(bytes: Data([0, 1]))
        let extra = try BinaryFileContent(bytes: Data([2, 255]))
        let snapshot = BinaryFileSnapshot(target: file, content: before)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let create = BinaryFileWrite.create(file)
        let encoded = try encoder.encode(create.request(extra))
        let body = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(body["expected_sha256"] == nil)
        #expect(body["expected_route"] != nil)
        #expect(body["content_base64"] as? String == "Av8=")
        let replace = BinaryFileWrite.replace(snapshot)
        #expect(replace.request(extra).expectedSha256 == before.sha256)
        #expect(!replace.request(extra).append)
        let append = BinaryFileWrite.append(snapshot)
        #expect(append.request(extra).append && append.request(extra).verify)
        let expected = try append.finalContent(extra)
        #expect(expected.bytes == Data([0, 1, 2, 255]))
        let receipt = RemoteSFTPWriteWire(path: file.path, size: 4, sha256: expected.sha256,
                                          replaced: true, verified: true, verificationError: nil)
        #expect(append.accepts(receipt, expected: expected))
        #expect(!append.accepts(receipt, expected: extra))
        #expect(!create.accepts(receipt, expected: expected))
        let full = try BinaryFileContent(bytes: Data(count: RemoteEditorLimits.maxBytes))
        #expect(throws: DaemonError.self) { try append.finalContent(full) }
    }
}
