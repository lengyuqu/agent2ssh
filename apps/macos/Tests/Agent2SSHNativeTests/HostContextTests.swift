import Foundation
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct HostContextTests {
    @Test func wireFixturesDistinguishAbsentUnknownEmptyAndError() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appending(path: "src-tauri/tests/fixtures/host-context-v1.json"))
        let fixture = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let success = try #require(fixture["success"] as? [String: [String: Any]])
        let payload = try #require(success["summaries"]?["response"])
        let summaries = try Daemon.decode(HostContextList.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(summaries.hosts.first?.profile?.sudo == .available)
        #expect(summaries.hosts.last?.profile?.sudo == .unknown)
        #expect(summaries.hosts.last?.memory?.count == 0)

        let absent = try Daemon.decode(HostContextList.self, from: Data(#"{"hosts":[{"host":"lab"}]}"#.utf8))
        #expect(absent.hosts[0].memory == nil && absent.hosts[0].memoryError == nil)
        let failed = try Daemon.decode(HostContextList.self,
            from: Data(#"{"hosts":[{"host":"lab","memory_error":{"code":"data_unavailable"}}]}"#.utf8))
        #expect(failed.hosts[0].memory == nil && failed.hosts[0].memoryError?.code == "data_unavailable")
        let conflict = HostContextIssue.parse(Data(#"{"error":{"code":"revision_conflict","current_revision":"r5"}}"#.utf8))
        #expect(conflict?.code == "revision_conflict" && conflict?.currentRevision == "r5")
    }

    @Test func privilegeDraftAdoptsRevisionWithOnlyChangedMethod() throws {
        let base = try Daemon.decode(HostContextProfile.self, from:
            Data(#"{"revision":"r1","identity":"user","sudo":"unknown","su":"unavailable"}"#.utf8))
        let latest = try Daemon.decode(HostContextProfile.self, from:
            Data(#"{"revision":"r2","identity":"user","sudo":"available","su":"unavailable"}"#.utf8))
        var draft = HostContextProfileDraft(base)
        draft.su = .unknown
        #expect(draft.patch.sudo == nil && draft.patch.su == .unknown)
        draft.adoptRevision(latest)
        #expect(draft.base.revision == "r2")
        #expect(draft.sudo == .available && draft.su == .unknown)
        #expect(draft.patch.sudo == nil && draft.patch.su == .unknown)
    }

    @Test func memoryWritesUseActionSpecificFieldsAndPreserveMarkdown() throws {
        let entry = try Daemon.decode(HostContextEntry.self, from: Data(
            #"{"entry_id":"e1","revision":"v2","title":"旧","body":"","tags":[],"pinned":false,"archived":false}"#.utf8))
        let markdown = "# 新\n\n第二行\n"
        let content = HostContextContent(title: "标题", body: markdown)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase

        func encoded(_ action: HostContextMemoryWrite.Action) throws -> [String: Any] {
            let dto = HostContextMemoryWrite(action: action, host: "lab", binding: "b1", requestId: "req",
                entry: entry, content: content, restoreRevision: "v1")
            return try #require(JSONSerialization.jsonObject(with: encoder.encode(dto)) as? [String: Any])
        }

        let create = try encoded(.create)
        #expect(create["body"] as? String == markdown && create["scope"] as? String == "connection")
        #expect(create["entry_id"] == nil && create["expected_revision"] == nil && create["restore_revision"] == nil)
        let replace = try encoded(.replace)
        #expect(replace["entry_id"] as? String == "e1" && replace["body"] as? String == markdown)
        #expect(replace["expected_revision"] as? String == "v2" && replace["category"] == nil)
        let archive = try encoded(.archive)
        #expect(archive["body"] == nil && archive["restore_revision"] == nil)
        let restore = try encoded(.restore)
        #expect(restore["body"] == nil && restore["restore_revision"] as? String == "v1")
    }

    @Test func summaryRequestInvalidatesWhenTheSameAliasChangesTarget() {
        let scope = HostContextScope(workspace: UUID(), revision: UUID(), instance: "test",
                                     context: true, memory: true)
        let original = Host(name: "lab", host: "fixture.invalid", user: "user-a")
        var changed = original
        let refresh = UUID()
        let initial = HostSidebar.ContextBatch(scope: scope, hosts: [original], refresh: refresh)
        changed.user = "user-b"
        let otherUser = HostSidebar.ContextBatch(scope: scope, hosts: [changed], refresh: refresh)
        changed.host = "new.fixture.invalid"
        let otherAddress = HostSidebar.ContextBatch(scope: scope, hosts: [changed], refresh: refresh)
        #expect(initial.aliases == otherUser.aliases && otherUser.aliases == otherAddress.aliases)
        #expect(initial != otherUser && otherUser != otherAddress)
    }

    @Test func paletteSeparatesCapabilitiesAndRejectsRemoteEvenWithSameHost() throws {
        let local = Workspace()
        let host = Host(name: "Lab Node", host: "fixture.invalid")
        local.seedForTest(hosts: [host], capabilities: [HostContextScope.contextCapability],
                          recoveryIdentity: ("/tmp/a2s-test", UUID().uuidString))
        let profile = try #require(PaletteModel.mcpCommands(query: ">ssh_host_info Lab Node", workspace: local).first)
        #expect(profile.isEnabled && profile.destination == .hostContext(host: host.name, tab: .profile))
        let memory = try #require(PaletteModel.mcpCommands(query: ">ssh_memory_write Lab Node", workspace: local).first)
        #expect(!memory.isEnabled)

        let remote = Workspace()
        remote.seedForTest(hosts: [host], capabilities: [HostContextScope.contextCapability, HostContextScope.memoryCapability],
                           recoveryIdentity: ("/tmp/a2s-remote", UUID().uuidString))
        remote.seedRegisteredPresentationForTest(alias: "registered-test", workflow: local.remoteWorkflow,
                                                 settingsAllowed: true, trustedTransport: true)
        let remoteRow = try #require(PaletteModel.mcpCommands(query: ">ssh_memory_write Lab Node", workspace: remote).first)
        #expect(remote.hostContextScope == nil && !remoteRow.isEnabled)
    }
}
