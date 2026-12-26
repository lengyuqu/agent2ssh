import Foundation

struct RemoteServiceEnvironmentSnapshot: Decodable, Sendable {
    struct Row: Decodable, Identifiable, Sendable {
        let id: String
        let description: String?
        let base: String?
        let distro: String?
        let cwd: String?
        let envNames: [String]
        let hasPrelude: Bool
    }

    let revision: String
    let definitions: [Row]
    let diagnostic: String?
}

struct RemoteServiceEnvironmentEdit: Encodable, Sendable {
    let request: LocalEnvironmentEditorRequest
    var retainEnv: [String] = []
    var retainPrelude = false
}

struct RemoteServiceManagementTarget: Equatable, Sendable {
    let generation: UUID
    let revision: UUID
    let service: String
    let trusted: Bool
}

extension Workspace {
    var remoteServiceManagementSupported: Bool { supportsShared("remote.workflow.service_management") }

    var remoteServiceManagementTarget: RemoteServiceManagementTarget? {
        guard remoteServiceManagementSupported, let service = remoteServiceName, let revision = hostRevision
        else { return nil }
        return RemoteServiceManagementTarget(generation: instanceToken, revision: revision,
                                             service: service, trusted: remoteServiceTransportTrusted)
    }

    func remoteEnvironmentSnapshot(_ target: RemoteServiceManagementTarget) async throws
        -> RemoteServiceEnvironmentSnapshot {
        let (daemon, revision) = try remoteServiceManagementClient(target)
        return try await daemon.get(RemoteServiceEnvironmentSnapshot.self, "/local-environments/editor",
                                    revision: revision, timeout: 65)
    }

    func remoteEnvironmentEdit(_ edit: RemoteServiceEnvironmentEdit, preview: Bool,
                               target: RemoteServiceManagementTarget) async throws -> RemoteServiceEnvironmentSnapshot {
        let (daemon, revision) = try remoteServiceManagementClient(target)
        guard target.trusted else { throw DaemonError(message: L("在服务设备上编辑，或使用 HTTPS 或回环连接。")) }
        if preview {
            return try await daemon.mutateDefinitive(RemoteServiceEnvironmentSnapshot.self,
                "/local-environments/editor/preview", method: "POST", body: edit, revision: revision, timeout: 65)
        }
        let snapshot = try await daemon.mutate(RemoteServiceEnvironmentSnapshot.self,
            "/local-environments/editor", method: "PUT", body: edit, revision: revision, timeout: 65)
        if remoteServiceManagementTarget == target { await refreshLocalEnvironments() }
        return snapshot
    }

    func remoteNetcatty(_ request: NetcattyImportRequest, target: RemoteServiceManagementTarget) async throws
        -> NetcattyImportReport {
        let (daemon, revision) = try remoteServiceManagementClient(target)
        guard request.skipCredentials || target.trusted else {
            throw DaemonError(message: L("在服务设备上导入凭据，或使用 HTTPS 或回环连接。"))
        }
        if request.dryRun {
            return try await daemon.mutateDefinitive(NetcattyImportReport.self, "/hosts/import-netcatty",
                method: "POST", body: request, revision: revision, timeout: 65)
        }
        do {
            let report = try await daemon.post(NetcattyImportReport.self, "/hosts/import-netcatty",
                                               body: request, revision: revision, timeout: 65)
            await refreshAfterRemoteImport(target)
            return report
        } catch let error as DaemonError where error.kind == .resultUnknown {
            await refreshAfterRemoteImport(target)
            throw error
        }
    }

    private func refreshAfterRemoteImport(_ target: RemoteServiceManagementTarget) async {
        guard remoteServiceManagementTarget == target else { return }
        try? await refreshRemoteWorkflow()
        if remoteServiceManagementTarget == target { snippets.reload() }
    }

    private func remoteServiceManagementClient(_ target: RemoteServiceManagementTarget) throws -> (Daemon, UUID) {
        guard remoteServiceManagementTarget == target else {
            throw DaemonError(message: L("远程服务已变化，请重新选择后刷新。"))
        }
        return try managementService(true, revision: target.revision)
    }
}
