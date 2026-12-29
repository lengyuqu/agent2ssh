import AppKit
import Foundation
import Observation
import SwiftUI

enum ExecutionMode: String, CaseIterable, Identifiable, Sendable {
    case single
    case batch
    case ping

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: L("单机执行")
        case .batch: L("批量执行")
        case .ping: L("连通性")
        }
    }
    var symbol: String {
        switch self {
        case .single: "play.rectangle"
        case .batch: "square.stack.3d.up"
        case .ping: "dot.radiowaves.left.and.right"
        }
    }
}

enum BatchResultTab: String, CaseIterable, Identifiable {
    case all
    case failed
    case compare

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: L("全部")
        case .failed: L("仅失败")
        case .compare: L("对比")
        }
    }
}

/// Where a single command runs.
///
/// A named local environment is a different shell, a
/// different working directory, different variables and possibly a prelude, so
/// collapsing it into `local` would run the command somewhere the user did not
/// choose. The associated value is the daemon's own id — `local:probe` — kept
/// verbatim, because that is the string `/local-exec` accepts and re-deriving it
/// is how `local:local:probe` gets sent.
enum SingleTarget: Hashable, Sendable {
    case unselected
    case host(String)
    case local
    case namedEnvironment(String)
    case container(ContainerCaptureTarget)

    /// The `host` field to submit, or nil when the target is not executable.
    ///
    /// `local` is its own string here rather than nil: nil is "no target", which
    /// is a different statement. PM10-R2a was caused by exactly that collapse.
    var hostField: String? {
        switch self {
        case .host(let name):
            // The daemon dispatches these exact IDs to local execution.
            name == "local" || name.hasPrefix("local:") ? nil : name
        case .unselected: nil
        case .local: "local"
        case .namedEnvironment(let id): id
        case .container(let target): target.host
        }
    }

    /// The host id an approval or audit row for this target would carry.
    ///
    /// Kept separate from `hostField` only in name: both are the daemon's
    /// identifier. Nil means "this target has no host identity", which is no
    /// longer any case — a target always names something.
    var hostName: String? { hostField }

    var title: String {
        switch self {
        case .host(let name): name
        case .unselected: L("请重新选择目标")
        case .local: L("本机（local）")
        case .namedEnvironment(let id): L("本机环境（\(id)）")
        case .container(let target): L("容器（\(target.name) · \(target.platform)）")
        }
    }

    var containerTarget: ContainerCaptureTarget? {
        if case .container(let target) = self { return target }
        return nil
    }

    /// Whether this target runs on the daemon's own machine.
    var isLocal: Bool {
        switch self {
        case .host, .unselected: false
        case .local, .namedEnvironment, .container: true
        }
    }
}

enum ExecutionPhase: Equatable, Sendable {
    case idle
    case checkingRisk
    /// The risk preview says this command will need a person's decision.
    ///
    /// This is a *prediction* about the request, not an observation of a card:
    /// the contract has no way to prove which pending card belongs to this run,
    /// so the run never claims to be waiting on one. It stays in this state
    /// while the request is in flight and leaves it only when the daemon
    /// answers — with the command's result, a rejection, or a timeout.
    case awaitingApproval
    case running
    case success
    case nonZeroExit(Int)
    case noExitCode
    case notExecuted(String)
    case batchFinished(successful: Int, failed: Int, skipped: Int)
    case pingFinished(reachable: Int, total: Int)
    case timedOut(String)
    case rejected(String)
    case serviceUnavailable(String)
    case failed(String)
    case unknown(String)

    var isActive: Bool {
        self == .awaitingApproval || self == .running
    }

    var title: String {
        switch self {
        case .idle: L("尚未执行")
        case .checkingRisk: L("正在检查风险")
        case .awaitingApproval: L("预计需要审批")
        case .running: L("正在执行")
        case .success: L("执行成功")
        case .nonZeroExit(let code): L("非零退出（\(code)）")
        case .noExitCode: L("已完成（无退出码）")
        case .notExecuted: L("未执行")
        case .batchFinished(let successful, let failed, let skipped):
            failed == 0 && skipped == 0 && successful > 0
                ? L("批量执行成功（\(successful) 台）")
                : L("批量执行完成：成功 \(successful) · 未确认成功 \(failed) · 跳过 \(skipped)")
        case .pingFinished(let reachable, let total): L("检查完成：\(reachable)/\(total) 可达")
        case .timedOut: L("执行超时")
        case .rejected: L("已拒绝")
        case .serviceUnavailable: L("服务不可用")
        case .failed: L("执行失败")
        case .unknown: L("执行结果未知")
        }
    }

    var detail: String? {
        switch self {
        case .timedOut(let message), .rejected(let message), .serviceUnavailable(let message),
             .failed(let message), .unknown(let message), .notExecuted(let message):
            message
        case .awaitingApproval:
            L("风险预览显示这条命令很可能需要人工决定，请求已提交。审批侧栏里同一主机上的待办请求可能属于本次执行，也可能属于其他客户端——本窗口无法从协议确认是哪一条，因此不会替你认定。请在审批侧栏按原请求核对后决定；批准只代表授权，实际结果以本窗口收到的响应为准。本窗口不会自动决定或重复提交。")
        case .running:
            L("本地请求进行中。关闭窗口或取消本地等待不会终止远端进程，也不会自动重发请求。")
        default:
            nil
        }
    }

    var workbenchDetail: String? {
        switch self {
        case .timedOut:
            L("已超过等待时间。请核对审计和目标主机后再决定是否重试。")
        case .rejected:
            L("请求未获执行授权。")
        case .serviceUnavailable:
            L("请检查所选服务的连接和执行权限。")
        case .failed:
            L("请查看技术详情中的失败原因。")
        case .unknown:
            L("命令可能已在目标上执行。请先核对审计，应用不会自动重发。")
        case .noExitCode:
            L("请在原服务核对审计和目标状态，再决定是否另行提交。")
        case .notExecuted:
            L("确认未执行。请查看原因，修正后可手动提交。")
        case .nonZeroExit:
            L("请查看退出码和输出，确认目标状态后再决定下一步。")
        case .awaitingApproval:
            L("请核对审批请求的目标和命令。批准后仍需等待执行结果。")
        default:
            detail
        }
    }

    var isFailure: Bool {
        switch self {
        case .timedOut, .rejected, .serviceUnavailable, .failed, .unknown, .nonZeroExit, .notExecuted: true
        default: false
        }
    }
}

struct RiskAssessment: Equatable {
    var checking = false
    var riskLevel: String?
    var requiresApproval = false
    var blocked = false
    var warnings: [String] = []
    var policy: HostPolicySummary? = nil
    var targets: [ExecPreviewTarget] = []
    var matchedRule: String? = nil
    var error: String? = nil
    var localTarget = false

    var isEmpty: Bool { !checking && riskLevel == nil && error == nil }

    func technicalDetails(isLocal: Bool) -> String? {
        var lines = [String]()
        if localTarget || isLocal {
            lines.append("/risk/check · /local-exec")
        } else if !isEmpty {
            lines.append("/exec/preview")
        }
        if let matchedRule, !matchedRule.isEmpty {
            lines.append(L("命中用户风险规则：\(matchedRule)"))
        }
        if let policies = policy?.policies, !policies.isEmpty {
            lines.append(L("适用审批策略：\(policies.joined(separator: L("、")))"))
        }
        if let error { lines.append(error) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

struct SingleRun: Identifiable, Equatable {
    let id: UUID
    let target: SingleTarget
    let request: ExecutionRequest
    let startedAt: Date
    let trace: ExecutionRunTrace
    var phase: ExecutionPhase
    var result: ExecResult?
    var error: String?
    var predictedApproval: Bool
    var failureEvidence: ExecFailureEvidence? = nil
    var userFailureMessage: String? = nil

    var failureTechnicalDetails: String? {
        guard result == nil, phase.isFailure, let error = error ?? phase.detail else { return nil }
        return ExecutionModel.failureTechnicalDetails(targets: [request.host], error: error, evidence: failureEvidence)
    }

    /// Set only when the protocol can prove a card belongs to this run. No such
    /// field exists today, so nothing sets it: a card on the same host is a
    /// host-level fact, not evidence about this run. Kept as the single place a
    /// future contract would flip.
    var approvalSeen = false
    /// True only when a decision on *this run's own* approval was confirmed.
    /// Never set from a card merely disappearing — an unrelated card going away
    /// says nothing about this request.
    var approvalDecisionObserved = false
    var finishedAt: Date?

    init(id: UUID = UUID(), target: SingleTarget, request: ExecutionRequest, startedAt: Date,
         phase: ExecutionPhase, predictedApproval: Bool, trace: ExecutionRunTrace = .unbound) {
        self.id = id
        self.target = target
        self.request = request
        self.startedAt = startedAt
        self.trace = trace
        self.phase = phase
        self.predictedApproval = predictedApproval
    }
}

struct BatchRun: Identifiable, Equatable {
    let id: UUID
    let targets: [String]
    let request: ExecMultiRequest
    let startedAt: Date
    let trace: ExecutionRunTrace
    var phase: ExecutionPhase
    var response: ExecMultiBatchResult?
    var error: String?
    var failureEvidence: ExecFailureEvidence?
    var predictedApproval: Bool

    var failureTechnicalDetails: String? {
        guard response == nil, phase.isFailure, let error = error ?? phase.detail else { return nil }
        return ExecutionModel.failureTechnicalDetails(targets: targets, error: error, evidence: failureEvidence)
    }

    /// Set only when the protocol can prove a card belongs to this run. No such
    /// field exists today, so nothing sets it: a card on the same host is a
    /// host-level fact, not evidence about this run. Kept as the single place a
    /// future contract would flip.
    var approvalSeen = false
    /// True only when a decision on *this run's own* approval was confirmed.
    /// Never set from a card merely disappearing — an unrelated card going away
    /// says nothing about this request.
    var approvalDecisionObserved = false
    var finishedAt: Date?

    init(id: UUID = UUID(), targets: [String], request: ExecMultiRequest, startedAt: Date,
         phase: ExecutionPhase, predictedApproval: Bool, trace: ExecutionRunTrace = .unbound) {
        self.id = id
        self.targets = targets
        self.request = request
        self.startedAt = startedAt
        self.trace = trace
        self.phase = phase
        self.predictedApproval = predictedApproval
    }
}

struct BatchResultRowViewState {
    let row: BatchResultRow
    let result: ExecResult?
    let error: String?
    let failureKind: ResultFailureKind
    let isFailure: Bool
    let missing: Bool
}

// MARK: - Host filtering

enum ExecutionHostFilter {
    static func filter(hosts: [Host], groups: [HostGroup], query: String,
                       group: String?, tag: String?) -> [Host] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let titleOf: (String?) -> String = { id in
            let key = id ?? "default"
            let name = groups.first { $0.id == key }?.name
            return key == "default" && (name == nil || name == "Default") ? L("默认分组") : (name ?? key)
        }
        return hosts.filter { host in
            if let group {
                let hostGroup = host.group ?? "default"
                if hostGroup != group { return false }
            }
            if let tag, !(host.tags ?? []).contains(tag) { return false }
            if words.isEmpty { return true }
            let fields = [host.name, host.host, host.user, host.group, host.env, host.role,
                          host.owner, titleOf(host.group)] + (host.tags ?? [])
            return words.allSatisfy { word in
                fields.contains { $0?.localizedCaseInsensitiveContains(word) == true }
            }
        }
    }

    static func sections(hosts: [Host], groups: [HostGroup], query: String,
                         group: String?, tag: String?) -> [HostSection] {
        HostDirectory(hosts: filter(hosts: hosts, groups: groups, query: query,
                                    group: group, tag: tag),
                      groups: groups, query: "").sections
    }
}

// MARK: - Model

@MainActor @Observable
final class ExecutionModel {
    let service: any ExecutionService
    private let previewDebounce: Duration

    private(set) var mode: ExecutionMode = .single
    var paletteBatchAction: RemotePaletteRequest.BatchAction?
    private(set) var hosts: [Host] = []
    private(set) var groups: [HostGroup] = []

    // Shared host lookup controls.
    private(set) var hostQuery = ""
    private(set) var groupFilter: String?
    private(set) var tagFilter: String?

    // Single target and draft.
    private(set) var singleTarget: SingleTarget = .local
    private(set) var consoleSSHHost: String?
    private(set) var singleTargetNeedsConfirmation = false
    private(set) var sshOnly = false
    @ObservationIgnored private var remoteAdvancedAvailable: (() -> Bool)?
    var allowsLocalTarget: Bool { !sshOnly || remoteAdvancedAvailable?() == true }
    var allowsPing: Bool { !sshOnly || remoteAdvancedAvailable?() == true }
    @ObservationIgnored private var sshRoute: ((String) -> RemoteEditorRoutePayload?)?
    /// The daemon's local environments, as last read. PM16.
    ///
    /// Held on the model because the picker and the validation both consult it:
    /// "is this environment still usable" has to have one answer, and a stale
    /// target must be refused rather than run.
    private(set) var localEnvironments = LocalEnvironmentCatalog.unavailable
    private(set) var localEnvironmentsLoading = false
    private(set) var localEnvironmentsError: String?
    /// True once the daemon's list has been read at least once for this instance.
    private(set) var localEnvironmentsLoaded = false
    private(set) var singleCommand = ""
    private(set) var singleTimeoutText = "60"
    var stdinText = ""
    private(set) var stdinFileURL: URL?
    private(set) var stdinFile: ExecutionStdinFile?
    private(set) var stdinFileLoading = false
    private(set) var stdinFileError: String?
    @ObservationIgnored private var stdinFileReadID: UUID?
    var maxOutputMiBText = "4"
    var maxOutputBytesText: String?
    var outputLimitUnit: ExecutionOutputUnit {
        maxOutputBytesText == nil ? .mebibytes : .bytes
    }
    var outputLimitError: String? {
        do { _ = try parsedOutputLimit(); return nil }
        catch { return error.localizedDescription }
    }
    var effectiveOutputBytes: Int? {
        do { return try parsedOutputLimit() ?? 4 * 1024 * 1024 }
        catch { return nil }
    }
    var reasonText = ""
    var changeIdText = ""
    var sideEffectText = ""
    private(set) var force = false
    var showAdvanced = false
    private(set) var singleRisk = RiskAssessment()
    private(set) var singleRun: SingleRun?
    private(set) var singleFormError: String?

    // Batch draft and frozen run.
    private(set) var batchCommand = ""
    var batchTimeoutText = "60"
    var concurrencyText = ""
    var maxFailuresText = ""
    var batchSizeText = ""
    var pauseBetweenBatchesText = ""
    private(set) var batchSelection: Set<String> = []
    private(set) var batchSelectionNeedsReview = false
    private var confirmedHiddenBatchTargets: [String]?
    private(set) var batchRisk = RiskAssessment()
    private(set) var batchRun: BatchRun?
    private(set) var batchFormError: String?
    var batchResultTab: BatchResultTab = .all
    var batchActiveHost: String?
    private(set) var batchBaselineHost: String?

    // Connectivity.
    private(set) var pingSelection: Set<String> = []
    private(set) var pingTimeoutText = "5"
    private(set) var pingResults: [String: PingResult] = [:]
    private(set) var pingPhase: ExecutionPhase = .idle
    private(set) var pingLastHosts: [String] = []
    private(set) var pingError: String?
    private(set) var pingFormError: String?
    private var pingInspection: PingInspection?
    var pingRunID: UUID? { pingInspection?.id }
    private(set) var pingActionErrors: [String: String] = [:]
    private(set) var pingActionRequests: [String: UUID] = [:]
    private var pingWorkspace: Workspace? { service as? Workspace }
    var pingProblemsOnly = false

    // Approval observation for the active request. The contract offers no field
    // that ties a card to the request that raised it, so nothing here claims a
    // card belongs to a run: `pendingApprovalCount` and `hostPendingApprovals`
    // are host-level facts, and a run's own state comes from its response.
    private(set) var pendingApprovalCount = 0
    /// Pending requests per host, from this app's source label. Used only for a
    /// host-level notice ("this host has requests waiting"), never to claim the
    /// active run is the one waiting.
    private(set) var hostPendingApprovals: [String: Int] = [:]

    private(set) var focusCommandNonce = 0
    private var previousSingleTarget: String?
    private var previousBatchTargets: [String] = []
    private var submittedSingleDraft: SingleWorkDraft?
    private var submittedBatchDraft: BatchWorkDraft?
    @ObservationIgnored private weak var workRecovery: WorkRecovery?

    func attachWorkRecovery(_ recovery: WorkRecovery) {
        workRecovery = recovery
        recovery.observe(.single) { [weak self] in self?.singleWorkSnapshot.map(WorkRecoveryRecord.Payload.single) }
        recovery.observe(.batch) { [weak self] in self?.batchWorkSnapshot.map(WorkRecoveryRecord.Payload.batch) }
    }

    var singleWorkSnapshot: SingleWorkDraft? {
        guard !singleCommand.isEmpty || singleTimeoutText != "60" || maxOutputMiBText != "4"
                || maxOutputBytesText != nil else { return nil }
        let state = SingleWorkDraft(command: singleCommand, targetHint: singleTarget.hostField ?? previousSingleTarget,
                                    timeout: singleTimeoutText, maxOutputMiB: maxOutputMiBText,
                                    maxOutputBytes: maxOutputBytesText)
        return state == submittedSingleDraft ? nil : state
    }

    var batchWorkSnapshot: BatchWorkDraft? {
        guard !batchCommand.isEmpty || batchTimeoutText != "60" || !concurrencyText.isEmpty ||
                !maxFailuresText.isEmpty || !batchSizeText.isEmpty || !pauseBetweenBatchesText.isEmpty ||
                !batchSelection.isEmpty else { return nil }
        let state = BatchWorkDraft(command: batchCommand,
                                   targetHints: batchSelection.isEmpty ? previousBatchTargets : batchSelection.sorted(),
                                   timeout: batchTimeoutText, concurrency: concurrencyText, maxFailures: maxFailuresText,
                                   batchSize: batchSizeText, pause: pauseBetweenBatchesText)
        return state == submittedBatchDraft ? nil : state
    }

    func restoreSingleWork(_ draft: SingleWorkDraft) {
        mode = .single
        singleTarget = .unselected
        singleTargetNeedsConfirmation = false
        previousSingleTarget = draft.targetHint
        singleCommand = draft.command
        singleTimeoutText = draft.timeout
        maxOutputMiBText = draft.maxOutputMiB
        maxOutputBytesText = draft.maxOutputBytes
        clearStdin()
        force = false
        reasonText = ""
        changeIdText = ""
        sideEffectText = ""
        pendingPrefill = nil
        singleFormError = L("请重新选择目标")
        submittedSingleDraft = nil
        schedulePreview()
    }

    func restoreBatchWork(_ draft: BatchWorkDraft) {
        mode = .batch
        batchSelection = []
        batchSelectionNeedsReview = false
        confirmedHiddenBatchTargets = nil
        previousBatchTargets = draft.targetHints
        batchCommand = draft.command
        batchTimeoutText = draft.timeout
        concurrencyText = draft.concurrency
        maxFailuresText = draft.maxFailures
        batchSizeText = draft.batchSize
        pauseBetweenBatchesText = draft.pause
        pendingPrefill = nil
        batchFormError = L("请重新选择目标")
        submittedBatchDraft = nil
        schedulePreview()
    }

    @ObservationIgnored private var singleTask: Task<Void, Never>?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    // Tests can await a specific generation, including a superseded request.
    @ObservationIgnored private(set) var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewGeneration = 0

    init(service: any ExecutionService, hosts: [Host] = [], groups: [HostGroup] = [],
         previewDebounce: Duration = .milliseconds(300)) {
        self.service = service
        self.previewDebounce = previewDebounce
        self.hosts = hosts
        self.groups = groups
        if let first = hosts.first {
            singleTarget = .host(first.name)
        }
    }

    /// Initial discovery can finish before the workbench is opened.
    /// Later refreshes arrive through Workspace.refreshLocalEnvironments().
    convenience init(workspace: Workspace) {
        self.init(service: workspace, hosts: workspace.hosts, groups: workspace.hostGroups)
        sshOnly = workspace.remoteServiceName != nil
        if sshOnly {
            remoteAdvancedAvailable = { [weak workspace] in
                workspace?.supportsShared("remote.workflow.advanced") == true
            }
            sshRoute = { [weak workspace] host in
                workspace?.sharedHostRoute(host).map(RemoteEditorRoutePayload.init)
            }
        }
        if workspace.localEnvironmentsLoaded { adopt(workspace.localEnvironments) }
    }

    // MARK: Presentation helpers

    var executionBinding: ExecutionServiceBinding? {
        (service as? Workspace).map { ExecutionServiceBinding($0) }
    }

    func executionRoute(_ host: String) -> RemoteEditorRoutePayload? {
        (service as? Workspace)?.sharedHostRoute(host).map(RemoteEditorRoutePayload.init)
    }

    private func executionTrace(source: String?, sshHosts: [String]) -> ExecutionRunTrace {
        var routes: [String: RemoteEditorRoutePayload] = [:]
        for host in sshHosts { routes[host] = executionRoute(host) }
        return ExecutionRunTrace(service: executionBinding, source: source, routes: routes)
    }

    private func canDispatch(_ trace: ExecutionRunTrace, sshHosts: [String]) -> Bool {
        guard let workspace = service as? Workspace else { return true }
        let inventory = Dictionary(grouping: workspace.hosts, by: \.name)
        return workspace.isPresentedService && trace.service == executionBinding
            && sshHosts.allSatisfy { inventory[$0]?.count == 1 && executionRoute($0) == trace.routes[$0] }
    }

    var filteredHosts: [Host] {
        ExecutionHostFilter.filter(hosts: hosts, groups: groups, query: hostQuery,
                                   group: groupFilter, tag: tagFilter)
    }

    var filteredSections: [HostSection] {
        ExecutionHostFilter.sections(hosts: hosts, groups: groups, query: hostQuery,
                                     group: groupFilter, tag: tagFilter)
    }

    var groupChoices: [(id: String, title: String)] {
        HostDirectory(hosts: hosts, groups: groups, query: "").sections.map { ($0.id, $0.title) }
    }

    var tagChoices: [String] {
        Array(Set(hosts.flatMap { $0.tags ?? [] })).sorted()
    }

    var selectedBatchTargets: [String] {
        hosts.filter { batchSelection.contains($0.name) }.map(\.name)
    }

    var hiddenBatchTargets: [String] {
        let visible = Set(filteredHosts.map(\.name))
        return selectedBatchTargets.filter { !visible.contains($0) }
    }

    var batchTargetsNeedConfirmation: Bool {
        if selectedBatchTargets.isEmpty { return false }
        if batchSelectionNeedsReview { return true }
        let hidden = hiddenBatchTargets
        return !hidden.isEmpty && hidden != confirmedHiddenBatchTargets
    }

    var selectedPingTargets: [String] {
        hosts.filter { pingSelection.contains($0.name) }.map(\.name)
    }

    var singleRiskLevel: String? { singleRisk.riskLevel }
    var batchRiskLevel: String? { batchRisk.riskLevel }

    var singleBusy: Bool { singleRun?.phase.isActive == true }
    var batchBusy: Bool { batchRun?.phase.isActive == true }
    var pingBusy: Bool { pingPhase == .running }

    var singleDisplayPhase: ExecutionPhase {
        if singleBusy { return singleRun?.phase ?? .running }
        if singleRisk.checking { return .checkingRisk }
        return singleRun?.phase ?? .idle
    }

    var batchDisplayPhase: ExecutionPhase {
        if batchBusy { return batchRun?.phase ?? .running }
        if batchRisk.checking { return .checkingRisk }
        return batchRun?.phase ?? .idle
    }

    var executionServiceChange: String? {
        if let workspace = service as? Workspace, !workspace.isPresentedService {
            return L("请切回此执行窗口所属的服务。")
        }
        return nil
    }

    var singleValidationError: String? {
        if let executionServiceChange { return executionServiceChange }
        if singleTargetNeedsConfirmation { return L("请重新选择目标") }
        if !allowsLocalTarget && singleTarget.isLocal { return L("请选择远程主机") }
        if singleCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("请输入要执行的命令。")
        }
        switch singleTarget {
        case .unselected: return L("请重新选择目标")
        case .host(let name):
            if singleTarget.hostField == nil { return L("请选择远程主机") }
            let matches = hosts.filter { $0.name == name }
            if matches.isEmpty { return L("所选主机已不存在，请重新选择。") }
            if matches.count > 1 { return L("所选主机别名重复，请核对服务的主机配置。") }
        case .local:
            if localEnvironments.environment(id: "local")?.available == false {
                return L("当前无法启动此执行环境。")
            }
        case .container:
            if stdinFileURL != nil || !stdinText.isEmpty {
                return L("容器捕获执行不接收标准输入，请清空 stdin。")
            }
        case .namedEnvironment(let id):
            // The environment is the daemon's, so the client cannot vouch for it
            // from memory: a deleted, renamed or invalid definition has to stop
            // the run here rather than fail (or, worse, fall back) later.
            if !localEnvironments.isUsable(id: id) {
                return localEnvironments.refusal(for: id)
                    ?? L("本机环境「\(id)」当前不可用，请重新选择目标。")
            }
        }
        if let error = Self.validateTimeout(singleTimeoutText, label: L("超时时间")) { return error }
        if stdinFileLoading { return L("正在读取标准输入文件…") }
        if let stdinFileError { return stdinFileError }
        return outputLimitError
    }

    var batchValidationError: String? {
        if let executionServiceChange { return executionServiceChange }
        if batchCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("请输入要执行的命令。")
        }
        let targets = selectedBatchTargets
        if targets.isEmpty { return L("请至少选择一台主机。") }
        if Set(targets).count != targets.count { return L("所选主机别名重复，请核对服务的主机配置。") }
        if batchTargetsNeedConfirmation { return L("请先确认批量目标。") }
        if let error = Self.validateTimeout(batchTimeoutText, label: L("超时时间")) { return error }
        for (text, label) in [(concurrencyText, L("并发数")), (maxFailuresText, L("最大失败数")),
                              (batchSizeText, L("批次大小")), (pauseBetweenBatchesText, L("批次间隔"))] {
            if let error = Self.validateNonNegative(text, label: label) { return error }
        }
        return nil
    }

    var canRunSingle: Bool { !singleBusy && singleValidationError == nil }
    var canRunBatch: Bool { !batchBusy && batchValidationError == nil }

    var batchRows: [BatchResultRow] {
        guard let run = batchRun else { return [] }
        return ExecutionCompare.rows(targets: run.targets, response: run.response)
    }

    func batchRows(failedOnly: Bool) -> [BatchResultRow] {
        failedOnly ? batchRows.filter(\.isFailure) : batchRows
    }

    var batchCommandSuccesses: Int { batchRows.filter(\.isSuccess).count }
    var batchCommandFailures: Int { batchRows.filter(\.isFailure).count }

    var batchComparison: BatchComparison {
        guard let run = batchRun else {
            return BatchComparison(baseline: nil, comparisons: [], groups: [])
        }
        return ExecutionCompare.compare(targets: run.targets, response: run.response,
                                        baseline: batchBaselineHost)
    }

    var pingDisplayHosts: [String] {
        if !pingLastHosts.isEmpty { return pingLastHosts }
        return selectedPingTargets
    }

    var pingFailingCount: Int {
        pingResults.values.filter { !$0.reachable }.count
    }

    var visiblePingHosts: [String] {
        let names = pingDisplayHosts
        guard pingProblemsOnly else { return names }
        return names.filter { pingResults[$0]?.reachable != true }
    }

    // MARK: Inputs

    func requestCommandFocus() {
        focusCommandNonce &+= 1
    }

    func setMode(_ next: ExecutionMode) {
        guard mode != next, !(next == .ping && !allowsPing) else { return }
        mode = next
        singleFormError = nil
        batchFormError = nil
        pingFormError = nil
        schedulePreview()
    }

    func setHostQuery(_ value: String) {
        guard hostQuery != value else { return }
        hostQuery = value
        confirmedHiddenBatchTargets = nil
    }

    func setGroupFilter(_ value: String?) {
        guard groupFilter != value else { return }
        groupFilter = value
        confirmedHiddenBatchTargets = nil
    }

    func setTagFilter(_ value: String?) {
        guard tagFilter != value else { return }
        tagFilter = value
        confirmedHiddenBatchTargets = nil
    }

    func setSingleTarget(_ target: SingleTarget) {
        guard !(target.isLocal && !allowsLocalTarget),
              singleTarget != target || singleTargetNeedsConfirmation else { return }
        singleTarget = target
        singleTargetNeedsConfirmation = false
        if sshOnly && target.isLocal { force = false }
        previousSingleTarget = nil
        singleFormError = nil
        schedulePreview()
    }

    /// Preserve the pane's target kind. An absent pane and an attached local
    /// shell both have no SSH alias, but only the latter names an exec target.
    func prepareConsoleLaunch(activeTarget: SingleTarget) {
        let active: String?
        if case .host(let name) = activeTarget, activeTarget.hostField != nil,
           hosts.contains(where: { $0.name == name }) {
            active = name
        } else {
            active = nil
        }
        if active != consoleSSHHost && !batchSelection.isEmpty { batchSelectionNeedsReview = true }
        consoleSSHHost = active
        if mode != .batch || batchWorkSnapshot == nil { setMode(.single) }
        let target = active.map(SingleTarget.host) ?? (activeTarget == .local && !sshOnly ? .local : .unselected)
        let hasDraft = !singleCommand.isEmpty || singleWorkSnapshot != nil
            || !stdinText.isEmpty || stdinFileURL != nil || stdinFileLoading || force
            || !reasonText.isEmpty || !changeIdText.isEmpty || !sideEffectText.isEmpty
        if hasDraft {
            if target == .unselected || singleTarget != target { singleTargetNeedsConfirmation = true }
        } else {
            setSingleTarget(target)
        }
        singleFormError = nil
        schedulePreview()
    }

    func clearConsoleTargetChoice() {
        consoleSSHHost = nil
    }

    // MARK: - Local environments (PM16)

    /// Read `GET /local-environments`.
    ///
    /// Two things happen after a successful read, and both are about not running
    /// a command somewhere the user did not choose:
    ///
    /// - A selected environment that is no longer in the list, or is now invalid,
    ///   is **not** silently replaced. The target stays where it is and the form
    ///   says why it cannot run, so the user has to pick again.
    /// - The `local` target is always available, even when the list could not be
    ///   read at all: it needs no environment definition.
    func loadLocalEnvironments() async {
        guard !localEnvironmentsLoading else { return }
        localEnvironmentsLoading = true
        localEnvironmentsError = nil
        do {
            let catalog = try await service.localEnvironments()
            localEnvironments = catalog
            localEnvironmentsLoaded = true
            localEnvironmentsLoading = false
            if let failure = catalog.failure { localEnvironmentsError = failure }
            revalidateLocalTarget()
        } catch {
            localEnvironmentsLoading = false
            localEnvironmentsLoaded = true
            // Keep the previous rows: a transient read failure is not evidence
            // that the environment was deleted, and dropping the list would make
            // the picker look like the environment vanished.
            localEnvironmentsError = Self.describeEnvironmentFailure(error)
            revalidateLocalTarget()
        }
    }

    private static func describeEnvironmentFailure(_ error: any Error) -> String {
        guard let daemonError = error as? DaemonError else { return error.localizedDescription }
        if daemonError.status == 403 {
            return L("当前令牌没有管理权限，读不到本机环境列表（需要不受限的管理员令牌）。默认本机（local）仍可用。")
        }
        if daemonError.status == 404 {
            return L("当前 daemon 没有 /local-environments 路由，只能使用默认本机（local）。")
        }
        return daemonError.localizedDescription
    }

    /// Re-check the selected target against the current list.
    ///
    /// Called after a refresh and after the host list syncs. It never changes the
    /// target: an environment that disappeared leaves the selection in place with
    /// a refusal, because moving the user to `local` (or to the first SSH host)
    /// would put the next command somewhere they did not ask for.
    func revalidateLocalTarget() {
        guard case .namedEnvironment(let id) = singleTarget else { return }
        guard localEnvironmentsLoaded else { return }
        if localEnvironments.isUsable(id: id) {
            if singleFormError == localEnvironments.refusal(for: id) { singleFormError = nil }
            return
        }
        singleFormError = localEnvironments.refusal(for: id)
    }

    /// Whether the picker has anything beyond the default shell to offer.
    var hasNamedLocalEnvironments: Bool {
        !localEnvironments.selectable.isEmpty
    }

    /// Adopt a catalog read by the workspace.
    ///
    /// The workspace is what refreshes it (so an audit record can be mapped
    /// before this window exists), and the model is what enforces it. One value,
    /// two readers — not two caches that could disagree about whether an
    /// environment is usable.
    func adopt(_ catalog: LocalEnvironmentCatalog) {
        localEnvironments = catalog
        localEnvironmentsLoaded = true
        localEnvironmentsError = catalog.failure
        revalidateLocalTarget()
    }

    func setSingleCommand(_ value: String) {
        guard singleCommand != value else { return }
        singleCommand = value
        singleFormError = nil
        schedulePreview()
    }

    func setBatchCommand(_ value: String) {
        guard batchCommand != value else { return }
        batchCommand = value
        batchFormError = nil
        schedulePreview()
    }

    func setSingleTimeoutText(_ value: String) {
        guard singleTimeoutText != value else { return }
        singleTimeoutText = value
        singleFormError = nil
        schedulePreview()
    }

    func setBatchTimeoutText(_ value: String) {
        guard batchTimeoutText != value else { return }
        batchTimeoutText = value
        batchFormError = nil
        schedulePreview()
    }

    func setPingTimeoutText(_ value: String) {
        pingTimeoutText = value
        pingFormError = nil
    }

    func setForce(_ value: Bool) { force = value }

    func toggleBatchHost(_ name: String) {
        previousBatchTargets = []
        guard hosts.contains(where: { $0.name == name }) else { return }
        if batchSelection.contains(name) { batchSelection.remove(name) }
        else { batchSelection.insert(name) }
        if batchSelection.isEmpty { batchSelectionNeedsReview = false }
        confirmedHiddenBatchTargets = nil
        batchFormError = nil
        schedulePreview()
    }

    func setBatchSelection(_ names: Set<String>) {
        previousBatchTargets = []
        let valid = Set(hosts.map(\.name))
        batchSelection = names.intersection(valid)
        batchSelectionNeedsReview = false
        confirmedHiddenBatchTargets = nil
        batchFormError = nil
        schedulePreview()
    }

    func selectFilteredBatchHosts() {
        previousBatchTargets = []
        batchSelection.formUnion(filteredHosts.map(\.name))
        confirmedHiddenBatchTargets = nil
        batchFormError = nil
        schedulePreview()
    }

    func clearBatchSelection() {
        setBatchSelection([])
    }

    func keepVisibleBatchTargets() {
        setBatchSelection(batchSelection.subtracting(hiddenBatchTargets))
    }

    func confirmBatchTargets() {
        guard !selectedBatchTargets.isEmpty else { return }
        batchSelectionNeedsReview = false
        confirmedHiddenBatchTargets = hiddenBatchTargets
        batchFormError = nil
    }

    func togglePingHost(_ name: String) {
        guard hosts.contains(where: { $0.name == name }) else { return }
        if pingSelection.contains(name) { pingSelection.remove(name) }
        else { pingSelection.insert(name) }
        pingFormError = nil
    }

    func setPingSelection(_ names: Set<String>) {
        pingSelection = names.intersection(Set(hosts.map(\.name)))
        pingFormError = nil
    }

    func selectFilteredPingHosts() {
        pingSelection.formUnion(filteredHosts.map(\.name))
    }

    func clearPingSelection() {
        pingSelection.removeAll()
        pingFormError = nil
    }

    func setBatchResultTab(_ tab: BatchResultTab) {
        batchResultTab = tab
    }

    func setBatchActiveHost(_ host: String?) {
        batchActiveHost = host
    }

    func setBatchBaselineHost(_ host: String?) {
        batchBaselineHost = host
    }

    func sync(hosts newHosts: [Host], groups newGroups: [HostGroup]) {
        let oldSelection = batchSelection
        let oldHidden = hiddenBatchTargets
        let oldHosts = hosts
        hosts = newHosts
        groups = newGroups
        // A filtered alias can keep its name while moving to a different endpoint.
        // Invalidate the reviewed batch even when the visible subset is unchanged.
        let previous = Dictionary(oldHosts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(newHosts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        batchSelection.formIntersection(current.keys)
        pingSelection.formIntersection(current.keys)
        reconcilePingRoutes()
        func hostChanged(_ name: String) -> Bool {
            guard let new = current[name] else { return true }
            return previous[name].map { new.changesConnection(from: $0) } ?? false
        }
        if oldSelection != batchSelection || batchSelection.contains(where: { hostChanged($0) }) {
            batchSelectionNeedsReview = !batchSelection.isEmpty
            confirmedHiddenBatchTargets = nil
        } else if oldHidden != hiddenBatchTargets {
            confirmedHiddenBatchTargets = nil
        }
        if let consoleSSHHost, hostChanged(consoleSSHHost) { self.consoleSSHHost = nil }
        if case .host(let name) = singleTarget, hostChanged(name) {
            singleTarget = .unselected
            singleTargetNeedsConfirmation = false
            previousSingleTarget = name
        }
        // A named environment is not in the host list and never will be, so the
        // SSH branch above cannot decide it. It is re-checked against its own
        // catalog instead, which is what keeps a deleted environment from being
        // run "successfully" as something else.
        revalidateLocalTarget()
        schedulePreview()
    }

    // MARK: Launch preselect

    /// A prefill from another surface (the audit page, a terminal selection)
    /// that has **not** been applied yet.
    ///
    /// It exists as a value rather than as a direct write because of the
    /// acceptance finding: prefilling used to overwrite an unsent draft silently
    /// and leave an unrelated SSH target in place. A prefill that would discard a
    /// draft has to be shown to the user and confirmed; cancelling must leave the
    /// original command and target exactly as they were.
    struct Prefill: Equatable, Sendable {
        /// The target the source named, or nil when it could not be mapped and
        /// the user has to pick. Nil is *not* "the caller did not say": that case
        /// has `reason == nil` and `target == nil` only when the source is
        /// target-less, and it never means "keep whatever is selected".
        let target: SingleTarget?
        let command: String
        /// Which unmapped case this is, when `target` is nil. Typed rather than a
        /// string so the workbench can tell "host was deleted" from "this is a
        /// named local environment" instead of treating both as a bare nil.
        let unmapped: AuditTargetMapping.UnmappedReason?
        /// Why the target could not be mapped, when it could not.
        let refusal: String?
        /// True when applying this would replace a draft the user has not sent.
        let replacesDraft: Bool

        var needsConfirmation: Bool { replacesDraft }

        /// Whether this prefill can move the target at all.
        var hasTarget: Bool { target != nil }

        /// True when applying this prefill would change the target away from what
        /// is selected now. A target change is a decision in its own right even
        /// when the command text is identical, so it needs an answer.
        func changesTarget(from current: SingleTarget) -> Bool {
            guard let target else { return false }
            return target != current
        }
    }

    /// The prefill waiting for the user's answer, if any. The window presents it.
    private(set) var pendingPrefill: Prefill?

    /// Ask to prefill the workbench. Never applies anything by itself: the caller
    /// confirms through `applyPrefill` or dismisses through `cancelPrefill`.
    ///
    /// - Parameters:
    ///   - target: the mapped target, or nil when the source could not be mapped.
    ///   - command: the command to draft. Empty means "target only".
    ///   - refusal: the explanation for an unmappable target.
    @discardableResult
    func requestPrefill(target: SingleTarget?, command: String?,
                        unmapped: AuditTargetMapping.UnmappedReason? = nil,
                        refusal: String? = nil) -> Prefill {
        mode = .single
        // Kept verbatim. A terminal selection and an audit record both carry text
        // the user may have deliberately padded, and rewriting it here would put
        // a different command in the field than the one that was asked for. Only
        // emptiness is decided on the trimmed form.
        let text = command ?? ""
        let hasDraft = !singleCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // There is nothing to protect in an empty workbench: a fresh window has no
        // draft and no target the user chose, so a prefill applies directly.
        //
        // Once a draft exists, *either* half changing is a decision the user has
        // to make. Replacing the text is the obvious one; moving the target is the
        // one that bit us — a command the user meant for this machine being left
        // aimed at a remote host, or vice versa, even with identical text.
        // A target-only prefill (no command) moves nothing, so there is nothing
        // to protect: it applies directly, which is what "just point the window at
        // this host" means. The guard is about a *command* landing on a target the
        // user did not confirm.
        let textReplaced = text != singleCommand
        let targetChanged = target.map { $0 != singleTarget } ?? false
        let wouldReplace = hasDraft && !isEmpty && (textReplaced || targetChanged)
        let prefill = Prefill(target: target, command: text, unmapped: unmapped,
                              refusal: refusal,
                              replacesDraft: wouldReplace)
        pendingPrefill = prefill
        // Nothing is written until the user answers. A target-only prefill with no
        // draft to protect is the one case with nothing to confirm, and the window
        // applies it immediately through `applyPrefill`.
        return prefill
    }

    /// Apply a prefill. The only place `singleCommand` / `singleTarget` are
    /// written from another surface, so "did the user agree" is answerable.
    func applyPrefill(_ prefill: Prefill) {
        pendingPrefill = nil
        // The target and the command are one operation: applying half of them is
        // what produced "a local command still aimed at poc". An unmappable
        // target therefore applies neither — the draft is left alone and the
        // reason is shown.
        if prefill.target == nil, prefill.unmapped != nil {
            singleFormError = prefill.refusal
            return
        }
        if let target = prefill.target {
            singleTargetNeedsConfirmation = false
            if singleTarget != target {
                singleTarget = target
                previousSingleTarget = nil
            }
            singleFormError = nil
        }
        if !prefill.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            singleCommand = prefill.command
            singleFormError = nil
        }
        if let refusal = prefill.refusal {
            // The target is left as the user had it — not the first host, not the
            // currently selected SSH host, not `local` — and the reason is shown.
            singleFormError = refusal
        }
        schedulePreview()
    }

    /// Dismiss a prefill. Zero writes: the draft and the target are untouched.
    func cancelPrefill() {
        pendingPrefill = nil
    }

    /// The old signature, kept for callers whose source is a terminal selection
    /// or the broadcast sheet: those carry a target that is already resolved and
    /// no refusal, and they must still never discard a draft silently.
    ///
    /// Returns the prefill it parked, so a caller that wants to apply it can.
    @discardableResult
    func launchPreselect(host: String?, command: String?) -> Prefill {
        mode = .single
        // The same mapping the audit page uses, so "local", a named local
        // environment and a missing alias mean the same thing from every surface.
        let mapping = host.map { AuditTargetMapping.of(host: $0, hosts: hosts) }
        let prefill = requestPrefill(target: mapping?.target, command: command,
                                     unmapped: mapping?.reason,
                                     refusal: mapping?.refusal)
        // A prefill with nothing to protect applies at once: there is no draft to
        // lose and no target to change behind the user's back.
        if !prefill.needsConfirmation { applyPrefill(prefill) }
        return prefill
    }

    /// A prefill that names a target directly, for callers that have already
    /// resolved it to a type (the audit page). Kept separate from
    /// `launchPreselect(host:command:)` because that one has to re-derive the
    /// target from a string, and re-deriving a `.local` back into a string is
    /// where the target type was lost in the first place.
    @discardableResult
    func launchPrefill(target: SingleTarget?, command: String?,
                       unmapped: AuditTargetMapping.UnmappedReason? = nil,
                       refusal: String? = nil) -> Prefill {
        mode = .single
        let prefill = requestPrefill(target: target, command: command,
                                     unmapped: unmapped, refusal: refusal)
        if !prefill.needsConfirmation { applyPrefill(prefill) }
        return prefill
    }

    // MARK: Preview

    func schedulePreview() {
        previewTask?.cancel()
        previewGeneration &+= 1
        let generation = previewGeneration
        switch mode {
        case .ping:
            previewTask = nil
            return
        case .single:
            let command = singleCommand
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                singleRisk = RiskAssessment()
                return
            }
            let target = singleTarget
            guard !singleTargetNeedsConfirmation, target.hostField != nil else {
                singleRisk = RiskAssessment()
                return
            }
            let timeout = Self.optionalTimeout(singleTimeoutText)
            singleRisk = RiskAssessment(checking: true, localTarget: target.isLocal)
            let debounce = previewDebounce
            previewTask = Task { [weak self] in
                try? await Task.sleep(for: debounce)
                guard !Task.isCancelled else { return }
                await self?.loadSingleRisk(generation: generation, command: command,
                                           target: target, timeout: timeout)
            }
        case .batch:
            let command = batchCommand
            let targets = selectedBatchTargets
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !targets.isEmpty else {
                batchRisk = RiskAssessment()
                return
            }
            let timeout = Self.optionalTimeout(batchTimeoutText)
            batchRisk = RiskAssessment(checking: true)
            let debounce = previewDebounce
            previewTask = Task { [weak self] in
                try? await Task.sleep(for: debounce)
                guard !Task.isCancelled else { return }
                await self?.loadBatchRisk(generation: generation, command: command,
                                          targets: targets, timeout: timeout)
            }
        }
    }

    private func loadSingleRisk(generation: Int, command: String, target: SingleTarget,
                                timeout: Int?) async {
        var assessment = RiskAssessment(checking: false, localTarget: target.isLocal)
        do {
            switch target {
            case .unselected: return
            case .local, .namedEnvironment, .container:
                // A local target is classified by /risk/check, never by the
                // SSH-only /exec/preview. A named environment passes its id so
                // the daemon applies that host's scope and risk override — the
                // same key the real /local-exec will use.
                let result = try await service.checkRisk(
                    RiskCheckRequest(command: command, host: target == .local ? nil : target.hostField))
                guard generation == previewGeneration, mode == .single,
                      singleCommand == command, singleTarget == target else { return }
                assessment.riskLevel = result.riskLevel
                assessment.matchedRule = result.matchedRule
                assessment.requiresApproval = false
                assessment.blocked = result.riskLevel == "blocked"
            case .host(let host):
                let preview = try await service.previewExecution(
                    ExecPreviewRequest(host: host, command: command, timeoutSecs: timeout))
                let policy = try? await service.hostPolicy(host)
                guard generation == previewGeneration, mode == .single,
                      singleCommand == command, singleTarget == target else { return }
                assessment.riskLevel = preview.overallRisk
                assessment.requiresApproval = preview.requiresApproval
                assessment.warnings = preview.warnings
                assessment.targets = preview.targets
                assessment.policy = policy
                assessment.blocked = preview.overallRisk == "blocked"
                    || preview.targets.contains { $0.blocked }
            }
        } catch {
            guard generation == previewGeneration, !Task.isCancelled else { return }
            assessment.error = Self.diagnosticText(error)
        }
        guard generation == previewGeneration, mode == .single,
              singleCommand == command, singleTarget == target else { return }
        singleRisk = assessment
    }

    private func loadBatchRisk(generation: Int, command: String, targets: [String],
                               timeout: Int?) async {
        var assessment = RiskAssessment(checking: false)
        do {
            let preview = try await service.previewExecution(
                ExecPreviewRequest(hosts: targets, command: command, timeoutSecs: timeout))
            guard generation == previewGeneration, mode == .batch,
                  batchCommand == command, selectedBatchTargets == targets else { return }
            assessment.riskLevel = preview.overallRisk
            assessment.requiresApproval = preview.requiresApproval
            assessment.warnings = preview.warnings
            assessment.targets = preview.targets
            assessment.blocked = preview.overallRisk == "blocked"
                || preview.targets.contains { $0.blocked }
        } catch {
            guard generation == previewGeneration, !Task.isCancelled else { return }
            assessment.error = Self.diagnosticText(error)
        }
        guard generation == previewGeneration, mode == .batch,
              batchCommand == command, selectedBatchTargets == targets else { return }
        batchRisk = assessment
    }

    // MARK: Validation and request construction

    private static func optionalTimeout(_ text: String) -> Int? {
        do { return try parseTimeout(text) } catch { return nil }
    }

    private static func parseTimeout(_ text: String) throws -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), value > 0, value <= 86_400 else {
            throw ValidationError(L("超时时间必须是 1–86400 之间的整数秒。"))
        }
        return value
    }

    private static func validateTimeout(_ text: String, label: String) -> String? {
        do { _ = try parseTimeout(text); return nil }
        catch { return (error as? ValidationError)?.message ?? L("\(label)无效。") }
    }

    private static func validateNonNegative(_ text: String, label: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), value >= 0, value <= 86_400 else {
            return L("\(label)必须是非负整数。")
        }
        return nil
    }

    private static func parseNonNegative(_ text: String, label: String) throws -> Int? {
        if let error = validateNonNegative(text, label: label) { throw ValidationError(error) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Int(trimmed)
    }

    func setOutputLimitUnit(_ unit: ExecutionOutputUnit) {
        guard outputLimitUnit != unit else { return }
        switch unit {
        case .bytes:
            maxOutputBytesText = effectiveOutputBytes.map(String.init) ?? ""
        case .mebibytes:
            if let bytes = try? parsedOutputLimit(), bytes.isMultiple(of: 1024 * 1024) {
                maxOutputMiBText = String(bytes / (1024 * 1024))
            }
            maxOutputBytesText = nil
        }
        singleFormError = nil
    }

    private func parsedOutputLimit() throws -> Int? {
        let text = (maxOutputBytesText ?? maxOutputMiBText).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        if outputLimitUnit == .bytes {
            guard let bytes = Int(text), (1...4_294_967_296).contains(bytes) else {
                throw ValidationError(L("输出上限必须是 1–4,294,967,296 之间的整数字节。"))
            }
            return bytes
        }
        guard let mib = Int(text), (1...4096).contains(mib) else {
            throw ValidationError(L("输出上限必须是 1–4096 之间的整数 MiB。"))
        }
        return mib * 1024 * 1024
    }

    private static func parsedOptional(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func loadStdinFile(_ url: URL) async {
        let id = UUID()
        stdinFileReadID = id
        stdinFileURL = url
        stdinFile = nil
        stdinFileLoading = true
        stdinFileError = nil
        singleFormError = nil
        let result = await Task.detached(priority: .userInitiated) {
            Result { try ExecutionStdinFile.load(url) }
        }.value
        guard stdinFileReadID == id else { return }
        stdinFileReadID = nil
        stdinFileLoading = false
        switch result {
        case .success(let file): stdinFile = file
        case .failure(let error): stdinFileError = error.localizedDescription
        }
    }

    func reportStdinPickerError() {
        clearStdin()
        stdinFileError = L("无法选择标准输入文件。请重新选择。")
    }

    func clearStdin() {
        stdinFileReadID = nil
        stdinFileURL = nil
        stdinFile = nil
        stdinFileLoading = false
        stdinFileError = nil
        stdinText = ""
        singleFormError = nil
    }

    private func verifiedStdin() throws -> String? {
        guard let stdinFile else { return stdinText.isEmpty ? nil : stdinText }
        guard let url = stdinFileURL, let current = try? ExecutionStdinFile.read(url),
              current.elementsEqual(stdinFile.text.utf8) else {
            let message = L("标准输入文件已变化或不可读取。请重新载入文件或清除。")
            stdinFileError = message
            throw ValidationError(message)
        }
        return stdinFile.text
    }

    func prepareSingleRequest() -> ExecutionRequest? {
        do {
            let request = try makeSingleRequest()
            singleFormError = nil
            return request
        } catch {
            singleFormError = error.localizedDescription
            return nil
        }
    }

    func makeSingleRequest() throws -> ExecutionRequest {
        if let error = singleValidationError { throw ValidationError(error) }
        // The daemon's own id, verbatim: `local`, `local:zsh`, `local:probe`.
        // Never re-prefixed — the id from `/local-environments` is already whole.
        guard let host = singleTarget.hostField else {
            throw ValidationError(L("所选目标无法映射为可执行的主机 id。"))
        }
        let route = sshRoute?(host)
        if sshOnly && !singleTarget.isLocal && route == nil {
            throw ValidationError(L("远程主机路由不可用。请刷新服务并重新选择主机。"))
        }
        let request = ExecutionRequest(
            host: host,
            command: singleCommand,
            force: force && !(sshOnly && singleTarget.isLocal),
            timeoutSecs: try Self.parseTimeout(singleTimeoutText),
            stdin: try verifiedStdin(),
            maxOutputBytes: try parsedOutputLimit(),
            reason: Self.parsedOptional(reasonText),
            changeId: Self.parsedOptional(changeIdText),
            sideEffect: Self.parsedOptional(sideEffectText),
            source: "native",
            expectedRoute: route,
            containerTarget: singleTarget.containerTarget
        )
        if stdinFile != nil {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            if try encoder.encode(request).count > ExecutionStdinFile.requestBodyLimit {
                throw ValidationError(L("标准输入文件与命令构成的请求超过 2 MiB。请选择更小的文件。"))
            }
        }
        return request
    }

    func makeBatchRequest() throws -> ExecMultiRequest {
        if let error = batchValidationError { throw ValidationError(error) }
        let targets = selectedBatchTargets
        let routes = sshOnly ? targets.compactMap { sshRoute?($0) } : nil
        if let routes, routes.count != targets.count {
            throw ValidationError(L("远程主机路由不可用。请刷新服务并重新选择主机。"))
        }
        let strategy = ExecutionStrategy(
            concurrency: try Self.parseNonNegative(concurrencyText, label: L("并发数")),
            maxFailures: try Self.parseNonNegative(maxFailuresText, label: L("最大失败数")),
            batchSize: try Self.parseNonNegative(batchSizeText, label: L("批次大小")),
            pauseBetweenBatchesSecs: try Self.parseNonNegative(pauseBetweenBatchesText, label: L("批次间隔"))
        )
        return ExecMultiRequest(
            hosts: targets,
            command: batchCommand,
            force: force,
            timeoutSecs: try Self.parseTimeout(batchTimeoutText),
            tags: nil,
            strategy: strategy.isEmpty ? nil : strategy,
            reason: Self.parsedOptional(reasonText),
            changeId: Self.parsedOptional(changeIdText),
            source: "native",
            expectedRoutes: routes
        )
    }

    // MARK: Execution

    static func singleRequestTimeout(_ timeoutSecs: Int?) -> TimeInterval {
        TimeInterval(max(120, (timeoutSecs ?? 60) + 600))
    }

    static func batchRequestTimeout(_ timeoutSecs: Int?, hostCount: Int) -> TimeInterval {
        let perHost = TimeInterval((timeoutSecs ?? 60) + 300)
        return max(600, perHost * TimeInterval(max(1, hostCount)))
    }

    static func pingRequestTimeout(_ timeoutSecs: Int?) -> TimeInterval {
        TimeInterval(max(30, (timeoutSecs ?? 5) + 15))
    }

    @discardableResult
    func runSingle() -> Bool {
        guard !singleBusy else { return false }
        guard let request = prepareSingleRequest() else { return false }
        let predicted = !request.force && singleRisk.requiresApproval
        let trace = executionTrace(source: request.source, sshHosts: singleTarget.isLocal ? [] : [request.host])
        let run = SingleRun(target: singleTarget, request: request, startedAt: Date(),
                            phase: predicted ? .awaitingApproval : .running,
                            predictedApproval: predicted, trace: trace)
        singleRun = run
        submittedSingleDraft = singleWorkSnapshot
        workRecovery?.clear(.single)
        singleTask?.cancel()
        singleTask = Task { [weak self] in
            await self?.performSingle(id: run.id, request: request)
        }
        return true
    }

    private func performSingle(id: UUID, request: ExecutionRequest) async {
        guard !Task.isCancelled, let run = singleRun, run.id == id else { return }
        guard canDispatch(run.trace, sshHosts: run.target.isLocal ? [] : [request.host]) else {
            singleRun?.phase = .notExecuted(L("提交前服务或目标已变化，请重新核对。"))
            singleRun?.finishedAt = Date()
            return
        }
        do {
            let result = try await service.executeSingle(
                request, timeout: Self.singleRequestTimeout(request.timeoutSecs))
            guard !Task.isCancelled, singleRun?.id == id else { return }
            guard run.trace.service == executionBinding, result.host == request.host else {
                singleRun?.phase = .unknown(L("无法将返回结果归属到原服务和目标。"))
                singleRun?.finishedAt = Date()
                return
            }
            singleRun?.result = result
            singleRun?.error = nil
            singleRun?.finishedAt = Date()
            singleRun?.phase = result.exitCode.map { $0 == 0 ? .success : .nonZeroExit($0) } ?? .noExitCode
        } catch {
            guard !Task.isCancelled, singleRun?.id == id else { return }
            guard run.trace.service == executionBinding else {
                singleRun?.phase = .unknown(L("等待结果时服务绑定发生变化。"))
                singleRun?.finishedAt = Date()
                return
            }
            let refusal = request.containerTarget.flatMap { _ in ContainerCaptureTarget.refusalMessage(error) }
            singleRun?.phase = refusal.map(ExecutionPhase.notExecuted) ?? Self.classifyFailure(error)
            singleRun?.failureEvidence = (error as? DaemonError)?.executionFailure
            singleRun?.userFailureMessage = refusal
            singleRun?.error = Self.diagnosticText(error)
            singleRun?.finishedAt = Date()
        }
    }

    @discardableResult
    func runBatch() -> Bool {
        guard !batchBusy else { return false }
        let request: ExecMultiRequest
        do { request = try makeBatchRequest() }
        catch {
            batchFormError = (error as? ValidationError)?.message ?? error.localizedDescription
            return false
        }
        batchFormError = nil
        let predicted = !request.force && batchRisk.requiresApproval
        let trace = executionTrace(source: request.source, sshHosts: request.hosts)
        let run = BatchRun(targets: request.hosts, request: request, startedAt: Date(),
                           phase: predicted ? .awaitingApproval : .running,
                           predictedApproval: predicted, trace: trace)
        batchRun = run
        batchResultTab = paletteBatchAction == .compare ? .compare : .all
        batchActiveHost = request.hosts.first
        batchBaselineHost = request.hosts.first
        batchTask?.cancel()
        batchTask = Task { [weak self] in
            await self?.performBatch(id: run.id, request: request)
        }
        return true
    }

    private func performBatch(id: UUID, request: ExecMultiRequest) async {
        guard !Task.isCancelled, let run = batchRun, run.id == id else { return }
        guard canDispatch(run.trace, sshHosts: run.targets) else {
            batchRun?.phase = .notExecuted(L("提交前服务或目标已变化，请重新核对。"))
            batchRun?.finishedAt = Date()
            return
        }
        do {
            let received = try await service.executeBatch(
                request, timeout: Self.batchRequestTimeout(request.timeoutSecs,
                                                           hostCount: request.hosts.count))
            guard !Task.isCancelled, batchRun?.id == id else { return }
            guard run.trace.service == executionBinding else {
                batchRun?.phase = .unknown(L("等待结果时服务绑定发生变化。"))
                batchRun?.finishedAt = Date()
                return
            }
            let response = ExecutionBatchEvidence.reconcile(received, targets: run.targets)
            batchRun?.response = response
            batchRun?.error = nil
            batchRun?.finishedAt = Date()
            // Count exit 0 as success, including with older daemons whose
            // aggregate reflected returned objects. Skips stay separate.
            let rows = ExecutionCompare.rows(targets: request.hosts, response: response)
            batchRun?.phase = .batchFinished(
                successful: rows.filter(\.isSuccess).count,
                failed: rows.filter(\.isFailure).count,
                skipped: response.skipped)
        } catch {
            guard !Task.isCancelled, batchRun?.id == id else { return }
            guard run.trace.service == executionBinding else {
                batchRun?.phase = .unknown(L("等待结果时服务绑定发生变化。"))
                batchRun?.finishedAt = Date()
                return
            }
            batchRun?.phase = Self.classifyFailure(error)
            batchRun?.failureEvidence = (error as? DaemonError)?.executionFailure
            batchRun?.error = Self.diagnosticText(error)
            batchRun?.finishedAt = Date()
        }
    }

    @discardableResult
    func runPing(hosts requested: [String]? = nil) -> Bool {
        guard !pingBusy else { return false }
        guard allowsPing else {
            pingFormError = L("当前远程服务不支持连通性检查。")
            return false
        }
        let workspace = pingWorkspace
        if let workspace, !workspace.isPresentedService {
            pingFormError = L("请切回发起检查的服务。")
            return false
        }
        var seen = Set<String>()
        let names = (requested ?? selectedPingTargets).filter { seen.insert($0).inserted }
        guard !names.isEmpty else {
            pingFormError = L("请至少选择一台主机。")
            return false
        }
        let currentNames = Set((workspace?.hosts ?? hosts).map(\.name))
        guard names.allSatisfy(currentNames.contains) else {
            pingFormError = L("检查目标已变化，请重新选择主机。")
            return false
        }
        let timeout: Int?
        do { timeout = try Self.parseTimeout(pingTimeoutText) }
        catch {
            pingFormError = (error as? ValidationError)?.message ?? error.localizedDescription
            return false
        }
        var routes: [String: SharedHostRoute] = [:]
        for name in names { routes[name] = workspace?.sharedHostRoute(name) }
        // This capability shipped with expected_routes on /ping. Older local
        // daemons still provide verdicts, but those verdicts cannot open a host.
        let canBindRoutes = workspace?.hasSharedCapability("remote.workflow.advanced") == true
        let expected = canBindRoutes && routes.count == names.count
            ? names.compactMap { routes[$0].map(RemoteEditorRoutePayload.init) } : nil
        if workspace?.remoteServiceName != nil, expected == nil {
            pingFormError = L("远程主机路由不可用。请刷新服务并重新选择主机。")
            return false
        }
        let inspection = PingInspection(workspace: workspace, routes: routes, routesBound: expected != nil)
        pingInspection = inspection
        pingActionErrors.removeAll()
        pingActionRequests.removeAll()
        pingFormError = nil
        pingError = nil
        pingLastHosts = names
        pingResults = [:]
        pingPhase = .running
        pingTask?.cancel()
        let request = PingRequest(hosts: names, timeoutSecs: timeout, expectedRoutes: expected)
        pingTask = Task { [weak self] in
            await self?.performPing(request: request, runID: inspection.id)
        }
        return true
    }

    func reconcilePingRoutes() {
        guard let workspace = pingWorkspace else { return }
        pingInspection?.invalidateChangedRoutes(in: workspace)
    }

    private func pingTargetChange(_ host: String, inspection: PingInspection,
                                  workspace: Workspace) -> String? {
        guard workspace.isPresentedService else { return L("请切回发起检查的服务。") }
        guard inspection.service == PingInspection.Service(workspace),
              inspection.hasCurrentRoute(host, in: workspace) else {
            return L("检查目标已变化，请重新选择主机。")
        }
        return nil
    }

    func pingNavigationRestriction(_ host: String, openTerminal: Bool) -> String? {
        guard let workspace = pingWorkspace, let inspection = pingInspection else { return nil }
        guard inspection.routesBound else { return L("此检查结果没有已核对的 SSH 路由。") }
        if let reason = pingTargetChange(host, inspection: inspection, workspace: workspace) { return reason }
        guard workspace.available else { return L("与执行服务的连接已断开。") }
        if openTerminal {
            guard workspace.remoteAllowsTerminal else {
                return L("此服务的命令范围允许受控执行。交互终端需要允许交互的登记及令牌。")
            }
            guard workspace.hasSharedCapability("terminal.bound_route") else {
                return L("当前服务不支持打开已核对路由的 SSH 终端。")
            }
        }
        return nil
    }

    func recheckPing() {
        recheckPingTargets(pingLastHosts)
    }

    func recheckPing(host: String, runID: UUID? = nil) {
        guard runID == nil || runID == pingRunID else { return }
        recheckPingTargets([host])
    }

    private func recheckPingTargets(_ names: [String]) {
        guard !names.isEmpty, !pingBusy, names.allSatisfy(pingLastHosts.contains) else { return }
        if let workspace = pingWorkspace, let inspection = pingInspection {
            for name in names {
                if let reason = pingTargetChange(name, inspection: inspection, workspace: workspace) {
                    pingFormError = reason
                    return
                }
            }
        }
        _ = runPing(hosts: names)
    }

    func navigateToPingResult(_ host: String, runID: UUID, openTerminal: Bool) async {
        guard let workspace = pingWorkspace, let inspection = pingInspection, inspection.id == runID,
              pingResults[host] != nil, pingActionRequests[host] == nil,
              let route = inspection.routes[host] else { return }
        if let reason = pingNavigationRestriction(host, openTerminal: openTerminal) {
            pingActionErrors[host] = reason
            return
        }
        let requestID = UUID()
        pingActionRequests[host] = requestID
        pingActionErrors[host] = nil
        defer {
            if pingActionRequests[host] == requestID { pingActionRequests[host] = nil }
        }
        do {
            // Nothing can open a terminal while the check is suspended. The
            // terminal handoff carries the same route through the WS handshake.
            try await workspace.verifySharedHostRoutes([route], revision: inspection.service?.revision, strict: true)
        } catch {
            if pingActionRequests[host] == requestID { pingActionErrors[host] = error.localizedDescription }
            return
        }
        guard !Task.isCancelled, pingActionRequests[host] == requestID, pingRunID == runID else { return }
        if let reason = pingNavigationRestriction(host, openTerminal: openTerminal) {
            pingActionErrors[host] = reason
        } else if !workspace.navigateToInspectedHost(host, openTerminal: openTerminal, expectedRoute: route) {
            pingActionErrors[host] = L("检查目标已变化，请重新选择主机。")
        }
    }

    private func performPing(request: PingRequest, runID: UUID) async {
        if let workspace = pingWorkspace, let inspection = pingInspection,
           !workspace.isPresentedService || inspection.service != PingInspection.Service(workspace) {
            pingPhase = .serviceUnavailable(L("请切回发起检查的服务。"))
            return
        }
        do {
            let results = try await service.pingHosts(
                request, timeout: Self.pingRequestTimeout(request.timeoutSecs))
            guard !Task.isCancelled, pingRunID == runID else { return }
            let names = Set(request.hosts)
            var byHost: [String: PingResult] = [:]
            for result in results where names.contains(result.host) && byHost[result.host] == nil {
                byHost[result.host] = result
            }
            pingResults = byHost
            let reachable = byHost.values.filter(\.reachable).count
            pingPhase = .pingFinished(reachable: reachable, total: request.hosts.count)
        } catch {
            guard !Task.isCancelled, pingRunID == runID else { return }
            pingPhase = Self.classifyFailure(error)
            pingError = Self.diagnosticText(error)
        }
    }

    // MARK: Approval observation and window lifecycle

    /// Records what the approval list says, without claiming any card belongs
    /// to the active run.
    ///
    /// The daemon's contract has no field that ties an approval to the request
    /// that caused it: `POST /exec` blocks until the card is decided and answers
    /// with the command's own result, the card carries only `id`/`host`/
    /// `command`/`risk_level`/`requested_at`, and `context.source` comes from
    /// the daemon's environment rather than the request body. So "an approval
    /// exists on this host, created near this time, from a native source" is
    /// equally true of a card another client raised for its own command — it
    /// identifies a *host*, not a run.
    ///
    /// Treating that as evidence used to flip the active run to
    /// `.awaitingApproval`, and then — when the unrelated card went away — to
    /// record `approvalDecisionObserved` as if the run's own approval had been
    /// granted. Both were fabrications: the run's request was still in flight
    /// the whole time.
    ///
    /// What this does instead:
    ///
    /// - `pendingApprovalCount` and `hostPendingApprovals` report the list as it
    ///   is, so the window can say "this host has requests waiting" without
    ///   implying they are this run's.
    /// - A run that is `.running` stays `.running`. It is only ever moved out of
    ///   that state by the daemon's own response (or its failure), because only
    ///   the response knows whether the command ran.
    /// - `.awaitingApproval` is now *only* the prediction from the risk preview
    ///   (`predictedApproval`), never an observation. When the preview predicted
    ///   approval, the run keeps saying so until the real response arrives, and
    ///   the wording names it as a prediction rather than a confirmed wait.
    /// - No approval disappearing ever sets `approvalDecisionObserved`.
    func observeApprovals(_ approvals: [Approval], source: String = "native") {
        let pending = approvals.filter { $0.status == "pending" }
        pendingApprovalCount = pending.count
        // Same host *and* same source label: the closest thing the contract
        // offers to "someone in this app is waiting", which is a host-level
        // notice, not a run-level one.
        hostPendingApprovals = Dictionary(grouping: pending.filter { $0.context?.source == source },
                                          by: \.host).mapValues(\.count)
    }

    /// How many pending requests the approval list has for a host, from this
    /// app's source label. Reported as a host-level fact.
    func pendingApprovals(for host: String?) -> Int {
        guard let host else { return 0 }
        return hostPendingApprovals[host] ?? 0
    }

    /// Whether the active run's own approval state is confirmed by the protocol.
    ///
    /// Always false today: no field ties a card to a run, so a run can only
    /// report a *prediction* or a *host-level notice*. Kept as a named property
    /// so the UI says "predicted" and a future contract can flip one place.
    var runApprovalIsConfirmed: Bool { false }

    /// Closing the execution window releases every local wait. It never claims
    /// a remote process stopped; an in-flight request becomes explicitly
    /// unknown and is not retried.
    func windowDidClose() {
        batchSelectionNeedsReview = !batchSelection.isEmpty
        confirmedHiddenBatchTargets = nil
        previewTask?.cancel(); previewTask = nil
        previewGeneration &+= 1
        singleRisk.checking = false
        batchRisk.checking = false
        if var run = singleRun, run.phase.isActive {
            singleTask?.cancel(); singleTask = nil
            run.phase = .unknown(L("窗口已关闭，本地等待已取消；命令可能已在目标上执行。未自动重试，请在审计中核对。"))
            run.finishedAt = Date()
            singleRun = run
        } else { singleTask?.cancel(); singleTask = nil }
        if var run = batchRun, run.phase.isActive {
            batchTask?.cancel(); batchTask = nil
            run.phase = .unknown(L("窗口已关闭，本地等待已取消；命令可能已在目标上执行。未自动重试，请在审计中核对。"))
            run.finishedAt = Date()
            batchRun = run
        } else { batchTask?.cancel(); batchTask = nil }
        pingActionRequests.removeAll()
        if pingPhase == .running {
            pingTask?.cancel(); pingTask = nil
            pingPhase = .unknown(L("窗口已关闭，连通性检查已取消。"))
        } else { pingTask?.cancel(); pingTask = nil }
    }

    func shutdown() {
        windowDidClose()
    }

    /// Only for waiting on tests/model states; never retries anything.
    func waitForSingleRunToFinish() async {
        while singleRun?.phase.isActive == true {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForBatchRunToFinish() async {
        while batchRun?.phase.isActive == true {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func waitForPingToFinish() async {
        while pingPhase == .running {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: Error classification

    static func classifyFailure(_ error: Error) -> ExecutionPhase {
        if let validation = error as? ValidationError { return .failed(validation.message) }
        guard let daemon = error as? DaemonError else { return .failed(error.localizedDescription) }
        if daemon.executionFailure?.dispatched == false {
            return .notExecuted(daemon.localizedDescription)
        }
        if daemon.executionFailure?.outcomeUnknown == true {
            return .unknown(daemon.localizedDescription)
        }
        switch daemon.kind {
        case .diagnostic:
            return .serviceUnavailable(daemon.message)
        case .resultUnknown:
            let lower = daemon.message.lowercased()
            let connectionFailures = ["could not connect", "couldn't connect", "connection refused",
                                      "cannot connect", "not connected to the internet", "network is down",
                                      "cannot find host", "dns lookup failed"]
            if connectionFailures.contains(where: lower.contains) {
                return .serviceUnavailable(daemon.message)
            }
            return .unknown(L("请求已发出但未收到确定回复：\(daemon.message)。不会自动重试，请先核对审计。"))
        case .response:
            let status = daemon.status ?? 0
            let message = daemon.message
            let lower = message.lowercased()
            let rejectedWords = ["reject", L("拒绝"), "blocked", L("阻止"), "not allowed", "denied",
                                 "only human", L("仅人工"), "approval required", L("需要审批"),
                                 "scope", "not permitted"]
            switch status {
            case 408: return .timedOut(L("等待审批超时：\(message)"))
            case 423: return .rejected(L("执行已暂停：\(message)"))
            case 429: return .rejected(L("执行限额：\(message)"))
            case 503: return .unknown(L("服务关闭导致结果未知：\(message)（未自动重试）"))
            case 403: return .rejected(message)
            case 400:
                if lower.contains("timed out") || lower.contains("timeout") || lower.contains("超时") {
                    return .timedOut(message)
                }
                if rejectedWords.contains(where: lower.contains) { return .rejected(message) }
                return .failed(message)
            case 401, 404:
                return .serviceUnavailable(message)
            default:
                return .failed(message)
            }
        }
    }

    // MARK: Copy helpers

    nonisolated static func diagnosticText(_ error: any Error) -> String {
        let text = error.localizedDescription
        guard let code = (error as? DaemonError)?.code else { return text }
        return "\(text)\ncode: \(code)"
    }

    nonisolated static func failureTechnicalDetails(targets: [String], error: String,
                                                    evidence: ExecFailureEvidence? = nil) -> String {
        var lines = ["targets: \(targets.joined(separator: ", "))", error]
        if let evidence {
            if let dispatched = evidence.dispatched { lines.append("dispatched: \(dispatched)") }
            if let unknown = evidence.outcomeUnknown { lines.append("outcome_unknown: \(unknown)") }
            if let stopped = evidence.processStopped { lines.append("process_stopped: \(stopped)") }
            if let complete = evidence.outputComplete { lines.append("output_complete: \(complete)") }
            if let truncated = evidence.truncated { lines.append("truncated: \(truncated)") }
            if let dropped = evidence.droppedBytes { lines.append("dropped_bytes: \(dropped)") }
            if let stdout = evidence.stdout { lines += ["--- stdout ---", stdout] }
            if let stderr = evidence.stderr { lines += ["--- stderr ---", stderr] }
        }
        return lines.joined(separator: "\n")
    }

    static func copyText(for result: ExecResult) -> String {
        var lines = ["host: \(result.host)", "command: \(result.command)",
                     "exit_code: \(result.exitCode.map(String.init) ?? "null")",
                     "duration_ms: \(result.durationMs)"]
        if result.isTruncated { lines.append("truncated: true (dropped \(result.droppedBytes) bytes)") }
        lines.append("--- stdout ---")
        lines.append(result.stdout)
        lines.append("--- stderr ---")
        lines.append(result.stderr)
        return lines.joined(separator: "\n")
    }

    static func copyText(for row: BatchResultRow) -> String {
        if let result = row.result { return copyText(for: result) }
        if row.skipped { return "host: \(row.host)\nstatus: skipped" }
        let detail = row.error ?? (row.missing ? L("daemon 未返回该主机的结果") : L("无结果"))
        return "host: \(row.host)\nerror: \(detail)"
    }
}

struct ValidationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Coordinator and window

@MainActor
final class ExecutionCoordinator {
    private weak var workspace: Workspace?
    private(set) var model: ExecutionModel?
    private var controller: ExecutionWindowController?

    init() {}

    func attach(_ workspace: Workspace) {
        self.workspace = workspace
    }

    func launchFromConsole(terminalPageDisplayed: Bool) {
        guard let workspace else { return }
        if let window = controller?.window, window.isKeyWindow {
            showWindow()
            return
        }
        let activeTarget: SingleTarget
        if terminalPageDisplayed, workspace.tabs.displayed, workspace.isPresentedService, workspace.available,
           let pane = workspace.terminal, pane.visible, pane.isAttached,
           ModuleNavigationScope(workspace, pane: pane).matches(workspace, module: .execute) {
            activeTarget = pane.executionTarget
        } else {
            activeTarget = .unselected
        }
        let workbench: ExecutionModel
        if let model {
            workbench = model
            model.sync(hosts: workspace.hosts, groups: workspace.hostGroups)
        } else {
            workbench = ExecutionModel(workspace: workspace)
            workbench.attachWorkRecovery(workspace.workRecovery)
            model = workbench
        }
        workbench.prepareConsoleLaunch(activeTarget: activeTarget)
        showWindow()
    }

    func launch(host: String? = nil, command: String? = nil) {
        guard let workspace else { return }
        // A string host has to be re-derived, which is fine for callers that only
        // ever had a string (a terminal selection). A caller that already knows
        // the target *type* uses `launch(target:command:)` instead, so `.local`
        // never passes through `hostName` and comes back as "unspecified".
        let mapping = host.map { AuditTargetMapping.of(host: $0, hosts: workspace.hosts) }
        launch(target: mapping?.target, unmapped: mapping?.reason,
               refusal: mapping?.refusal, command: command,
               named: host != nil || command != nil)
    }

    /// Open the workbench with a target that is already typed.
    ///
    /// `named == false` means "no source asked for anything": a fresh window,
    /// which defaults to `local`. That default is a real choice, not a guess, and
    /// it is the only case where the target is not taken from the caller.
    func launch(target: SingleTarget?, unmapped: AuditTargetMapping.UnmappedReason? = nil,
                refusal: String? = nil, command: String? = nil, named: Bool = true) {
        guard let workspace else { return }
        if model == nil {
            let created = ExecutionModel(workspace: workspace)
            // The first-open path used to guess: the selected host, else the first
            // host, else local. A guessed target is exactly what put a local audit
            // command on an SSH host, so the target now comes only from what the
            // caller actually named. A fresh window with no source is `local`,
            // which is the one target that is a real default rather than a guess.
            if named {
                created.setSingleTarget(.local)
                created.launchPrefill(target: target, command: command,
                                      unmapped: unmapped, refusal: refusal)
            } else {
                created.setSingleTarget(.local)
                if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    created.setSingleCommand(command)
                }
            }
            model = created
            created.attachWorkRecovery(workspace.workRecovery)
        } else if let model {
            model.clearConsoleTargetChoice()
            model.sync(hosts: workspace.hosts, groups: workspace.hostGroups)
            if named {
                // Routed through the same confirmation path as a first open, so a
                // draft cannot be replaced without an answer on either route.
                model.launchPrefill(target: target, command: command,
                                    unmapped: unmapped, refusal: refusal)
            }
        }
        showWindow()
    }

    func restore(_ record: WorkRecoveryRecord, show: Bool) -> Bool {
        guard let workspace else { return false }
        if model == nil {
            let created = ExecutionModel(workspace: workspace)
            model = created
            created.attachWorkRecovery(workspace.workRecovery)
        }
        guard let model, !model.singleBusy, !model.batchBusy,
              workspace.workRecovery.activate(record) else { return false }
        switch record.payload {
        case .single(let draft): model.restoreSingleWork(draft)
        case .batch(let draft): model.restoreBatchWork(draft)
        default: return false
        }
        if show { showWindow() }
        return true
    }

    func canOpenOneShot(on target: SingleTarget) -> Bool {
        guard let model else { return true }
        guard model.pendingPrefill == nil else { return false }
        if model.mode == .single, model.singleTarget == target { return true }
        return model.singleWorkSnapshot == nil && model.singleCommand.isEmpty
            && model.stdinText.isEmpty && model.stdinFileURL == nil && !model.stdinFileLoading
            && model.reasonText.isEmpty && model.changeIdText.isEmpty && model.sideEffectText.isEmpty
            && !model.force && !model.singleBusy && !model.batchBusy && !model.pingPhase.isActive
    }

    @discardableResult
    func openRegisteredOneShot(_ request: RegisteredResidentOneShot) -> Bool {
        guard let workspace, request.matches(workspace), let target = request.target,
              canOpenOneShot(on: target) else { return false }
        if let model, model.mode == .single, model.singleTarget == target {
            showWindow()
        } else {
            launch(target: target)
            model?.setMode(.single)
        }
        return true
    }

    func openBatchFromPalette(_ action: RemotePaletteRequest.BatchAction, host: String?) {
        guard let workspace, workspace.isPresentedService,
              RemotePaletteModel.batchAvailability(model, host: host).isEnabled,
              !NativeKeyboardInput.hasMarkedText(controller?.window?.firstResponder),
              controller?.window?.attachedSheet == nil else { return }
        if model == nil {
            let created = ExecutionModel(workspace: workspace)
            created.attachWorkRecovery(workspace.workRecovery)
            model = created
        }
        guard let model else { return }
        model.setMode(.batch)
        if let host, model.batchSelection != [host] { model.setBatchSelection([host]) }
        if action == .compare { model.setBatchResultTab(.compare) }
        model.paletteBatchAction = action
        showWindow()
    }

    func launchForm(mode: ExecutionMode, host: String?) {
        launch(host: host)
        model?.setMode(mode)
    }

    func showWindow() {
        guard let workspace, let model else { return }
        if let controller {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        } else {
            let created = ExecutionWindowController(workspace: workspace, model: model,
                                                    coordinator: self)
            controller = created
            created.showWindow(nil)
            created.window?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        model.requestCommandFocus()
    }

    func executionWindowClosed(_ closed: ExecutionWindowController) {
        guard controller === closed else { return }
        model?.windowDidClose()
        controller = nil
    }

    func shutdown() {
        model?.shutdown()
        controller?.close()
        controller = nil
    }
}
