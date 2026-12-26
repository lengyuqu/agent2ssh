import Foundation
import Testing
@testable import Agent2SSHNative

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M605_ROOT"] != nil,
                             "Run scripts/m6-05-files-fixture.py --app <bundle>"))
@MainActor
struct M605FileWorkflowLiveTests {
    private func live(_ operation: @MainActor (Workspace, URL) async throws -> Void) async throws {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["AGENT2SSH_M605_ROOT"])
        let root = URL(fileURLWithPath: path)
        let workspace = Workspace(daemon: Daemon(settings: try DaemonSettings(environment: environment)))
        workspace.start()
        defer { workspace.stop() }
        let deadline = ContinuousClock.now + .seconds(15)
        while !(workspace.available && workspace.hostsLoaded && workspace.hosts.contains { $0.name == "alpha" }) {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Fixture daemon not ready") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(workspace.supportsShared("sftp.batch.bound_route"), "Packaged daemon lacks bound batches")
        try #require(workspace.supportsShared("sftp.batch.stop_on_error"), "Packaged daemon lacks stop on error")
        try await operation(workspace, root)
    }

    @Test func longChineseLinesPagingAndLogRefresh() async throws {
        try await live { workspace, root in
            let file = root.appending(path: "alpha/remote/中文 日志.txt")
            let longLine = String(repeating: "中", count: 25001)
            let original = Data(("起始\n" + longLine + "\n最后\n").utf8)
            try original.write(to: file)
            let model = BinaryFileModel(entry: .read, host: "alpha",
                                        transport: WorkspaceBinaryFileTransport(workspace: workspace))
            model.path = file.path
            model.rangeBudget = "8192"
            model.rangeKind = .lines
            model.rangeStartLine = "2"
            model.rangeLineCount = "1"
            await model.readSegment()
            let first = try #require(model.page, "\(model.message ?? "")")
            #expect(first.truncated)
            #expect(model.nextRange?.kind == .bytes)
            let edge = try #require(model.pageText)
            #expect(edge.carry.count == 2)
            var received = first.bytes
            var rendered = edge.value
            while model.nextRange != nil {
                await model.readNextPage()
                let page = try #require(model.page, "\(model.message ?? "")")
                received.append(page.bytes)
                rendered += try #require(model.pageText?.value)
            }
            #expect(received == Data((longLine + "\n最后\n").utf8))
            #expect(rendered == longLine + "\n最后\n")
            #expect(model.canReadPreviousPage)
            await model.readPreviousPage()
            #expect(try #require(model.page).next < UInt64(original.count))
            model.mode = .replace
            model.input = "ZmlsZQ=="
            model.prepare()
            #expect(model.preview == nil, "Range reads never supply a complete write baseline")

            model.rangeKind = .tailLines
            await model.readSegment()
            #expect(model.pageText?.value == "最后\n")
            let updated = original + Data("追加日志\n".utf8)
            try updated.write(to: file)
            await model.refreshPage()
            #expect(model.pageText?.value == "追加日志\n")
            model.rangeKind = .tailBytes
            model.rangeTailBytes = "4"
            await model.readSegment()
            #expect(model.page?.bytes == Data(updated.suffix(4)))

            let binary = root.appending(path: "alpha/remote/raw.bin")
            try Data([0, 27, 128, 255]).write(to: binary)
            model.path = binary.path
            model.rangeKind = .bytes
            await model.readSegment()
            #expect(model.page?.bytes == Data([0, 27, 128, 255]))
            #expect(model.pageText == nil)
        }
    }

    @Test func mixedMutationsResultsStopAndLostReplyQuery() async throws {
        try await live { workspace, root in
            let directory = root.appending(path: "alpha/remote")
            let source = directory.appending(path: "批次待改名.txt")
            let renamed = directory.appending(path: "批次结果.txt")
            let skipped = directory.appending(path: "批次跳过.txt")
            let model = OrderedSFTPBatchModel(workspace: workspace, host: "alpha")
            model.drafts = [
                .init(action: .rename, path: source.path, destination: renamed.path),
                .init(action: .create, path: source.path, content: "5Lit5paH"),
                .init(action: .read, path: renamed.path),
                .init(action: .create, path: renamed.path, content: "AA=="),
                .init(action: .create, path: skipped.path, content: "AA=="),
            ]
            model.move(1, by: -1)
            model.prepare()
            let planned = try #require(model.preview, "\(model.error ?? "")")
            #expect(planned.actions == [.create, .rename, .read, .create, .create])
            #expect(!FileManager.default.fileExists(atPath: source.path))
            model.drafts[0].path = source.path + ".edited"
            #expect(model.preview == nil)
            await model.submit()
            #expect(model.batchID == nil)
            model.drafts[0].path = source.path
            model.prepare()
            await model.submit()
            let id = try #require(model.batchID)
            #expect(model.report == nil, "Relay discards the first POST /sftp/batch response")
            await model.submit()
            #expect(model.batchID == id)
            let deadline = ContinuousClock.now + .seconds(10)
            while model.report?.finished != true && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(60))
                await model.query()
            }
            let report = try #require(model.report, "\(model.error ?? "")")
            #expect(report.finished && report.successful == 3 && report.failed == 1 && report.skipped == 1)
            #expect(report.results.map(\.operation) == ["write", "rename", "read", "write"])
            #expect(report.results[2].result?["content_base64"]?.stringValue == "5Lit5paH")
            #expect(report.results[3].error?.code == "sftp_conflict")
            #expect(try String(contentsOf: renamed, encoding: .utf8) == "中文")
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(!FileManager.default.fileExists(atPath: skipped.path))
            let lookup = OrderedSFTPBatchModel(workspace: workspace, host: "alpha")
            lookup.receiptQuery = id.uuidString
            await lookup.query()
            #expect(lookup.report?.batchId == id)
        }
    }
}
