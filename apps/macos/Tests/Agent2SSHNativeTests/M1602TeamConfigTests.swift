import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
private final class M1602ConfigService: ConfigSyncService {
    var registeredTeamConfigTarget: RemotePaletteScope? = RemotePaletteScope(Workspace())
    var preview = TeamConfigImportPreview(hostsToAdd: ["m16-team-test"], hostsToSkip: [],
                                          hostsToUpdate: [], riskRulesChange: nil,
                                          playbooksChange: nil, summary: "1 synthetic host")
    var previewBodies: [Data] = []
    var imports: [Data] = []
    var templates: [ConfigTemplateInfo] = []
    var applied: [String] = []

    enum StubError: Error { case unexpectedCall }

    func listSnapshots() async throws -> [ConfigSnapshotInfo] { [] }
    func createSnapshot(label: String?) async throws -> ConfigSnapshotInfo { throw StubError.unexpectedCall }
    func restoreSnapshot(id: String) async throws -> ConfigSnapshotRestoreResponse { throw StubError.unexpectedCall }
    func deleteSnapshot(id: String) async throws -> Bool { throw StubError.unexpectedCall }
    func listTemplates() async throws -> [ConfigTemplateInfo] { templates }
    func applyTemplate(id: String) async throws -> ConfigTemplateApplyResponse {
        applied.append(id)
        throw StubError.unexpectedCall
    }
    func exportTeamConfig() async throws -> Data { throw StubError.unexpectedCall }
    func previewTeamImport(_ bundle: Data) async throws -> TeamConfigImportPreview {
        previewBodies.append(bundle)
        return preview
    }
    func importTeamConfig(_ bundle: Data) async throws -> TeamConfigImportResult {
        imports.append(bundle)
        return .init(hostsAdded: 1, hostsSkipped: 0, hostsUpdated: 0,
                     riskRulesImported: false, playbooksImported: false)
    }
    func sshSyncDiff() async throws -> SshSyncDiff { throw StubError.unexpectedCall }
    func sshSyncExport() async throws -> SshSyncExportResult { throw StubError.unexpectedCall }
}

@Suite @MainActor struct M1602TeamConfigTests {
    private let bytes = Data(#"{"hosts":[{"name":"m16-team-test","host":"192.0.2.20","user":"test","port":22}]}"#.utf8)

    private func makeFile(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("m1602-\(UUID()).json")
        try data.write(to: url)
        return url
    }

    private func store(boundTo service: M1602ConfigService) -> ConfigSyncStore {
        let store = ConfigSyncStore()
        store.bind(service, revision: UUID(), capabilities: ["config.snapshots", "config.templates"])
        return store
    }

    @Test func obsoletePreviewCannotConfirmNewFileOrService() async throws {
        let service = M1602ConfigService()
        let store = store(boundTo: service)
        let url = try makeFile(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        await store.previewImport(at: url, target: service.registeredTeamConfigTarget)
        let earlier = try #require(store.importPreviewID)
        await store.previewImport(at: url, target: service.registeredTeamConfigTarget)
        let current = try #require(store.importPreviewID)
        #expect(current != earlier)
        #expect(await store.confirmImport(id: earlier) == false)
        #expect(service.previewBodies.count == 2)

        service.registeredTeamConfigTarget = RemotePaletteScope(Workspace())
        #expect(await store.confirmImport(id: current) == false)
        #expect(service.previewBodies.count == 2)

        let other = M1602ConfigService()
        store.bind(other, revision: UUID(), capabilities: ["config.templates"])
        #expect(store.importPreviewID == nil)
        #expect(await store.confirmImport(id: current) == false)
        #expect(service.imports.isEmpty)
        #expect(other.imports.isEmpty)
    }

    @Test func changedRemotePreviewRequiresReviewBeforeWriting() async throws {
        let service = M1602ConfigService()
        let store = store(boundTo: service)
        let url = try makeFile(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        await store.previewImport(at: url, target: service.registeredTeamConfigTarget)
        let id = try #require(store.importPreviewID)
        service.preview = .init(hostsToAdd: [], hostsToSkip: [], hostsToUpdate: ["m16-team-test"],
                                riskRulesChange: nil, playbooksChange: nil, summary: "1 changed host")
        #expect(await store.confirmImport(id: id) == false)
        #expect(service.previewBodies == [bytes, bytes])
        #expect(service.imports.isEmpty)
        #expect(store.importPreviewID == nil)

        await store.previewImport(at: url, target: service.registeredTeamConfigTarget)
        let reviewed = try #require(store.importPreviewID)
        #expect(await store.confirmImport(id: reviewed))
        #expect(service.imports == [bytes])
        #expect(await store.confirmImport(id: reviewed) == false)
    }

    @Test func privateHostFieldsNeverReachRegisteredPreview() async throws {
        let service = M1602ConfigService()
        let store = store(boundTo: service)
        let credential = Data(#"{"hosts":[{"name":"m16-team-test","password":"synthetic-test-marker"}]}"#.utf8)
        let url = try makeFile(credential)
        defer { try? FileManager.default.removeItem(at: url) }
        await store.previewImport(at: url, target: service.registeredTeamConfigTarget)
        #expect(service.previewBodies.isEmpty)
        #expect(store.importPreviewID == nil)
        #expect(store.transportError != nil)
        #expect(store.transportError?.contains("synthetic-test-marker") == false)
    }

    @Test func changedTemplateWithSameIDInvalidatesConfirmation() async throws {
        let service = M1602ConfigService()
        let original = ConfigTemplateInfo(id: "m16-template", name: "Test", templateDescription: "",
                                          files: ["policy.toml"])
        service.templates = [original]
        let store = store(boundTo: service)
        await store.loadTemplates()
        store.beginApplyTemplate(original)
        #expect(store.pendingConfirmation != nil)
        service.templates = [.init(id: original.id, name: original.name, templateDescription: "",
                                   files: ["execution_limits.toml"])]
        await store.loadTemplates(force: true)
        #expect(store.pendingConfirmation == nil)
        #expect(await store.confirmPending() == false)
        #expect(service.applied.isEmpty)
    }
}
