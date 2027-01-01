import Foundation
import Observation

@MainActor @Observable
final class RemoteWorkflowStore {
    private let management: DaemonManagementCLI?
    private(set) var registry: RemoteRegistrySnapshot?
    private(set) var hasRegisteredServices = false
    @ObservationIgnored private var availabilityRead: UUID?
    @ObservationIgnored private var readingRegistry = false
    private(set) var active: Workspace?
    private var selectionError: String?
    private var connectionError: String?
    private var refreshing = false
    var error: String? { selectionError ?? connectionError }
    @ObservationIgnored var onLocalReady: (@MainActor () -> Void)?
    private(set) var busy = false {
        didSet { if !busy && active == nil { onLocalReady?() } }
    }
    private(set) var needsReselection = false

    init(management: DaemonManagementCLI? = DaemonManagementCLI.bundled()) {
        self.management = management
    }

    func seedActiveForTest(_ workspace: Workspace?) {
        active = workspace
    }

    // A background check must not block local commands or change the registry
    // revision used to bind an active remote workspace.
    func refreshServiceAvailability(afterConfigurationChange: Bool = false) async {
        // Opening the picker owns its read. An observed configuration change
        // can supersede it, and must then supply the list to the open picker.
        guard !readingRegistry || afterConfigurationChange else { return }
        let populatePicker = afterConfigurationChange && (readingRegistry || registry != nil)
        let id = UUID()
        availabilityRead = id
        guard let management, let snapshot = try? await management.registry(),
              !Task.isCancelled, availabilityRead == id else { return }
        hasRegisteredServices = !snapshot.entries.isEmpty
        if populatePicker {
            registry = snapshot
            selectionError = nil
        }
    }

    private func invalidateRegistryAvailability() {
        availabilityRead = nil
        registry = nil
        hasRegisteredServices = false
    }

    func refreshRegistry() async {
        guard !busy else { return }
        busy = true
        readingRegistry = true
        defer {
            readingRegistry = false
            busy = false
        }
        let id = UUID()
        availabilityRead = id
        do {
            guard let management else { throw DaemonManagementIssue.missingHelper }
            let snapshot = try await management.registry()
            guard !Task.isCancelled, availabilityRead == id else { return }
            registry = snapshot
            hasRegisteredServices = !snapshot.entries.isEmpty
            selectionError = nil
        } catch {
            guard !Task.isCancelled, availabilityRead == id else { return }
            selectionError = (error as? DaemonManagementIssue)?.message ?? error.localizedDescription
        }
    }

    func select(_ entry: RemoteRegistrySnapshot.Entry, from local: Workspace,
                confirmLeaving: (Workspace) -> Bool) async {
        guard !busy, let registry, registry.entries.contains(entry) else { return }
        let leaving = active
        let current = leaving ?? local
        guard current.fileBrowser.prepareToLeave(current) else { return }
        let confirmedQuickSession = current.quickTerminal.session?.id
        let confirmedFileTransfer = current.fileBrowser.transfer?.id
        if leaving != nil || current.fileBrowser.transferring {
            guard confirmLeaving(current) else { return }
        } else {
            guard local.quickTerminal.confirmClosing(closeLabel: L("切换服务")) else { return }
        }
        busy = true
        selectionError = nil
        defer {
            busy = false
            if let active, active !== leaving {
                active.refreshRemoteConnections()
                if let health = active.daemonHealth { active.configureRemoteCredentials(health: health) }
            }
        }
        do {
            let workspace = try await local.remoteWorkspace(alias: entry.alias, registry: registry.revision)
            guard current.fileBrowser.prepareToLeave(current) else {
                workspace.stop()
                return
            }
            let quickChanged = current.quickTerminal.session.map { $0.id != confirmedQuickSession } ?? false
            let newTransfer = current.fileBrowser.transfer.map { $0.id != confirmedFileTransfer } ?? false
            if (quickChanged || newTransfer), !confirmLeaving(current) {
                workspace.stop()
                return
            }
            leaving?.stop()
            local.fileBrowser.close()
            local.quickTerminal.close()
            local.tabs.displayed = false
            self.active = workspace
            needsReselection = false
            workspace.updateRemoteEventStream()
            connectionError = nil
        } catch {
            selectionError = Self.message(error)
            if (error as? DaemonError)?.code == "remote_registry_changed" {
                invalidateRegistryAvailability()
                await refreshServiceAvailability()
            }
        }
    }

    func refreshActive(refresh: (Workspace) async throws -> Void = { try await $0.refreshRemoteWorkflow() }) async {
        guard !busy, !refreshing, !needsReselection, let active else { return }
        refreshing = true
        defer { refreshing = false }
        let retryDelays: [Duration] = [.milliseconds(350), .seconds(1), .seconds(2)]
        for attempt in 0...retryDelays.count {
            guard !Task.isCancelled, self.active === active else { return }
            do {
                try await refresh(active)
                guard !Task.isCancelled, self.active === active else { return }
                connectionError = nil
                active.refreshRemoteConnections()
                return
            } catch {
                guard !Task.isCancelled, self.active === active else { return }
                let code = (error as? DaemonError)?.code
                needsReselection = code == "remote_registry_changed" || code == "remote_instance_changed"
                let retry = attempt < retryDelays.count && Self.isTransient(error)
                // A health or inventory read can fail while an already attached
                // terminal still has a usable WebSocket. Let it report its own
                // loss during the brief recovery window.
                active.markRemoteOffline(preserveTerminals: retry)
                connectionError = Self.message(error)
                if code == "remote_registry_changed" {
                    invalidateRegistryAvailability()
                    await refreshServiceAvailability()
                }
                guard retry else { return }
                do { try await Task.sleep(for: retryDelays[attempt]) } catch { return }
            }
        }
    }

    func returnToLocal(_ local: Workspace, confirmLeaving: (Workspace) -> Bool) {
        guard !busy, let active, active.fileBrowser.prepareToLeave(active), confirmLeaving(active) else { return }
        active.stop()
        self.active = nil
        needsReselection = false
        selectionError = nil
        connectionError = nil
        local.tabs.displayed = true
        onLocalReady?()
    }

    func stop() {
        active?.stop()
        active = nil
    }

    private static func isTransient(_ error: any Error) -> Bool {
        if let error = error as? DaemonError { return error.code == "remote_unavailable" }
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet, .timedOut:
            return true
        default:
            return false
        }
    }

    private static func message(_ error: any Error) -> String {
        switch (error as? DaemonError)?.code {
        case "remote_workflow_unsupported":
            L("此远程 daemon 版本不支持实例绑定。可在设置中使用现有单机代执行。")
        case "remote_registry_changed":
            L("远程服务登记已变化。请刷新服务列表并重新选择。")
        case "remote_instance_changed":
            L("远程服务身份已变化。请重新选择。")
        case "remote_unavailable":
            L("已失去与所选远程服务的连接。已提交操作可能仍在运行，请查该服务的任务和目标。")
        default:
            error.localizedDescription
        }
    }
}
