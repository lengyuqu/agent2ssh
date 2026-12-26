import Foundation
import Observation

struct ContainerStartPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let runtime: ContainerRuntimeInfo
    let epoch: UUID
}

/// PM21: read-only container discovery for the activity page's 容器 segment.
///
/// Runtime discovery is shared by the activity page and the execution window.
/// The captured execution itself is submitted by the execution workbench.
@MainActor @Observable
final class ContainerStore {
    enum Busy: Equatable, Sendable {
        case start(String)
    }

    @ObservationIgnored private var service: (any ContainerService)?
    @ObservationIgnored private var launcher: (any ContainerTerminalLaunching)?
    private(set) var revision: UUID?
    private(set) var capabilities: Set<String> = []
    @ObservationIgnored private(set) var epoch = UUID()

    var bound: Bool { service != nil }
    var supported: Bool { bound && capabilities.contains("containers.discover") }

    var supportsCapture: Bool { supported && capabilities.contains("containers.capture-target") }
    private(set) var captureChoices: [ContainerDiscoveryTarget] = []
    private(set) var captureLoading = false
    private(set) var captureFailure: String?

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

    /// F43: the target whose terminal request is currently in flight. Non-nil
    /// disables every "open in terminal" action, so a double click cannot
    /// spawn two discovery/launch helpers or two Terminal windows.
    private(set) var launchingTargetID: String?
    /// Honest feedback after the helper confirmed the handoff to Terminal.app:
    /// only "requested", never "entered the container".
    private(set) var launchNotice: String?
    /// Last refusal/failure reason for opening a terminal; kept alongside the
    /// copyable command so the user can still fall back to a manual copy.
    private(set) var launchError: String?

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

    /// The macOS adapter is app-scoped and survives daemon re-binds; only the
    /// daemon-derived discovery state is cleared on a generation change.
    func bindLauncher(_ launcher: (any ContainerTerminalLaunching)?) {
        self.launcher = launcher
    }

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
        captureChoices = []
        captureLoading = false
        captureFailure = nil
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
        launchingTargetID = nil
        launchNotice = nil
        launchError = nil
        runtimeFilter = "auto"
        includeStopped = false
        searchText = ""
        listTask?.cancel()
        listTask = nil
        listGeneration = UUID()
    }

    func captureIssue(for target: ContainerDiscoveryTarget) -> String? {
        guard ["docker", "apple", "wslc"].contains(target.platform) else {
            return L("此运行时仅支持交互终端。")
        }
        guard supportsCapture else { return L("当前 daemon 不支持核对容器身份后执行。") }
        let status = target.status.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let running = status == "running" || (target.platform != "apple"
            && (status == "up" || status.hasPrefix("up ") || status.hasPrefix("up\t"))
            && !status.contains("paused"))
        guard running else { return L("容器当前未在运行。") }
        guard !(target.platform == "apple" && (target.instanceId ?? "").isEmpty) else {
            return L("Apple container 未报告实例身份，请刷新后重新选择。")
        }
        if let issue = ContainerTerminalRequest(target: target).validationIssue { return issue }
        return nil
    }

    /// Independent of the Containers page's runtime, search and stopped filters.
    func refreshCaptureChoices() async {
        guard supportsCapture, !captureLoading, let service else { return }
        let current = epoch
        captureLoading = true
        defer { if current == epoch { captureLoading = false } }
        do {
            let response = try await service.containers(includeStopped: false, runtime: nil)
            guard current == epoch, !Task.isCancelled else { return }
            captureChoices = response.containers
            captureFailure = response.reason
        } catch {
            guard current == epoch, !Task.isCancelled else { return }
            captureChoices = []
            captureFailure = Self.listFailureMessage(P3RequestFailure.classify(error))
        }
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

    // MARK: Open in Terminal (F43)

    /// Request Terminal.app to open the clicked container's interactive shell.
    ///
    /// The target snapshot is captured here; the bundled CLI then re-discovers
    /// and re-verifies the exact target before launching. Only one request may
    /// be in flight, and a late result from an old daemon epoch is dropped.
    func openInTerminal(_ target: ContainerDiscoveryTarget) async {
        guard supported, bound, state == .ready else {
            launchNotice = nil
            launchError = L("当前没有可用的容器列表，未请求打开终端。")
            return
        }
        guard launchingTargetID == nil else { return }
        guard let launcher else {
            launchNotice = nil
            launchError = L("无法打开终端：随包 CLI 适配器未绑定。未请求打开终端；仍可手动复制 exec 命令。")
            return
        }
        let request = ContainerTerminalRequest(target: target)
        if let issue = request.validationIssue {
            launchNotice = nil
            launchError = L("无法可靠识别该容器目标：\(issue)。未请求打开终端；仍可手动复制 exec 命令。")
            return
        }
        let planEpoch = epoch
        let name = target.containerName
        launchingTargetID = target.id
        launchNotice = nil
        launchError = nil
        defer {
            if planEpoch == epoch { launchingTargetID = nil }
        }
        let result = await launcher.openInTerminal(request)
        guard planEpoch == epoch else {
            // The daemon instance changed while the helper was running. This
            // result belongs to the previous generation; do not write its
            // notice/error into the new state.
            return
        }
        switch result {
        case .success:
            launchError = nil
            launchNotice = L("已请求在 Terminal.app 中打开 \(name)。这只表示打开请求已交给系统终端，不代表已进入容器；请在终端窗口检查。")
        case .failure(let failure):
            launchNotice = nil
            launchError = Self.launchFailureMessage(failure, name: name)
        }
    }

    private static func launchFailureMessage(_ failure: ContainerTerminalFailure,
                                             name: String) -> String {
        let detail = failure.detail.isEmpty ? L("无附加信息") : failure.detail
        switch failure.kind {
        case .helperMissing:
            return L("无法打开 \(name)：随包 CLI 缺失或不可执行（\(detail)）。未请求打开终端；仍可手动复制 exec 命令。")
        case .helperIncompatible:
            return L("无法打开 \(name)：随包 CLI 不兼容（\(detail)）。未请求打开终端；请使用匹配的应用构建，或手动复制 exec 命令。")
        case .runtimeUnavailable:
            return L("无法打开 \(name)：容器运行时不可用（\(detail)）。未请求打开终端；请刷新列表或启动运行时服务后重试。")
        case .targetMissing:
            return L("无法打开 \(name)：目标已停止、消失或已重建（\(detail)）。未请求打开终端；请刷新列表后重新选择，并核对没有同名的新容器。")
        case .targetNotRunning:
            return L("无法打开 \(name)：目标当前未在运行（\(detail)）。未请求打开终端；请启动容器并刷新列表。")
        case .targetChanged:
            return L("无法打开 \(name)：目标与列表所见不一致（\(detail)）。为避免进入错误目标，未请求打开终端；请刷新后重试。")
        case .targetRecreated:
            return L("无法打开 \(name)：同名目标已被重建（\(detail)）。为避免进入新容器，未请求打开终端；请刷新列表后重新选择。")
        case .invalidTarget:
            return L("无法可靠识别 \(name)：\(detail)。未请求打开终端；仍可手动复制 exec 命令。")
        case .invalidArgv:
            return L("无法打开 \(name)：启动参数未通过校验（\(detail)）。未请求打开终端；仍可复制命令手动检查。")
        case .terminalLaunchFailed:
            return L("无法打开 \(name)：Terminal.app 启动失败（\(detail)）。未请求打开终端；可复制 exec 命令后在终端中手动运行。")
        case .protocolViolation, .processFailed:
            return L("无法打开 \(name)：随包 CLI 调用失败（\(detail)）。未请求打开终端；仍可手动复制 exec 命令。")
        }
    }
}
