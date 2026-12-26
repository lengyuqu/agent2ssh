import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct AdvancedSftpTests {
    private func route() throws -> RemoteEditorRoutePayload {
        let host = Host(name: "fixture", host: "127.0.0.1")
        return RemoteEditorRoutePayload(route: try #require(SharedHostRoute(alias: host.name, hosts: [host], proxies: [])))
    }

    private func scope(selection: [String] = ["with space 文本.txt"]) throws -> SftpAdvancedScope {
        SftpAdvancedScope(terminal: UUID(), revision: UUID(), instance: UUID(), host: "fixture",
                          directory: Data("/文档".utf8), selection: Set(selection.map { Data($0.utf8) }),
                          route: try route())
    }

    private func stat(path: String = "/文档/with space 文本.txt") throws -> SftpStatReply {
        let content: [String: Any] = ["entries": [[
            "metadata": ["path": path, "name":"with space 文本.txt", "mode":420,
                         "file_type":"file", "permissions":"-rw-r--r--"],
            "target": ["path": path, "canonical_path":path, "mode":420, "file_type":"file"],
        ]]]
        return try Daemon.decode(SftpStatReply.self, from: JSONSerialization.data(withJSONObject: content))
    }

    private func prepare(_ modify: AdvancedSftpController, scope: SftpAdvancedScope) async throws {
        modify.open(.permissions, scope: scope)
        let path = "/文档/with space 文本.txt"
        let reply = try stat(path: path)
        await modify.readPermissions(paths: [path]) { _ in reply }
        modify.mode = "0640"
        #expect(modify.canSubmit)
    }

    @Test func octalInputAndExactUnicodeSearchLocation() throws {
        #expect(AdvancedSftpController.parseMode("0640") == 0o640)
        #expect(AdvancedSftpController.parseMode("755") == 0o755)
        #expect(AdvancedSftpController.parseMode("0780") == nil)
        #expect(AdvancedSftpController.parseMode(" 644") == nil)
        #expect(AdvancedSftpController.parseMode("１２３") == nil)
        let reply = try stat()
        let location = try #require(reply.entries.first?.metadata.browseLocation)
        #expect(location.directory == "/文档")
        #expect(location.name == Data("with space 文本.txt".utf8))
        let original = "A\u{301}.txt"
        let differentSpelling = "Á.txt"
        let entry = SftpAdvancedMetadata(path: "/文档/\(original)", name: differentSpelling,
            fileType: "file", mode: 0o644, permissions: "-rw-r--r--",
            linkTarget: nil, linkDangling: nil, linkError: nil)
        #expect(entry.browseLocation == nil)
    }

    @Test func noCommitAfterAnyStaleSelectionOrPaneDuringApproval() async throws {
        let start = try scope()
        let wrong = try scope(selection: ["另一份.txt"])
        let model = AdvancedSftpController()
        try await prepare(model, scope: start)
        var current = start
        var notices = [String]()
        await model.changeMode(current: { current }, prepare: { request in
            #expect(request.operation == .prepareChmod)
            #expect(request.targets?.first?.mode == 0o644)
            #expect(request.mode == 0o640)
            current = wrong
            return SftpModeGrant(grant: UUID())
        }, commit: { _ in
            Issue.record("the stale selection would have sent chmod")
            return SftpModeReply(items: [])
        }, report: { message, _ in notices.append(message) })
        #expect(notices.count == 1)
    }

    @Test func unknownCommitConsumesPlanAndNeverReplays() async throws {
        let start = try scope()
        let model = AdvancedSftpController()
        try await prepare(model, scope: start)
        var count = 0
        let grant = UUID()
        for _ in 0..<2 {
            await model.changeMode(current: { start }, prepare: { _ in SftpModeGrant(grant: grant) },
                                   commit: { request in
                count += 1
                #expect(request.grant == grant)
                throw DaemonError(message: "fixture lost reply", kind: .resultUnknown)
            }, report: { _, verified in #expect(!verified) })
        }
        #expect(count == 1)
        #expect(!model.canSubmit)
    }

    @Test func discoveredShellsDoNotBecomeTargetsAndOldResponsesStillDecode() throws {
        let wire = Data("""
        {"environments":[{"id":"local","valid":true,"available":true,"program":"/bin/sh"},
        {"id":"local:zsh","valid":true,"available":false}],
        "shells":[{"name":"Fish","path":"/opt/fish","family":"posix"}],
        "login_shell":"/bin/zsh","default_execution_shell":"/bin/sh"}
        """.utf8)
        let inventory = try Daemon.decode(LocalEnvironmentsResponse.self, from: wire)
        let catalog = LocalEnvironmentCatalog(rows: inventory.environments, inventory: inventory)
        #expect(catalog.selectable.map(\.id) == ["local"])
        #expect(!catalog.isUsable(id: "local:fish"))
        #expect(catalog.refusal(for: "local:zsh") != nil)
        #expect(inventory.loginShell == "/bin/zsh")
        #expect(inventory.defaultExecutionShell == "/bin/sh")
        let old = try Daemon.decode(LocalEnvironmentsResponse.self, from: Data(
            #"{"environments":[{"id":"local:zsh","valid":true}]}"#.utf8))
        #expect(old.shells == nil && old.environments.first?.isSelectable == true)
    }
}
