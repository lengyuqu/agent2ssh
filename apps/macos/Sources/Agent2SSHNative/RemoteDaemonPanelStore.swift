import Foundation
import Observation

struct RemoteDaemonExecutionPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let service: RemoteDaemonService
    let host: Host
    let command: String
    let revision: RemoteDaemonRegistryRevision?
    let selectionEpoch: UUID
}

@MainActor @Observable
final class RemoteDaemonPanelStore {
    enum Read: Equatable {
        case catalog, summary, diagnostics, hosts, version
    }

    struct Receipt {
        let plan: RemoteDaemonExecutionPlan
        let result: RemoteDaemonCLI.Execution
    }

    private let cli: RemoteDaemonCLI?
    private var catalog: RemoteDaemonCLI.Catalog?
    private var selectionEpoch = UUID()
    private var readToken: UUID?
    private(set) var reading: Read?

    private(set) var serviceAlias: String?
    private(set) var hostAlias: String?
    private(set) var hostProfiles: [Host]?
    private(set) var summary: RemoteDaemonSummary?
    private(set) var diagnostics: RemoteDaemonDiagnostic?
    private(set) var versionError: RemoteDaemonIssue?
    private(set) var versionLocationError: String?
    private(set) var pending: RemoteDaemonExecutionPlan?
    private(set) var submitting: RemoteDaemonExecutionPlan?
    private(set) var checking = false
    private(set) var receipt: Receipt?
    private(set) var error: RemoteDaemonIssue?
    var command = "" {
        didSet { if command != oldValue { invalidatePreview() } }
    }

    init(cli: RemoteDaemonCLI? = RemoteDaemonCLI.bundled()) {
        self.cli = cli
    }

    var loaded: Bool { catalog != nil }
    var localService: RemoteDaemonService? { catalog?.services.first(where: \.isLocal) }
    var remoteServices: [RemoteDaemonService] { catalog?.services.filter { !$0.isLocal } ?? [] }
    var service: RemoteDaemonService? { remoteServices.first { $0.alias == serviceAlias } }
    var host: Host? { hostProfiles?.first { $0.name == hostAlias } }
    var busy: Bool { checking || submitting != nil }
    var commandFits: Bool { command.utf8.count <= 16 * 1024 && !command.contains("\0") }
    var canExecute: Bool { versionError == nil && service?.canExecute == true }
    var canPreview: Bool {
        canExecute && host != nil && !busy && reading == nil && commandFits
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func selectService(_ alias: String?) {
        versionLocationError = nil
        guard alias != serviceAlias else { return }
        serviceAlias = alias
        clearServiceData()
        error = nil
    }

    func selectHost(_ alias: String?) {
        guard alias != hostAlias else { return }
        hostAlias = alias
        invalidatePreview()
    }

    func locateVersion(alias: String?) async {
        if alias != nil || !loaded { await read(.catalog) }
        guard !Task.isCancelled, let alias, loaded else { return }
        guard remoteServices.contains(where: { $0.alias == alias }) else {
            selectService(nil)
            versionLocationError = L("找不到远程服务「\(alias)」。请从服务列表选择。")
            return
        }
        selectService(alias)
    }

    func read(_ action: Read) async {
        guard reading == nil else { return }
        guard let cli else {
            error = .missingHelper
            return
        }
        let target = service
        guard action == .catalog || target != nil else { return }
        let revision = catalog?.revision
        let token = UUID()
        reading = action
        readToken = token
        error = nil
        // Refreshing the service or its hosts invalidates the current selection
        // before making the request. Read-only diagnostics leave host choices.
        switch action {
        case .catalog:
            catalog = nil
            hostProfiles = nil
            hostAlias = nil
            summary = nil
            diagnostics = nil
            versionError = nil
            versionLocationError = nil
            invalidatePreview()
        case .hosts:
            hostProfiles = nil
            hostAlias = nil
            invalidatePreview()
        case .summary: summary = nil
        case .diagnostics: diagnostics = nil
        case .version: versionError = nil
        }
        defer {
            if readToken == token {
                readToken = nil
                reading = nil
            }
        }
        do {
            switch action {
            case .catalog:
                let fresh = try await cli.catalog()
                guard readToken == token else { return }
                catalog = fresh
                if service == nil { serviceAlias = nil }
            case .hosts:
                guard let target else { return }
                let profiles = try await cli.hosts(for: target, revision: revision)
                guard readToken == token else { return }
                hostProfiles = profiles
            case .summary:
                guard let target else { return }
                let value = try await cli.summary(for: target, revision: revision)
                guard readToken == token else { return }
                summary = value
            case .diagnostics:
                guard let target else { return }
                let value = try await cli.diagnostics(for: target, revision: revision)
                guard readToken == token else { return }
                diagnostics = value
            case .version:
                guard let target, let catalog else { return }
                let value = try await cli.version(for: target, revision: revision)
                guard readToken == token else { return }
                self.catalog = RemoteDaemonCLI.Catalog(
                    services: catalog.services.map { $0.alias == target.alias ? $0.withCompatibility(value) : $0 },
                    revision: catalog.revision
                )
                if target.versionCompatibility != value { invalidatePreview() }
            }
        } catch {
            guard readToken == token else { return }
            let issue = error as? RemoteDaemonIssue ?? .unavailable
            if action == .version && issue != .configurationChanged && issue != .configurationUnreadable {
                versionError = issue
                invalidatePreview()
            } else {
                report(issue)
            }
        }
    }

    func preview() {
        guard canPreview, let service, let host else { return }
        error = nil
        pending = RemoteDaemonExecutionPlan(service: service, host: host, command: command,
                                            revision: catalog?.revision, selectionEpoch: selectionEpoch)
    }

    func cancelPreview() {
        pending = nil
    }

    func checkPreview(_ id: UUID) async {
        guard let plan = pending, id == plan.id, let cli else { return }
        do {
            let revision = try await cli.registryRevision()
            guard pending?.id == id else { return }
            if revision != plan.revision { report(RemoteDaemonIssue.configurationChanged) }
        } catch {
            guard pending?.id == id else { return }
            report(error)
        }
    }

    func confirm(_ id: UUID) async {
        guard let cli, let plan = pending, plan.id == id, !busy, reading == nil else { return }
        // Consume the confirmation before the first await. Even a second click
        // scheduled in the same event loop turn cannot submit it again.
        pending = nil
        error = nil
        checking = true
        defer {
            checking = false
            submitting = nil
        }
        do {
            let fresh = try await cli.hosts(for: plan.service, revision: plan.revision)
            guard plan.selectionEpoch == selectionEpoch else {
                error = .targetChanged
                return
            }
            guard let current = fresh.first(where: { $0.name == plan.host.name }),
                  !current.changesConnection(from: plan.host) else {
                throw RemoteDaemonIssue.targetChanged
            }

            checking = false
            submitting = plan
            let result = try await cli.execute(plan)
            receipt = Receipt(plan: plan, result: result)
        } catch let issue as RemoteDaemonIssue {
            switch issue {
            case .timedOut where submitting != nil, .unavailable where submitting != nil:
                receipt = Receipt(plan: plan, result: .init(status: .unknown, actualCommand: nil,
                                                            stdout: "", stderr: "", truncated: false))
            default:
                report(issue)
            }
        } catch {
            report(error)
        }
    }

    func invalidateRegistry() {
        catalog = nil
        clearServiceData()
        error = nil
    }

    private func invalidatePreview() {
        selectionEpoch = UUID()
        pending = nil
    }

    private func clearServiceData() {
        readToken = nil
        reading = nil
        hostProfiles = nil
        hostAlias = nil
        summary = nil
        diagnostics = nil
        versionError = nil
        versionLocationError = nil
        invalidatePreview()
    }

    private func report(_ error: any Error) {
        let issue = error as? RemoteDaemonIssue ?? .unavailable
        switch issue {
        case .configurationChanged, .configurationUnreadable:
            catalog = nil
            clearServiceData()
        case .targetChanged:
            hostProfiles = nil
            hostAlias = nil
            invalidatePreview()
        default: break
        }
        self.error = issue
    }
}
