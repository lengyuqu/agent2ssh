import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
private final class BinaryFileTestTransport: BinaryFileTransport {
    var revision = UUID()
    var instance = UUID().uuidString
    var readCount = 0
    var writeCount = 0
    var loseReply = false
    var files: [String: Data] = [:]

    private let hosts = [
        Agent2SSHNative.Host(name: "alpha", host: "127.0.0.1", user: "fixture", port: 2001),
        Agent2SSHNative.Host(name: "beta", host: "127.0.0.1", user: "fixture", port: 2002)
    ]

    func target(host: String, path: String) throws -> RemoteEditorTarget {
        let route = try #require(SharedHostRoute(alias: host, hosts: hosts, proxies: []))
        return RemoteEditorTarget(paneID: UUID(), attachmentID: nil, originTitle: host,
                                  host: host, path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                                  revision: revision, route: route, daemonInstanceID: instance)
    }

    func isCurrent(_ target: RemoteEditorTarget) -> Bool {
        target.revision == revision && target.daemonInstanceID == instance
    }

    func read(_ target: RemoteEditorTarget) async throws -> BinaryFileSnapshot {
        guard isCurrent(target) else { throw DaemonError(message: "stale route") }
        readCount += 1
        let bytes = try #require(files[target.host + target.path])
        return try BinaryFileSnapshot(target: target, content: BinaryFileContent(bytes: bytes))
    }

    func write(_ operation: BinaryFileWrite, content: BinaryFileContent) async throws -> BinaryFileSnapshot {
        writeCount += 1
        let result = try operation.finalContent(content)
        files[operation.target.host + operation.target.path] = result.bytes
        if loseReply { throw DaemonError(message: "lost reply", kind: .resultUnknown) }
        return BinaryFileSnapshot(target: operation.target, content: result)
    }
}

@Suite @MainActor
struct M506BinaryFileTests {
    @Test func previewAndCancelDoNotDispatchAndCannotFollowAChangedDraft() async throws {
        let transport = BinaryFileTestTransport()
        let model = BinaryFileModel(entry: .write, host: "alpha", transport: transport)
        model.path = "/tmp/空 格.bin"
        model.input = "AP8="
        model.prepare()
        let preview = try #require(model.preview)
        #expect(preview.expected.bytes == Data([0, 255]))
        #expect(preview.operation.target.path == model.path)
        #expect(transport.writeCount == 0)
        #expect(transport.readCount == 0)

        model.cancelPreview()
        await model.confirm()
        #expect(transport.writeCount == 0)

        model.prepare()
        model.input = "CQ=="
        await model.confirm()
        #expect(transport.writeCount == 0)

        model.input = "??=="
        model.prepare()
        #expect(model.hasError)
        #expect(model.preview == nil)
        #expect(transport.writeCount == 0)
    }

    @Test func readBindsChangesToHostPathAndServiceInstance() async throws {
        let transport = BinaryFileTestTransport()
        let model = BinaryFileModel(entry: .write, host: "alpha", transport: transport)
        let original = "/tmp/Original.bin"
        transport.files["alpha" + original] = Data([0, 255])
        transport.files["beta" + original] = Data([9])
        model.path = original
        model.mode = .append
        model.input = "AA=="
        await model.read()
        model.prepare()
        #expect(model.preview?.expected.bytes == Data([0, 255, 0]))

        model.host = "beta"
        model.prepare()
        #expect(model.preview == nil)
        #expect(!model.hasCurrentSnapshot)
        await model.read()
        model.prepare()
        #expect(model.preview?.expected.bytes == Data([9, 0]))
        model.path = "/tmp/original.bin"
        await model.confirm()
        #expect(transport.writeCount == 0)

        model.path = original
        await model.read()
        model.prepare()
        transport.instance = UUID().uuidString
        await model.confirm()
        #expect(transport.writeCount == 0)
        #expect(model.hasError)
    }

    @Test func uncertainWriteOnlyChecksTheOriginalFileAndNeverResends() async throws {
        let transport = BinaryFileTestTransport()
        transport.loseReply = true
        let model = BinaryFileModel(entry: .write, host: "alpha", transport: transport)
        model.path = "/tmp/unknown.bin"
        model.input = "AP8="
        model.prepare()
        await model.confirm()
        try #require(model.uncertain != nil)
        model.prepare()
        await model.confirm()
        #expect(transport.writeCount == 1)

        transport.files["alpha/tmp/unknown.bin"] = Data([42])
        await model.checkWrite()
        #expect(model.uncertain != nil)
        #expect(model.hasError)
        #expect(transport.writeCount == 1)

        transport.files["alpha/tmp/unknown.bin"] = Data([0, 255])
        await model.checkWrite()
        #expect(model.uncertain == nil)
        #expect(model.snapshot?.content.bytes == Data([0, 255]))
        #expect(transport.readCount == 2)
        #expect(transport.writeCount == 1)
        #expect(model.input.isEmpty)
    }

    @Test func menuAvailabilityRequiresLocalServiceHostAndBoundCapability() throws {
        let workspace = Workspace()
        let host = Agent2SSHNative.Host(name: "alpha", host: "127.0.0.1", user: "fixture", port: 2001)
        let condition = McpPaletteCondition.binaryFiles
        workspace.seedForTest(online: false)
        #expect(!condition.availability(in: workspace).isEnabled)
        workspace.seedForTest(capabilities: ["sftp.content", "sftp.content.bound_route"])
        #expect(!condition.availability(in: workspace).isEnabled)
        workspace.seedForTest(hosts: [host], capabilities: ["sftp.content"])
        #expect(condition.availability(in: workspace).reason?.contains("sftp.content.bound_route") == true)
        workspace.seedForTest(hosts: [host], capabilities: ["sftp.content", "sftp.content.bound_route"])
        #expect(condition.availability(in: workspace).isEnabled)
        #expect(workspace.terminal == nil)
        workspace.selected = host.name
        let rows = PaletteModel.mcpCommands(query: ">ssh_sftp_read /tmp/原名 Name.BIN", workspace: workspace)
        #expect(rows.map(\.destination) == [.binaryFile(.read, host: "alpha", path: "/tmp/原名 Name.BIN")])
    }

    @Test func onlyATaskIDAndExactSessionDestinationCanBePrefilled() throws {
        let first = UUID().uuidString.lowercased()
        let second = UUID().uuidString.lowercased()
        let id = first + "." + second
        #expect(McpTaskLocation.accepts(id))
        #expect(!McpTaskLocation.accepts(".."))
        #expect(!McpTaskLocation.accepts(id + "/stop"))
        #expect(PaletteModel.mcpCommands(query: ">ssh_task_stop " + id).first?.destination
                == .jobs(.exec, taskID: id))
        #expect(PaletteModel.mcpCommands(query: ">ssh_session_read PTY-Exact").first?.destination
                == .session(.persistent(id: "PTY-Exact")))
        #expect(PaletteModel.mcpCommands(query: ">resident_session_open local:Custom").first?.destination
                == .session(.createResident(environment: "local:Custom")))
    }

    @Test func transportTreatsAmbiguousSFTPFailuresAsUnknown() {
        #expect(BinaryFileIO.isAmbiguousSFTPFailure(
            DaemonError(message: "SFTP rename reply lost", status: 400, kind: .response)))
        #expect(!BinaryFileIO.isAmbiguousSFTPFailure(
            DaemonError(message: "SFTP write '/tmp/file': remote file content conflict: /tmp/file",
                        status: 400, kind: .response, code: "sftp_conflict")))
        #expect(!BinaryFileIO.isAmbiguousSFTPFailure(
            DaemonError(message: "target route changed", status: 409, kind: .response, code: "route_changed")))
    }
}
