import AppKit
import Foundation
import Observation
import SwiftUI

enum ExecutionMode: String, CaseIterable, Identifiable {
    case single
    case batch
    case ping

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: "单机执行"
        case .batch: "批量执行"
        case .ping: "连通性"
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
        case .all: "全部"
        case .failed: "仅失败"
        case .compare: "对比"
        }
    }
}

enum SingleTarget: Hashable, Sendable {
    case host(String)
    case local

    var hostName: String? {
        switch self {
        case .host(let name): name
        case .local: nil
        }
    }

    var title: String {
        switch self {
        case .host(let name): name
        case .local: "本机（local）"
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
        case .idle: "尚未执行"
        case .checkingRisk: "正在检查风险"
        case .awaitingApproval: "预计需要审批"
        case .running: "正在执行"
        case .success: "执行成功"
        case .nonZeroExit(let code): "非零退出（\(code)）"
        case .noExitCode: "已完成（无退出码）"
        case .batchFinished(let successful, let failed, let skipped):
            failed == 0 && skipped == 0 && successful > 0
                ? "批量执行成功（\(successful) 台）"
                : "批量执行完成：成功 \(successful) · 失败 \(failed) · 跳过 \(skipped)"
        case .pingFinished(let reachable, let total): "检查完成：\(reachable)/\(total) 可达"
        case .timedOut: "执行超时"
        case .rejected: "已拒绝"
        case .serviceUnavailable: "服务不可用"
        case .failed: "执行失败"
        case .unknown: "执行结果未知"
        }
    }

    var detail: String? {
        switch self {
        case .timedOut(let message), .rejected(let message), .serviceUnavailable(let message),
             .failed(let message), .unknown(let message):
            message
        case .awaitingApproval:
            "风险预览显示这条命令很可能需要人工决定，请求已提交。审批侧栏里同一主机上的待办请求可能属于本次执行，也可能属于其他客户端——本窗口无法从协议确认是哪一条，因此不会替你认定。请在审批侧栏按原请求核对后决定；批准只代表授权，实际结果以本窗口收到的响应为准。本窗口不会自动决定或重复提交。"
        case .running:
            "本地请求进行中。关闭窗口或取消本地等待不会终止远端进程，也不会自动重发请求。"
        default:
            nil
        }
    }

    var isFailure: Bool {
        switch self {
        case .timedOut, .rejected, .serviceUnavailable, .failed, .unknown, .nonZeroExit: true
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
}

struct SingleRun: Identifiable, Equatable {
    let id: UUID
    let target: SingleTarget
    let request: ExecutionRequest
    let startedAt: Date
    var phase: ExecutionPhase
    var result: ExecResult?
    var error: String?
    var predictedApproval: Bool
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
         phase: ExecutionPhase, predictedApproval: Bool) {
        self.id = id
        self.target = target
        self.request = request
        self.startedAt = startedAt
        self.phase = phase
        self.predictedApproval = predictedApproval
    }
}

struct BatchRun: Identifiable, Equatable {
    let id: UUID
    let targets: [String]
    let request: ExecMultiRequest
    let startedAt: Date
    var phase: ExecutionPhase
    var response: ExecMultiBatchResult?
    var error: String?
    var predictedApproval: Bool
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
         phase: ExecutionPhase, predictedApproval: Bool) {
        self.id = id
        self.targets = targets
        self.request = request
        self.startedAt = startedAt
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
            return key == "default" && (name == nil || name == "Default") ? "默认分组" : (name ?? key)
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
    private(set) var hosts: [Host] = []
    private(set) var groups: [HostGroup] = []

    // Shared host lookup controls.
    private(set) var hostQuery = ""
    private(set) var groupFilter: String?
    private(set) var tagFilter: String?

    // Single target and draft.
    private(set) var singleTarget: SingleTarget = .local
    private(set) var singleCommand = ""
    private(set) var singleTimeoutText = "60"
    var stdinText = ""
    var maxOutputMiBText = "4"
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

    @ObservationIgnored private var singleTask: Task<Void, Never>?
    @ObservationIgnored private var batchTask: Task<Void, Never>?
    @ObservationIgnored private var pingTask: Task<Void, Never>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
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

    // MARK: Presentation helpers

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

    var singleValidationError: String? {
        if singleCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请输入要执行的命令。"
        }
        switch singleTarget {
        case .host(let name):
            if !hosts.contains(where: { $0.name == name }) { return "所选主机已不存在，请重新选择。" }
        case .local:
            break
        }
        if let error = Self.validateTimeout(singleTimeoutText, label: "超时时间") { return error }
        if let error = Self.validateMaxOutput(maxOutputMiBText) { return error }
        return nil
    }

    var batchValidationError: String? {
        if batchCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请输入要执行的命令。"
        }
        if selectedBatchTargets.isEmpty { return "请至少选择一台主机。" }
        if let error = Self.validateTimeout(batchTimeoutText, label: "超时时间") { return error }
        for (text, label) in [(concurrencyText, "并发数"), (maxFailuresText, "最大失败数"),
                              (batchSizeText, "批次大小"), (pauseBetweenBatchesText, "批次间隔")] {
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

    var batchCommandSuccesses: Int { batchRows.filter { !$0.isFailure }.count }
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
        guard mode != next else { return }
        mode = next
        singleFormError = nil
        batchFormError = nil
        pingFormError = nil
        schedulePreview()
    }

    func setHostQuery(_ value: String) { hostQuery = value }
    func setGroupFilter(_ value: String?) { groupFilter = value }
    func setTagFilter(_ value: String?) { tagFilter = value }

    func setSingleTarget(_ target: SingleTarget) {
        guard singleTarget != target else { return }
        singleTarget = target
        if singleRun?.phase.isActive != true { singleRun = nil }
        singleFormError = nil
        schedulePreview()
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
        guard hosts.contains(where: { $0.name == name }) else { return }
        if batchSelection.contains(name) { batchSelection.remove(name) }
        else { batchSelection.insert(name) }
        batchFormError = nil
        schedulePreview()
    }

    func setBatchSelection(_ names: Set<String>) {
        let valid = Set(hosts.map(\.name))
        batchSelection = names.intersection(valid)
        batchFormError = nil
        schedulePreview()
    }

    func selectFilteredBatchHosts() {
        batchSelection.formUnion(filteredHosts.map(\.name))
        batchFormError = nil
        schedulePreview()
    }

    func clearBatchSelection() {
        batchSelection.removeAll()
        batchFormError = nil
        schedulePreview()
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
        hosts = newHosts
        groups = newGroups
        let names = Set(newHosts.map(\.name))
        batchSelection.formIntersection(names)
        pingSelection.formIntersection(names)
        pingResults = pingResults.filter { names.contains($0.key) }
        pingLastHosts = pingLastHosts.filter { names.contains($0) }
        if case .host(let name) = singleTarget, !names.contains(name) {
            singleTarget = newHosts.first.map { .host($0.name) } ?? .local
            if singleRun?.phase.isActive != true { singleRun = nil }
        }
        schedulePreview()
    }

    // MARK: Launch preselect

    func launchPreselect(host: String?, command: String?) {
        mode = .single
        if let host, hosts.contains(where: { $0.name == host }) {
            if singleTarget != .host(host) {
                singleTarget = .host(host)
                if singleRun?.phase.isActive != true { singleRun = nil }
                singleFormError = nil
            }
        } else if case .host(let current) = singleTarget, !hosts.contains(where: { $0.name == current }) {
            singleTarget = hosts.first.map { .host($0.name) } ?? .local
        }
        if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            singleCommand = command
            singleFormError = nil
        }
        schedulePreview()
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
            let timeout = Self.optionalTimeout(singleTimeoutText)
            singleRisk = RiskAssessment(checking: true, localTarget: target == .local)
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
        var assessment = RiskAssessment(checking: false, localTarget: target == .local)
        do {
            switch target {
            case .local:
                let result = try await service.checkRisk(RiskCheckRequest(command: command, host: nil))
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
            assessment.error = error.localizedDescription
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
            assessment.error = error.localizedDescription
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
            throw ValidationError("超时时间必须是 1–86400 之间的整数秒。")
        }
        return value
    }

    private static func validateTimeout(_ text: String, label: String) -> String? {
        do { _ = try parseTimeout(text); return nil }
        catch { return (error as? ValidationError)?.message ?? "\(label)无效。" }
    }

    private static func validateNonNegative(_ text: String, label: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), value >= 0, value <= 86_400 else {
            return "\(label)必须是非负整数。"
        }
        return nil
    }

    private static func parseNonNegative(_ text: String, label: String) throws -> Int? {
        if let error = validateNonNegative(text, label: label) { throw ValidationError(error) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : Int(trimmed)
    }

    private static func validateMaxOutput(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let mib = Int(trimmed), mib > 0, mib <= 4096 else {
            return "输出上限必须是 1–4096 之间的整数 MiB。"
        }
        return nil
    }

    private static func parseMaxOutputBytes(_ text: String) throws -> Int? {
        if let error = validateMaxOutput(text) { throw ValidationError(error) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let mib = Int(trimmed) else { return nil }
        let (bytes, overflow) = mib.multipliedReportingOverflow(by: 1024 * 1024)
        if overflow { throw ValidationError("输出上限过大。") }
        return bytes
    }

    private static func parsedOptional(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func makeSingleRequest() throws -> ExecutionRequest {
        if let error = singleValidationError { throw ValidationError(error) }
        let host: String
        switch singleTarget {
        case .host(let name): host = name
        case .local: host = "local"
        }
        return ExecutionRequest(
            host: host,
            command: singleCommand,
            force: force,
            timeoutSecs: try Self.parseTimeout(singleTimeoutText),
            stdin: stdinText.isEmpty ? nil : stdinText,
            maxOutputBytes: try Self.parseMaxOutputBytes(maxOutputMiBText),
            reason: Self.parsedOptional(reasonText),
            changeId: Self.parsedOptional(changeIdText),
            sideEffect: Self.parsedOptional(sideEffectText),
            source: "native"
        )
    }

    func makeBatchRequest() throws -> ExecMultiRequest {
        if let error = batchValidationError { throw ValidationError(error) }
        let targets = selectedBatchTargets
        let strategy = ExecutionStrategy(
            concurrency: try Self.parseNonNegative(concurrencyText, label: "并发数"),
            maxFailures: try Self.parseNonNegative(maxFailuresText, label: "最大失败数"),
            batchSize: try Self.parseNonNegative(batchSizeText, label: "批次大小"),
            pauseBetweenBatchesSecs: try Self.parseNonNegative(pauseBetweenBatchesText, label: "批次间隔")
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
            source: "native"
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
        let request: ExecutionRequest
        do { request = try makeSingleRequest() }
        catch {
            singleFormError = (error as? ValidationError)?.message ?? error.localizedDescription
            return false
        }
        singleFormError = nil
        let predicted = !request.force && singleRisk.requiresApproval
        let run = SingleRun(target: singleTarget, request: request, startedAt: Date(),
                            phase: predicted ? .awaitingApproval : .running,
                            predictedApproval: predicted)
        singleRun = run
        singleTask?.cancel()
        singleTask = Task { [weak self] in
            await self?.performSingle(id: run.id, request: request)
        }
        return true
    }

    private func performSingle(id: UUID, request: ExecutionRequest) async {
        do {
            let result = try await service.executeSingle(
                request, timeout: Self.singleRequestTimeout(request.timeoutSecs))
            guard !Task.isCancelled, singleRun?.id == id else { return }
            singleRun?.result = result
            singleRun?.error = nil
            singleRun?.finishedAt = Date()
            singleRun?.phase = result.exitCode.map { $0 == 0 ? .success : .nonZeroExit($0) } ?? .noExitCode
        } catch {
            guard !Task.isCancelled, singleRun?.id == id else { return }
            let phase = Self.classifyFailure(error)
            singleRun?.phase = phase
            singleRun?.error = error.localizedDescription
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
        let run = BatchRun(targets: request.hosts, request: request, startedAt: Date(),
                           phase: predicted ? .awaitingApproval : .running,
                           predictedApproval: predicted)
        batchRun = run
        batchResultTab = .all
        batchActiveHost = request.hosts.first
        batchBaselineHost = request.hosts.first
        batchTask?.cancel()
        batchTask = Task { [weak self] in
            await self?.performBatch(id: run.id, request: request)
        }
        return true
    }

    private func performBatch(id: UUID, request: ExecMultiRequest) async {
        do {
            let response = try await service.executeBatch(
                request, timeout: Self.batchRequestTimeout(request.timeoutSecs,
                                                           hostCount: request.hosts.count))
            guard !Task.isCancelled, batchRun?.id == id else { return }
            batchRun?.response = response
            batchRun?.error = nil
            batchRun?.finishedAt = Date()
            // Daemon `successful` counts hosts that returned any ExecResult
            // (including a non-zero exit). The user-facing summary counts
            // exit 0 as success and everything else as failure.
            let rows = ExecutionCompare.rows(targets: request.hosts, response: response)
            batchRun?.phase = .batchFinished(
                successful: rows.filter { !$0.isFailure }.count,
                failed: rows.filter(\.isFailure).count,
                skipped: response.skipped)
        } catch {
            guard !Task.isCancelled, batchRun?.id == id else { return }
            let phase = Self.classifyFailure(error)
            batchRun?.phase = phase
            batchRun?.error = error.localizedDescription
            batchRun?.finishedAt = Date()
        }
    }

    @discardableResult
    func runPing(hosts requested: [String]? = nil) -> Bool {
        guard !pingBusy else { return false }
        let names: [String]
        if let requested {
            var seen = Set<String>()
            names = requested.filter { seen.insert($0).inserted }
        } else {
            names = selectedPingTargets
        }
        guard !names.isEmpty else {
            pingFormError = "请至少选择一台主机。"
            return false
        }
        let timeout: Int?
        do { timeout = try Self.parseTimeout(pingTimeoutText) }
        catch {
            pingFormError = (error as? ValidationError)?.message ?? error.localizedDescription
            return false
        }
        pingFormError = nil
        pingError = nil
        pingLastHosts = names
        pingResults = [:]
        pingPhase = .running
        pingTask?.cancel()
        let request = PingRequest(hosts: names, timeoutSecs: timeout)
        pingTask = Task { [weak self] in
            await self?.performPing(request: request, names: names)
        }
        return true
    }

    func recheckPing() {
        guard !pingLastHosts.isEmpty else { return }
        _ = runPing(hosts: pingLastHosts)
    }

    func recheckPing(host: String) {
        _ = runPing(hosts: [host])
    }

    private func performPing(request: PingRequest, names: [String]) async {
        do {
            let results = try await service.pingHosts(
                request, timeout: Self.pingRequestTimeout(request.timeoutSecs))
            guard !Task.isCancelled else { return }
            var byHost: [String: PingResult] = [:]
            for result in results where byHost[result.host] == nil { byHost[result.host] = result }
            pingResults = byHost
            let reachable = names.filter { byHost[$0]?.reachable == true }.count
            pingPhase = .pingFinished(reachable: reachable, total: names.count)
        } catch {
            guard !Task.isCancelled else { return }
            let phase = Self.classifyFailure(error)
            pingPhase = phase
            pingError = error.localizedDescription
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
        previewTask?.cancel(); previewTask = nil
        previewGeneration &+= 1
        singleRisk.checking = false
        batchRisk.checking = false
        if var run = singleRun, run.phase.isActive {
            singleTask?.cancel(); singleTask = nil
            run.phase = .unknown("窗口已关闭，本地等待已取消；请求可能已到达 daemon，远端进程是否仍在运行未知。未自动重试，请在审计中核对。")
            run.finishedAt = Date()
            singleRun = run
        } else { singleTask?.cancel(); singleTask = nil }
        if var run = batchRun, run.phase.isActive {
            batchTask?.cancel(); batchTask = nil
            run.phase = .unknown("窗口已关闭，本地等待已取消；请求可能已到达 daemon，远端进程是否仍在运行未知。未自动重试，请在审计中核对。")
            run.finishedAt = Date()
            batchRun = run
        } else { batchTask?.cancel(); batchTask = nil }
        if pingPhase == .running {
            pingTask?.cancel(); pingTask = nil
            pingPhase = .unknown("窗口已关闭，连通性检查已取消。")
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
            return .unknown("请求已发出但未收到确定回复：\(daemon.message)。不会自动重试，请先核对审计。")
        case .response:
            let status = daemon.status ?? 0
            let message = daemon.message
            let lower = message.lowercased()
            let rejectedWords = ["reject", "拒绝", "blocked", "阻止", "not allowed", "denied",
                                 "only human", "仅人工", "approval required", "需要审批",
                                 "scope", "not permitted"]
            switch status {
            case 408: return .timedOut("等待审批超时：\(message)")
            case 423: return .rejected("执行已暂停：\(message)")
            case 429: return .rejected("执行限额：\(message)")
            case 503: return .unknown("服务关闭导致结果未知：\(message)（未自动重试）")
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
        let detail = row.error ?? (row.missing ? "daemon 未返回该主机的结果" : "无结果")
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

    func launch(host: String? = nil, command: String? = nil) {
        guard let workspace else { return }
        if model == nil {
            let created = ExecutionModel(service: workspace, hosts: workspace.hosts,
                                         groups: workspace.hostGroups)
            if let initial = host ?? workspace.selected,
               workspace.hosts.contains(where: { $0.name == initial }) {
                created.setSingleTarget(.host(initial))
            } else if let first = workspace.hosts.first {
                created.setSingleTarget(.host(first.name))
            } else {
                created.setSingleTarget(.local)
            }
            if let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                created.setSingleCommand(command)
            }
            model = created
        } else if let model {
            model.sync(hosts: workspace.hosts, groups: workspace.hostGroups)
            if host != nil || command != nil {
                model.launchPreselect(host: host, command: command)
            }
        }
        showWindow()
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
