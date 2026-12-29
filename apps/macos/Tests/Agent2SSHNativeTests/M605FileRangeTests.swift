import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct M605FileRangeTests {
    @Test func modernCapabilitiesExposeNavigationAndInvalidatePreviewOnServiceChange() async throws {
        let host = Host(name: "alpha", host: "127.0.0.1", user: "tester", port: 22)
        let workspace = Workspace()
        workspace.seedForTest(hosts: [host], capabilities: ["sftp.batch"])
        let model = OrderedSFTPBatchModel(workspace: workspace, host: "alpha")
        model.drafts[0].path = "/tmp/a path"
        model.prepare()
        #expect(model.preview == nil)
        #expect(PaletteModel.mcpCommands(query: ">ssh_sftp_batch", workspace: workspace).first?.isEnabled == false)

        let caps: Set<String> = ["sftp.batch", "sftp.batch.bound_route", "sftp.batch.stop_on_error", "sftp.file_ops"]
        workspace.seedForTest(hosts: [host], capabilities: caps)
        model.prepare()
        #expect(model.preview?.items[0].path == "/tmp/a path")
        #expect(model.preview?.stopOnError == true)
        let pathSearch = PaletteModel.mcpCommands(query: ">ssh_sftp_file /tmp/中文", workspace: workspace)
        #expect(pathSearch.first?.destination == .orderedSFTPBatch(host: nil, checksumPath: "/tmp/中文"))
        #expect(pathSearch.first?.isEnabled == true)
        let permissions = PaletteModel.mcpCommands(query: ">ssh_sftp_chmod /tmp/中文", workspace: workspace)
        #expect(permissions.first?.destination == .filePermissions(host: nil, path: "/tmp/中文"))
        workspace.seedForTest(hosts: [host], capabilities: caps)
        await model.submit()
        #expect(model.batchID == nil)
        #expect(model.error != nil)
    }

    @Test func typedBatchBodiesUseCorrectOptionsAndRejectInvalidInput() throws {
        let host = Host(name: "alpha", host: "127.0.0.1", user: "tester", port: 22)
        let route = try #require(SharedHostRoute(alias: "alpha", hosts: [host], proxies: []))
        let draft = OrderedSFTPDraft(action: .append, path: "/tmp/a path",
                                     parameter: String(repeating: "a", count: 64), content: "AACB")
        let item = try draft.prepare(host: "alpha", route: route)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let tree = try JSONDecoder().decode(JSONValue.self, from: encoder.encode(
            OrderedSFTPRequest(batchId: UUID(), items: [item], stopOnError: true)))
        #expect(tree["stop_on_error"] == .bool(true))
        #expect(tree["items"]?.arrayValue?.first?["expected_route"]?["profiles"]?.arrayValue?.first?["name"] == .string("alpha"))
        #expect(tree["items"]?.arrayValue?.first?["expected_sha256"]?.stringValue?.count == 64)
        #expect(tree["items"]?.arrayValue?.first?["append"] == .bool(true))
        #expect(tree["items"]?.arrayValue?.first?["content_size"] == nil)
        for draft in [OrderedSFTPDraft(action: .rename, path: "/tmp/same", destination: "/tmp/same"),
                      .init(action: .removeTree, path: "/"), .init(path: "/tmp/../other"),
                      .init(action: .replace, path: "/tmp/a", parameter: "foo", content: "AACB")] {
            #expect(throws: DaemonError.self) { try draft.prepare(host: "alpha", route: route) }
        }
    }
}
