import Foundation
import Observation

struct LocalSystemTrustTarget: Equatable {
    let alias: String
    let hostName: String
    let port: Int
    private let instance: UUID
    private let revision: UUID?

    @MainActor
    init(workspace: Workspace, host: Host) {
        alias = host.name
        hostName = host.host
        port = host.port ?? 22
        instance = workspace.instanceToken
        revision = workspace.hostRevision
    }

    @MainActor
    func matches(_ workspace: Workspace) -> Bool {
        workspace.canForgetSystemTrust && workspace.isPresentedService
            && instance == workspace.instanceToken && revision != nil && revision == workspace.hostRevision
            && matches(hosts: workspace.hosts)
    }

    func matches(hosts: [Host]) -> Bool {
        !hostName.isEmpty && (1...65535).contains(port)
            && hosts.filter { $0.name == alias }.map { $0.host == hostName && ($0.port ?? 22) == port } == [true]
    }
}

@MainActor @Observable
final class SystemTrustDraft {
    var hostName = "" { didSet { if hostName != oldValue { inputChanged() } } }
    var portText = "22" { didSet { if portText != oldValue { inputChanged() } } }
    private(set) var preview: SystemTrustResult?
    private(set) var previewHostRevision: UUID?
    var busy = false
    var message: String?
    private(set) var prefillRefused = false
    private(set) var target: LocalSystemTrustTarget?
    private(set) var revealID: UUID?

    var port: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(value) else { return nil }
        return value
    }

    func reveal(_ request: LocalSystemTrustTarget) {
        revealID = UUID()
        if request == target { return }
        let editable = target != nil || (hostName.isEmpty && portText == "22")
        guard !busy, preview == nil, editable else {
            prefillRefused = true
            return
        }
        hostName = request.hostName
        portText = String(request.port)
        target = request
        prefillRefused = false
    }

    func setPreview(_ result: SystemTrustResult?, hostRevision: UUID? = nil) {
        preview = result
        previewHostRevision = result == nil ? nil : hostRevision
    }

    private func inputChanged() {
        target = nil
        setPreview(nil)
        message = nil
        prefillRefused = false
    }
}
