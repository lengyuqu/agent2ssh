import Foundation
import Testing
@testable import Agent2SSHNative

/// Uses the real SSH and daemon fixture, then compares the native client's
/// verified bytes against the files served by the isolated sshd.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M506_BINARY_ROOT"] != nil,
                             "Run scripts/m03-palette-fixture.py --binary-files"))
@MainActor
struct M506BinaryFileLiveTests {
    @Test func createCancelConflictAppendReplaceAndReadBackOnSSH() async throws {
        let environment = ProcessInfo.processInfo.environment
        let root = try #require(environment["AGENT2SSH_M506_BINARY_ROOT"])
        let workspace = Workspace(daemon: Daemon(settings: try DaemonSettings(environment: environment)))
        workspace.start()
        defer { workspace.stop() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !(workspace.available && workspace.hostsLoaded && workspace.hosts.contains { $0.name == "alpha" }) {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Fixture daemon not ready") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(McpPaletteCondition.binaryFiles.availability(in: workspace).isEnabled)
        let alpha = URL(fileURLWithPath: root).appending(path: "alpha/remote/测试 File.bin")
        let beta = URL(fileURLWithPath: root).appending(path: "beta/remote/Other.bin")
        let model = BinaryFileModel(entry: .write, host: "alpha",
                                    transport: WorkspaceBinaryFileTransport(workspace: workspace))
        // Build the route using an explicit absolute file-system path, preserving Unicode and spaces.
        model.path = alpha.path
        let start = Data([0, 255, 10, 13, 0])
        model.input = start.base64EncodedString()
        model.prepare()
        try #require(model.preview != nil)
        model.cancelPreview()
        await model.confirm()
        #expect(!FileManager.default.fileExists(atPath: alpha.path))

        model.prepare()
        await model.confirm()
        try #require(model.snapshot != nil, "\(model.message ?? "")")
        #expect(try Data(contentsOf: alpha) == start)

        model.input = "Cg=="
        model.prepare()
        await model.confirm()
        #expect(model.hasError)
        #expect(model.uncertain == nil)
        #expect(try Data(contentsOf: alpha) == start)

        model.mode = .append
        await model.read()
        try #require(model.snapshot?.content.bytes == start, "\(model.message ?? "")")
        model.input = "gIA="
        model.prepare()
        await model.confirm()
        try #require(model.snapshot != nil, "\(model.message ?? "")")
        #expect(try Data(contentsOf: alpha) == start + Data([128, 128]))

        model.mode = .replace
        await model.read()
        model.input = "AAEC"
        model.prepare()
        try #require(model.preview != nil)
        try Data([2, 4]).write(to: alpha)
        await model.confirm()
        #expect(model.hasError)
        #expect(model.uncertain == nil)
        #expect(try Data(contentsOf: alpha) == Data([2, 4]))
        await model.read()
        model.prepare()
        await model.confirm()
        try #require(model.snapshot != nil, "\(model.message ?? "")")
        #expect(try Data(contentsOf: alpha) == Data([0, 1, 2]))

        model.host = "beta"
        model.path = beta.path
        model.mode = .replace
        model.input = "AA=="
        model.prepare()
        #expect(model.preview == nil)
        #expect(!FileManager.default.fileExists(atPath: beta.path))
        model.mode = .create
        model.prepare()
        await model.confirm()
        try #require(model.snapshot != nil, "\(model.message ?? "")")
        await model.read()
        #expect(try Data(contentsOf: beta) == Data([0]))
        #expect(model.snapshot?.content.bytes == Data([0]))
        #expect(try Data(contentsOf: alpha) == Data([0, 1, 2]))

        let lostReply = URL(fileURLWithPath: root).appending(path: "beta/remote/lost-reply.bin")
        model.path = lostReply.path
        model.mode = .create
        let bytes = Data([0, 128, 255])
        model.input = bytes.base64EncodedString()
        model.prepare()
        await model.confirm()
        try #require(model.uncertain != nil)
        #expect(try Data(contentsOf: lostReply) == bytes)
        model.prepare()
        await model.confirm()
        #expect(model.uncertain != nil)
        await model.checkWrite()
        #expect(model.uncertain == nil)
        #expect(model.snapshot?.content.bytes == bytes)
    }
}
