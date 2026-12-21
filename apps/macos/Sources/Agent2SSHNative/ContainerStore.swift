import Foundation
import Observation

struct ContainerStartPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let runtime: ContainerRuntimeInfo
    let epoch: UUID
}

/// PM21: read-only container discovery for the activity page's 容器 segment.
///
/// Nothing here starts a runtime automatically, starts/stops/deletes a
/// container, or executes a container command. The only write is the explicit,
/// confirmed `POST /containers/start-service` the user asks for from a runtime
/// that reports its service as not running.
@MainActor @Observable
final class ContainerStore {
    enum Busy: Equatable, Sendable {
        case start(String)
    }

    @ObservationIgnored private var service: (any ContainerService)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    var bound: Bool { service != nil }
    var supported: Bool { bound && capabilities.contains("containers.discover") }

    private(set) var state: P3SectionState = .unknown

    private(set) var runtimes: [ContainerRuntimeInfo] = []
    private(set) var selectedRuntime: String?
    private(set) var runtimesReason: String?
    private(set) var runtimesLoaded = false
    private(set) var runtimesLoading = false
    private(set) var runtimesError: String?

    private(set) var containers: [ContainerDiscoveryTarget] = []
    private(set) var containersReason: String?
    private(set) var containersLoaded = false
    private(set) var containersLoading = false
    private(set) var containersError: String?

    private(set) var busy: Busy?
    private(set) var pendingStart: ContainerStartPlan?
    private(set) var notice: String?
    private(set) var actionError: String?

    /// Filter selection: `"auto"` lets the daemon pick; otherwise a runtime id.
    var runtimeFilter = "auto"
    /// Whether stopped containers should be requested from the daemon.
    var includeStopped = false
    var searchText = ""

    @ObservationIgnored private var listGeneration = UUID()
    @ObservationIgnored private var listTask: Task<Void, Never>?

    // MARK: Derived state

    var availableRuntimes: [ContainerRuntimeInfo] {
        runtimes.filter { $0.supported && $0.available }
    }

    /// No runtime installed (or none supported on this host).
    var hasNoRuntime: Bool {
        runtimesLoaded && !runtimes.contains(where: { $0.available })
    }

    /// Installed runtimes whose background service is reported as not running.
    var stoppedServiceRuntimes: [ContainerRuntimeInfo] {
        availableRuntimes.filter { $0.serviceRunning == false }
    }

    var startableRuntimes: [ContainerRuntimeInfo] {
        runtimes.filter(\.canStartService)
    }

    var filteredContainers: [ContainerDiscoveryTarget] {
        let words = searchText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return containers }
        return containers.filter { target in
            let fields = [target.containerName, target.containerId, target.image, target.status,
                          target.platform, target.context, target.namespace ?? "", target.id]
            return words.allSatisfy { word in
                fields.contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
    }

    /// Daemon's automatic selection, for the picker summary.
    var autoRuntimeTitle: String {
        if let selectedRuntime,
           let info = runtimes.first(where: { $0.runtime == selectedRuntime }) {
            return L("自动（\(info.displayName)）")
        }
        return L("自动")
    }

    var activeRuntimeTitle: String {
        if runtimeFilter == "auto" { return autoRuntimeTitle }
        return runtimes.first(where: { $0.runtime == runtimeFilter })?.displayName ?? runtimeFilter
    }

    // MARK: Binding

    func bind(_ service: (any ContainerService)?, revision: UUID?, capabilities: Set<String>) {
        guard let service, let revision else {
            if self.service != nil || self.revision != nil { clearInstanceState() }
            self.service = nil
            self.revision = nil
            self.capabilities = []
            return
        }
        if self.revision != revision || self.service == nil {
            clearInstanceState()
            self.revision = revision
        }
        self.service = service
        self.capabilities = capabilities
    }

    func reset() {
        clearInstanceState()
        service = nil
        revision = nil
        capabilities = []
    }

    private func clearInstanceState() {
        epoch = UUID()
        state = .unknown
        runtimes = []
        selectedRuntime = nil
        runtimesReason = nil
        runtimesLoaded = false
        runtimesLoading = false
        runtimesError = nil
        containers = []
        containersReason = nil
        containersLoaded = false
        containersLoading = false
        containersError = nil
        busy = nil
        pendingStart = nil
        notice = nil
        actionError = nil
        runtimeFilter = "auto"
        includeStopped = false
        searchText = ""
        listTask?.cancel()
        listTask = nil
        listGeneration = UUID()
    }

    // MARK: Loading

    func loadIfNeeded() async {
        guard supported, !runtimesLoaded, !runtimesLoading else { return }
        await loadRuntimes()
    }

    func refresh() async {
        // `loadRuntimes(force: true)` reloads the container list with the same
        // force flag, so a single call refreshes both without a duplicate probe.
        await loadRuntimes(force: true)
    }

    func loadRuntimes(force: Bool = false) async {
        guard bound else { return }
        guard supported else {
            state = .unsupported
            return
        }
        guard let service, !runtimesLoading else { return }
        if runtimesLoaded && !force { return }
        let current = epoch
        runtimesLoading = true
        defer { if current == epoch { runtimesLoading = false } }
        do {
            let response = try await service.containerRuntimes()
            guard current == epoch else { return }
            runtimes = response.runtimes
            selectedRuntime = response.selected
            runtimesReason = response.reason
            runtimesLoaded = true
            runtimesError = nil
            state = .ready
            if runtimeFilter != "auto",
               !response.runtimes.contains(where: { $0.runtime == runtimeFilter && $0.available }) {
                runtimeFilter = "auto"
            }
            await loadContainers(force: force)
        } catch {
            guard current == epoch else { return }
            let classified = P3SectionState.classify(error, subject: L("容器发现"))
            if state != .ready { state = classified.state }
            runtimesError = classified.message
        }
    }

    func loadContainers(force: Bool = false) async {
        guard bound, supported, state == .ready, let service else { return }
        if containersLoaded && !force && !containersLoading { return }
        listTask?.cancel()
        let generation = UUID()
        listGeneration = generation
        let current = epoch
        let include = includeStopped
        let runtime = runtimeFilter == "auto" ? nil : runtimeFilter
        containersLoading = true
        containersError = nil
        let task = Task { [weak self] in
            do {
                let response = try await service.containers(includeStopped: include, runtime: runtime)
                guard !Task.isCancelled, let self, current == self.epoch,
                      generation == self.listGeneration else { return }
                self.containers = response.containers
                self.containersReason = response.reason
                self.containersLoaded = true
                self.containersError = nil
                self.containersLoading = false
            } catch {
                guard !Task.isCancelled, let self, current == self.epoch,
                      generation == self.listGeneration else { return }
                let failure = P3RequestFailure.classify(error)
                self.containersError = Self.listFailureMessage(failure)
                self.containersReason = nil
                self.containersLoading = false
            }
        }
        listTask = task
        await task.value
    }

    private static func listFailureMessage(_ failure: P3RequestFailure) -> String {
        switch failure {
        case .offline:
            return L("daemon 未连接，无法读取容器列表。")
        case .unauthorized:
            return L("当前令牌无权读取容器列表：需要不受限的管理员令牌。")
        case .unsupported:
            return L("当前 daemon 不支持容器发现接口。")
        case .invalid(let detail):
            if detail.lowercased().contains("timed out") {
                return L("容器运行时探测超时：\(detail)")
            }
            return L("容器列表读取失败：\(detail)")
        case .resultUnknown(let detail):
            return L("读取容器列表时连接中断：\(detail)")
        case .conflict(let detail), .remote(let detail), .failed(let detail):
            return L("容器列表读取失败：\(detail)")
        }
    }

    // MARK: Start service (explicit confirmation only)

    func beginStartService(_ runtime: ContainerRuntimeInfo) {
        guard supported, bound, state == .ready, busy == nil, pendingStart == nil else { return }
        guard let current = runtimes.first(where: { $0.runtime == runtime.runtime }) else {
            actionError = L("该运行时已不在当前列表中，请刷新后再试。")
            return
        }
        guard current.canStartService else {
            actionError = L("该运行时没有可启动的后台服务，或服务已在运行。")
            return
        }
        pendingStart = ContainerStartPlan(runtime: current, epoch: epoch)
    }

    func cancelStart() {
        pendingStart = nil
    }

    @discardableResult
    func confirmStart() async -> Bool {
        guard busy == nil, let plan = pendingStart else { return false }
        pendingStart = nil
        guard plan.epoch == epoch else {
            actionError = L("daemon 实例已变化，旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        guard supported, bound, state == .ready, let service else {
            actionError = L("当前没有可用的容器发现接口，未发送请求。")
            return false
        }
        guard let current = runtimes.first(where: { $0.runtime == plan.runtime.runtime }) else {
            actionError = L("运行时已不在当前列表中，旧确认已失效，未发送请求。")
            return false
        }
        guard current.canStartService else {
            actionError = L("服务状态已变化（可能已在运行），旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        guard current.startCommand == plan.runtime.startCommand else {
            actionError = L("启动命令已变化，旧确认已失效，未发送请求。请刷新后重新选择。")
            return false
        }
        let startedEpoch = epoch
        let name = current.displayName
        busy = .start(current.runtime)
        notice = nil
        actionError = nil
        defer { if startedEpoch == epoch { busy = nil } }
        do {
            let result = try await service.startContainerService(runtime: current.runtime)
            guard startedEpoch == epoch else { return true }
            notice = result.started
                ? L("已启动 \(result.displayName) 服务。不会自动启动任何容器。")
                : L("\(result.displayName) 服务已在运行，未重复启动。")
            await loadRuntimes(force: true)
            return true
        } catch {
            guard startedEpoch == epoch else { return true }
            let failure = P3RequestFailure.classify(error)
            if failure.isUnknown {
                actionError = L("启动服务结果待确认：已重新读取运行时状态供核对，未自动重发。")
                await loadRuntimes(force: true)
            } else if failure.isPermission {
                actionError = L("当前令牌无权启动容器服务：需要不受限的管理员令牌。")
            } else {
                actionError = L("启动 \(name) 服务失败：\(failure.daemonMessage)")
                await loadRuntimes(force: true)
            }
            return true
        }
    }
}
