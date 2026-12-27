import Foundation
import Observation

/// Owns a file-only SSH connection. Closing the control socket invalidates
/// the server-side attachment and any pending permission grant on it.
@MainActor @Observable
final class BrowserFileLink {
    private struct Welcome: Decodable {
        let type: String
        let id: UUID?
        let host: String?
        let hostKey: String?
    }

    private(set) var isConnected = false
    private(set) var hostKey: String?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var network: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var api: TerminalFileAPI?
    @ObservationIgnored var onDisconnect: (() -> Void)?

    func open(workspace: Workspace, route: SharedHostRoute, revision: UUID) async throws -> TerminalFileAPI {
        close()
        let ticket = generation
        let host = route.host.name
        let frozen = RemoteEditorRoutePayload(route: route)
        func current() -> Bool {
            generation == ticket && workspace.hostRevision == revision && workspace.available &&
                workspace.supportsShared("sftp.browser.attach") &&
                workspace.sharedHostRoute(host).map(RemoteEditorRoutePayload.init) == frozen
        }
        guard current() else { throw RemoteClientFile.destinationChanged }
        let (daemon, _) = try workspace.managementService(true, revision: revision)
        let request = try await daemon.fileAttachmentRequest(host: host, revision: revision, route: frozen)
        try Task.checkCancellation()
        guard current() else { throw RemoteClientFile.destinationChanged }
        let session = Daemon.session(requestTimeout: 30)
        let ws = session.webSocketTask(with: request)
        network = session
        socket = ws
        ws.resume()
        do {
            let message = try await withTaskCancellationHandler {
                try await ws.receive()
            } onCancel: {
                ws.cancel(with: .goingAway, reason: nil)
            }
            try Task.checkCancellation()
            guard case let .string(text) = message else { throw RemoteClientFile.invalidReply }
            let welcome = try Daemon.decode(Welcome.self, from: Data(text.utf8))
            guard welcome.type == "files", let id = welcome.id, welcome.host == host,
                  let key = welcome.hostKey, !key.isEmpty else { throw RemoteClientFile.invalidReply }
            guard current() else { throw RemoteClientFile.destinationChanged }
            let result = TerminalFileAPI(daemon: daemon, revision: revision, terminal: id,
                capabilities: workspace.hostCapabilities,
                remoteHost: workspace.remoteServiceName == nil ? nil : host,
                expectedRoute: frozen, recoveryScope: workspace.browserRecoveryScope)
            api = result
            hostKey = key
            isConnected = true
            monitor = Task { [weak self] in
                _ = try? await ws.receive()
                guard !Task.isCancelled, let self, self.generation == ticket else { return }
                self.close()
                self.onDisconnect?()
            }
            return result
        } catch {
            if generation == ticket { close() }
            throw error
        }
    }

    func close() {
        generation = UUID()
        monitor?.cancel()
        monitor = nil
        api?.invalidate()
        api = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        network?.invalidateAndCancel()
        network = nil
        isConnected = false
        hostKey = nil
    }

    deinit {
        monitor?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        network?.invalidateAndCancel()
    }
}
