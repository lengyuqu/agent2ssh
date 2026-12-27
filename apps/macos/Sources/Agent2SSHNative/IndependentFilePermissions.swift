import Foundation
import Observation

@MainActor @Observable
final class IndependentFilePermissions {
    struct Target: Equatable {
        let location: IndependentFilePaneModel.Location
        let route: SharedHostRoute
        let revision: UUID
        let paths: [String]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.location == rhs.location && lhs.revision == rhs.revision
                && lhs.paths.map { Data($0.utf8) } == rhs.paths.map { Data($0.utf8) }
        }
    }

    let advanced = AdvancedSftpController()
    private(set) var presented = false
    private(set) var connecting = false
    private(set) var error: String?
    private(set) var receipt: String?
    private(set) var previewMode: UInt32?
    private var target: Target?
    private var scope: SftpAdvancedScope?
    private var generation = UUID()
    @ObservationIgnored private let link = BrowserFileLink()
    @ObservationIgnored private var task: Task<Void, Never>?

    func open(in pane: IndependentFilePaneModel) {
        guard !presented, let target = pane.permissionTarget else { return }
        self.target = target
        let id = generation
        connecting = true
        presented = true
        let workspace = pane.workspace
        link.onDisconnect = { [weak self] in
            guard let self, self.generation == id else { return }
            self.previewMode = nil
            self.scope = nil
            self.advanced.close()
            self.error = RemoteClientFile.destinationChanged.localizedDescription
        }
        task = Task { [weak self, weak pane] in
            guard let self, let pane else { return }
            defer { if id == generation { connecting = false } }
            do {
                let api = try await link.open(workspace: workspace, route: target.route, revision: target.revision)
                guard id == generation, target == pane.permissionTarget else {
                    if id == generation { close() }
                    return
                }
                let scope = SftpAdvancedScope(terminal: api.terminal, revision: target.revision,
                    instance: workspace.instanceToken, host: target.route.host.name,
                    directory: target.location.directory, selection: Set(pane.selectedEntries.map(\.id)),
                    route: RemoteEditorRoutePayload(route: target.route))
                self.scope = scope
                advanced.open(.permissions, scope: scope)
                connecting = false
                await read(in: pane, target: target, scope: scope)
            } catch {
                if id == generation, !Task.isCancelled {
                    self.error = (error as? DaemonError)?.policyExplanation ?? error.localizedDescription
                }
            }
        }
    }

    func invalidate(ifChanged pane: IndependentFilePaneModel) {
        if presented, target != pane.permissionTarget { close() }
    }

    func close() {
        generation = UUID()
        task?.cancel()
        task = nil
        link.close()
        advanced.close()
        target = nil
        scope = nil
        connecting = false
        presented = false
        previewMode = nil
        error = nil
        receipt = nil
    }

    func preview(in pane: IndependentFilePaneModel) {
        guard current(in: pane), advanced.canSubmit else { return }
        previewMode = advanced.requestedMode
    }

    func cancelPreview() { previewMode = nil }

    var canCommit: Bool { previewMode != nil && advanced.canSubmit }

    func commit(in pane: IndependentFilePaneModel) {
        guard current(in: pane), canCommit, previewMode == advanced.requestedMode,
              let target, let scope else { return }
        previewMode = nil
        receipt = nil
        let id = generation
        task = Task { [weak self, weak pane] in
            guard let self, let pane, id == generation, current(in: pane) else { return }
            await advanced.changeMode(
                current: { self.generation == id && self.current(in: pane) ? scope : nil },
                prepare: { try await self.request(SftpModeGrant.self, $0, scope: scope, in: pane) },
                commit: { try await self.request(SftpModeReply.self, $0, scope: scope, in: pane) },
                report: { message, verified in
                    if id == self.generation { self.receipt = verified ? message : nil }
                    if verified { pane.workspace.noteAction(message) }
                    else { pane.workspace.noteError(message) }
                })
            if id == generation, current(in: pane), receipt != nil {
                await read(in: pane, target: target, scope: scope)
            }
        }
    }

    private func current(in pane: IndependentFilePaneModel) -> Bool {
        link.isConnected && target != nil && target == pane.permissionTarget
    }

    private func read(in pane: IndependentFilePaneModel, target: Target, scope: SftpAdvancedScope) async {
        await advanced.readPermissions(paths: target.paths) {
            try await self.request(SftpStatReply.self, $0, scope: scope, in: pane)
        }
    }

    private func request<Reply: Decodable & Sendable>(_ type: Reply.Type, _ request: SftpAdvancedRequest,
                                                     scope: SftpAdvancedScope, in pane: IndependentFilePaneModel) async throws -> Reply {
        guard current(in: pane), self.scope == scope else { throw RemoteClientFile.destinationChanged }
        return try await IndependentFileAPI.permissions(type, request, scope: scope, workspace: pane.workspace)
    }
}
