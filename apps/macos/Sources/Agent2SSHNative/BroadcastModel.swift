import Foundation
import Observation

/// One selectable pane in the broadcast sheet.
///
/// Built from a live `TerminalSession`, so it carries the daemon instance, the
/// `terminal_id` and the alias the connection was opened with — the three facts
/// that make it distinguishable from another pane on the same host.
struct BroadcastCandidate: Identifiable, Equatable, Sendable {
    let terminalId: String
    let host: String
    let address: String
    let tabTitle: String
    let paneNumber: Int
    let revision: UUID

    var id: String { terminalId }
    var target: BroadcastTarget { BroadcastTarget(terminalId: terminalId, host: host) }

    /// What the sheet shows for this pane. Two panes on one host must read
    /// differently, so the pane number is always present.
    var label: String { L("\(tabTitle) · 窗格 \(paneNumber)") }
}

/// The live set a broadcast may target, read from the authoritative source.
struct BroadcastLiveState: Equatable, Sendable {
    let candidates: [BroadcastCandidate]
    let revision: UUID?

    var liveTargets: [BroadcastTarget] { candidates.map(\.target) }
}

/// The two broadcast routes, behind one small seam.
///
/// Production binds this to the real `Daemon`; tests can decorate or replace
/// it to hold a response open without changing the model's rules. The run
/// timeout deliberately covers a full approval wait: the daemon's default TTL
/// is 300 seconds, and the generic 8-second request timeout must never truncate
/// a request that is waiting for a person.
struct BroadcastTransport: Sendable {
    static let previewTimeout: TimeInterval = 30
    static let runTimeout: TimeInterval = 3_600

    let preview: @Sendable (BroadcastRequest, UUID) async throws -> BroadcastResponse
    let run: @Sendable (BroadcastRequest, UUID) async throws -> BroadcastResponse

    static func live(_ daemon: Daemon) -> BroadcastTransport {
        BroadcastTransport(
            preview: { request, revision in
                try await daemon.post(BroadcastResponse.self, "/terminal/broadcast/preview",
                                      body: request, revision: revision, timeout: previewTimeout)
            },
            run: { request, revision in
                try await daemon.post(BroadcastResponse.self, "/terminal/broadcast",
                                      body: request, revision: revision, timeout: runTimeout)
            })
    }
}

/// The immutable facts a preview was requested for.
///
/// Every confirmation and submit reads this snapshot, never the live editor.
/// `commandBytes` is the UTF-8 identity used for comparisons so canonically
/// equivalent Unicode spellings cannot substitute for each other.
struct BroadcastPreviewSnapshot: Equatable, Sendable {
    let generation: UInt64
    let revision: UUID
    let command: String
    let commandBytes: [UInt8]
    let targets: [BroadcastTarget]
    let liveTargets: [BroadcastTarget]
}

/// The broadcast sheet's state machine.
///
/// 1. A preview freezes the command bytes, the explicit target set, the live
///    candidate universe, the daemon revision and a request generation. Any
///    change to the command, targets, live connections or instance bumps the
///    generation, so a late response cannot land on newer inputs — even after
///    the text is edited back to its old value.
/// 2. A response is only accepted when it corresponds one-to-one with the
///    frozen targets: no empty, missing, extra, duplicate or host-mismatched
///    targets, and no missing authorization state.
/// 3. Submit builds its request body only from the frozen snapshot after
///    re-checking the authoritative live target set. It sends at most once;
///    unknown outcomes are never retried.
/// 4. The run route may wait for an approval. Closing the sheet while it is in
///    flight keeps the task and its result; the main window stays usable so the
///    approval sidebar is reachable.
@MainActor @Observable
final class BroadcastModel {
    enum Phase: Equatable, Sendable {
        case selecting
        case previewing
        case previewed
        case submitting
        case finished
    }

    private(set) var phase = Phase.selecting
    private(set) var candidates: [BroadcastCandidate] = []
    var selected: Set<String> = [] {
        didSet {
            guard selected != oldValue else { return }
            invalidatePreview()
        }
    }
    var command = "" {
        didSet {
            // Byte-exact: NFC/NFD spellings compare equal as Swift Strings but
            // reach the daemon as different commands.
            guard !BroadcastBytes.equal(command, oldValue) else { return }
            invalidatePreview()
        }
    }
    private(set) var preview: BroadcastResponse?
    private(set) var result: BroadcastResponse?
    private(set) var previewError: String?
    private(set) var submitError: String?
    private(set) var validation: BroadcastValidation?
    /// Set when the run's reply never arrived or was structurally untrustworthy.
    /// Nothing is retried; the user re-opens the sheet and re-previews if they
    /// want to check again, and the audit is the source of truth.
    private(set) var replyLost = false
    /// True when the response was received but failed the correspondence
    /// check, so it cannot be reported as a result.
    private(set) var responseInvalid = false

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var transport: BroadcastTransport?
    @ObservationIgnored private let transportOverride: BroadcastTransport?
    @ObservationIgnored private let decorateLiveTransport:
        ((BroadcastTransport) -> BroadcastTransport)?
    @ObservationIgnored private var transportDaemon: ObjectIdentifier?
    @ObservationIgnored private var transportRevision: UUID?
    @ObservationIgnored private var liveProvider: (@MainActor () -> BroadcastLiveState)?
    /// Monotonic preview request generation. Every invalidation and every new
    /// preview bumps it; no task or cancel path substitutes for this check.
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var activePreview: ActivePreview?
    @ObservationIgnored private var submitting = false
    /// Monotonic run generation; reset/shutdown invalidates a late run reply.
    @ObservationIgnored private var runGeneration: UInt64 = 0
    @ObservationIgnored private var activeSubmission: ActiveSubmission?
    @ObservationIgnored private var submitTask: Task<BroadcastResponse?, Never>?
    @ObservationIgnored private var submitTaskToken: UInt64?

    private struct ActivePreview {
        let snapshot: BroadcastPreviewSnapshot
        let response: BroadcastResponse
    }

    private struct SubmissionPlan {
        let snapshot: BroadcastPreviewSnapshot
        let request: BroadcastRequest
        let previewBroadcastId: String
        let token: UInt64
    }

    private struct ActiveSubmission {
        let snapshot: BroadcastPreviewSnapshot
        let request: BroadcastRequest
        let previewBroadcastId: String
        let token: UInt64
    }

    init(transport: BroadcastTransport? = nil,
         transportDecorator: ((BroadcastTransport) -> BroadcastTransport)? = nil) {
        self.transportOverride = transport
        self.decorateLiveTransport = transportDecorator
    }

    // MARK: - Lifecycle

    func bind(_ daemon: Daemon, revision: UUID?) {
        let changed = self.revision != revision && self.revision != nil
        if changed {
            if phase == .submitting {
                // Keep the in-flight run so its reply can still report the
                // outcome; its revision is frozen and will not be re-sent.
                previewGeneration &+= 1
                activePreview = nil
                preview = nil
                previewError = nil
                validation = nil
            } else {
                reset()
            }
        }
        self.daemon = daemon
        self.revision = revision
        if let transportOverride {
            transport = transportOverride
        } else {
            let identifier = ObjectIdentifier(daemon)
            if transport == nil || transportDaemon != identifier || transportRevision != revision {
                let live = BroadcastTransport.live(daemon)
                transport = decorateLiveTransport?(live) ?? live
                transportDaemon = identifier
                transportRevision = revision
            }
        }
    }

    /// Called when the workspace sees the daemon instance change. Invalidates
    /// any preview immediately; an in-flight run is kept so the network layer
    /// can report its result (or unknown outcome) rather than be discarded.
    func daemonRevisionChanged(_ newRevision: UUID?) {
        guard newRevision != revision else { return }
        previewGeneration &+= 1
        activePreview = nil
        preview = nil
        previewError = nil
        validation = nil
        if phase == .previewing || phase == .previewed {
            phase = .selecting
        }
    }

    func setLiveProvider(_ provider: @escaping @MainActor () -> BroadcastLiveState) {
        liveProvider = provider
    }

    /// Seed the candidate list from the panes that are actually connected now.
    /// Every eligible pane is ticked by default; the count is stated in the
    /// sheet rather than left implicit.
    func present(candidates: [BroadcastCandidate], revision: UUID?) {
        previewGeneration &+= 1
        self.candidates = candidates
        self.revision = revision
        selected = Set(candidates.map(\.terminalId))
        phase = .selecting
        preview = nil
        result = nil
        previewError = nil
        submitError = nil
        validation = nil
        replyLost = false
        responseInvalid = false
        activePreview = nil
        activeSubmission = nil
        submitting = false
        runGeneration &+= 1
    }

    func reset() {
        submitTask?.cancel()
        submitTask = nil
        submitTaskToken = nil
        previewGeneration &+= 1
        runGeneration &+= 1
        phase = .selecting
        candidates = []
        selected = []
        command = ""
        preview = nil
        result = nil
        previewError = nil
        submitError = nil
        validation = nil
        replyLost = false
        responseInvalid = false
        activePreview = nil
        activeSubmission = nil
        submitting = false
        daemon = nil
        revision = nil
        transport = nil
        transportDaemon = nil
        transportRevision = nil
        liveProvider = nil
    }

    /// Application shutdown: cancel the background worker and drop state.
    func shutdown() {
        submitTask?.cancel()
        reset()
    }

    var liveIDs: Set<String> { Set(candidates.map(\.terminalId)) }

    var chosen: [BroadcastCandidate] {
        candidates.filter { selected.contains($0.terminalId) }
    }

    var targets: [BroadcastTarget] {
        chosen.map(\.target)
    }

    /// Whether this model has a run in flight or an unacknowledged result that
    /// must survive closing the sheet.
    var hasRunState: Bool {
        phase == .submitting
            || (phase == .finished && (result != nil || replyLost || responseInvalid))
    }

    /// Update the candidate list from the authoritative live source without
    /// adding newly opened panes to the user's explicit selection. Any change
    /// to the live identity set or revision invalidates the preview.
    func syncLive(candidates incoming: [BroadcastCandidate], revision incomingRevision: UUID?) {
        guard incomingRevision == revision else {
            invalidatePreview()
            return
        }
        let oldTargets = candidates.map(\.target)
        let newTargets = incoming.map(\.target)
        let liveChanged = !Self.sameTargets(oldTargets, newTargets)
        let liveIDs = Set(incoming.map(\.terminalId))
        let pruned = selected.intersection(liveIDs)
        if candidates != incoming {
            candidates = incoming
        }
        if pruned != selected {
            selected = pruned
        }
        if liveChanged {
            invalidatePreview()
        }
    }

    /// The validation the current inputs would fail, if any.
    func currentValidation() -> BroadcastValidation? {
        BroadcastValidation.check(command: command, targets: targets,
                                  liveTargets: candidates.map(\.target))
    }

    /// Whether the preview still describes what a submit would send.
    var previewIsCurrent: Bool {
        guard phase == .previewed || phase == .submitting,
              let active = activePreview,
              let live = currentLiveForCheck() else { return false }
        return snapshotMatchesCurrent(active.snapshot, live: live)
    }

    /// The frozen snapshot currently backing a preview, if any. Read-only:
    /// callers can inspect it but every submit path uses the internal copy.
    var frozenPreviewSnapshot: BroadcastPreviewSnapshot? { activePreview?.snapshot }

    /// The snapshot a confirmation dialog may bind to. Captured when the user
    /// opens the final confirmation; the confirm action re-checks this exact
    /// generation so a newer preview cannot be submitted under an old dialog.
    var confirmableSnapshot: BroadcastPreviewSnapshot? {
        guard phase == .previewed, canSubmit, let active = activePreview else { return nil }
        return active.snapshot
    }

    /// Whether submit may be pressed: a current, structurally valid,
    /// non-refusing preview with a live target set that still matches exactly.
    var canSubmit: Bool {
        guard phase == .previewed, !submitting, let active = activePreview else { return false }
        guard let live = currentLiveForCheck(),
              snapshotMatchesCurrent(active.snapshot, live: live) else { return false }
        let response = active.response
        guard response.correspondenceIssues(expected: active.snapshot.targets,
                                            preview: true).isEmpty,
              response.isSubmitEligiblePreview else { return false }
        return BroadcastValidation.check(command: active.snapshot.command,
                                         targets: active.snapshot.targets,
                                         liveTargets: active.snapshot.liveTargets) == nil
    }

    /// Drop a preview whose inputs no longer match.
    ///
    /// Works in `.previewing` as well as `.previewed`: an edit while a preview
    /// is in flight bumps the generation so the late reply is discarded instead
    /// of being attributed to the new command. A user who edits A → B → A still
    /// cannot revive the old reply.
    func invalidatePreview() {
        previewGeneration &+= 1
        activePreview = nil
        preview = nil
        previewError = nil
        validation = nil
        if phase == .previewing || phase == .previewed {
            phase = .selecting
        }
    }

    // MARK: - Preview

    func previewNow() async {
        guard daemon != nil, let revision, transport != nil else { return }
        guard phase != .submitting && phase != .finished else { return }
        guard let live = currentLive(), live.revision == revision else {
            previewError = L("本地服务实例已变化，请关闭后重新打开广播。")
            invalidatePreview()
            return
        }
        syncLive(candidates: live.candidates, revision: live.revision)
        guard self.revision == revision, phase != .submitting, phase != .finished else { return }
        let frozenTargets = targets
        if let problem = BroadcastValidation.check(command: command, targets: frozenTargets,
                                                    liveTargets: live.candidates.map(\.target)) {
            validation = problem
            previewGeneration &+= 1
            activePreview = nil
            preview = nil
            previewError = nil
            phase = .selecting
            return
        }
        validation = nil
        previewError = nil
        submitError = nil
        replyLost = false
        responseInvalid = false
        previewGeneration &+= 1
        let generation = previewGeneration
        let snapshot = BroadcastPreviewSnapshot(
            generation: generation,
            revision: revision,
            command: command,
            commandBytes: Array(command.utf8),
            targets: frozenTargets,
            liveTargets: live.candidates.map(\.target))
        activePreview = nil
        preview = nil
        phase = .previewing
        let request = BroadcastRequest(targets: snapshot.targets, command: snapshot.command)
        guard let transport else { return }
        do {
            let response = try await transport.preview(request, revision)
            // Only the exact snapshot that issued this request may accept the
            // reply. A newer preview, an edit, a target change and an instance
            // change all move this check out of reach.
            guard previewGeneration == generation, phase == .previewing,
                  self.revision == revision,
                  let liveNow = currentLive(), liveNow.revision == revision,
                  snapshotMatchesCurrent(snapshot, live: liveNow) else {
                if previewGeneration == generation, phase == .previewing {
                    previewQuestioned(L("目标或连接状态已变化，预览已失效，请重新预览。"))
                }
                return
            }
            let issues = response.correspondenceIssues(expected: snapshot.targets, preview: true)
            guard issues.isEmpty else {
                previewQuestioned(L("预览响应无效：\(issues[0].description)。请重新预览。"))
                return
            }
            activePreview = ActivePreview(snapshot: snapshot, response: response)
            preview = response
            phase = .previewed
        } catch {
            guard previewGeneration == generation, phase == .previewing,
                  self.revision == revision else { return }
            previewQuestioned(Self.transportErrorText(error))
        }
    }

    private func previewQuestioned(_ message: String) {
        previewGeneration &+= 1
        activePreview = nil
        preview = nil
        previewError = message
        validation = nil
        phase = .selecting
    }

    // MARK: - Submit

    /// Confirm and start the run in the background so the sheet can close and
    /// the main window's approval sidebar stays reachable. Returns false when
    /// the preview is no longer valid (nothing is sent).
    @discardableResult
    func startSubmit(expectedGeneration: UInt64? = nil) -> Bool {
        guard let plan = freezeSubmission(expectedGeneration: expectedGeneration) else {
            return false
        }
        let token = plan.token
        let task = Task { [weak self] in
            await self?.performSubmit(plan)
        }
        submitTask = task
        submitTaskToken = token
        return true
    }

    /// Send once. Returns the response, or nil when nothing was sent or the
    /// outcome is unknown. Tests and callers that prefer to await use this;
    /// the sheet uses `startSubmit` so dismissing the sheet cannot lose work.
    @discardableResult
    func submit() async -> BroadcastResponse? {
        guard let plan = freezeSubmission() else { return nil }
        return await performSubmit(plan)
    }

    private func freezeSubmission(expectedGeneration: UInt64? = nil) -> SubmissionPlan? {
        guard !submitting, daemon != nil, revision != nil, transport != nil else { return nil }
        guard phase == .previewed, let active = activePreview else { return nil }
        if let expectedGeneration, active.snapshot.generation != expectedGeneration {
            submitError = L("确认已过期（预览已更新），请重新预览后再提交。")
            invalidatePreview()
            return nil
        }
        guard canSubmit else {
            submitError = L("预览或目标已失效，请重新预览后再提交。")
            invalidatePreview()
            return nil
        }
        let snapshot = active.snapshot
        let request = BroadcastRequest(targets: snapshot.targets, command: snapshot.command)
        let token = runGeneration &+ 1
        runGeneration = token
        submitting = true
        submitError = nil
        replyLost = false
        responseInvalid = false
        result = nil
        phase = .submitting
        activeSubmission = ActiveSubmission(snapshot: snapshot, request: request,
                                           previewBroadcastId: active.response.broadcastId,
                                           token: token)
        return SubmissionPlan(snapshot: snapshot, request: request,
                              previewBroadcastId: active.response.broadcastId, token: token)
    }

    private func performSubmit(_ plan: SubmissionPlan) async -> BroadcastResponse? {
        guard let transport else { return nil }
        do {
            let response = try await transport.run(plan.request, plan.snapshot.revision)
            guard runGeneration == plan.token else { return nil }
            submitting = false
            activeSubmission = nil
            let issues = response.correspondenceIssues(
                expected: plan.snapshot.targets,
                preview: false,
                previewBroadcastId: plan.previewBroadcastId)
            if issues.isEmpty {
                result = response
                phase = .finished
                activePreview = nil
                submitError = nil
                replyLost = false
                responseInvalid = false
                clearSubmitTask(token: plan.token)
                return response
            }
            result = nil
            replyLost = true
            responseInvalid = true
            submitError = L("广播响应与已确认的目标不匹配：\(issues[0].description)。发送结果待确认，不会自动重发；请回查审计。")
            phase = .finished
            activePreview = nil
            clearSubmitTask(token: plan.token)
            return nil
        } catch let error as DaemonError where error.kind == .response
                    && (400..<500).contains(error.status ?? 0) {
            // An explicit 4xx is a refusal before any enqueue (the run route
            // reports per-target refusals inside a 200). It is safe to show.
            guard runGeneration == plan.token else { return nil }
            submitting = false
            activeSubmission = nil
            submitError = L("广播请求被拒绝：\(error.message)")
            phase = activePreview != nil ? .previewed : .selecting
            clearSubmitTask(token: plan.token)
            return nil
        } catch {
            // The request may have reached the daemon; a timeout, dropped reply
            // or instance change could have executed it. Never resend.
            guard runGeneration == plan.token else { return nil }
            submitting = false
            activeSubmission = nil
            result = nil
            replyLost = true
            responseInvalid = false
            let detail = (error as? DaemonError)?.message ?? error.localizedDescription
            submitError = L("提交结果未知：\(detail)。请求可能已送达本地服务；为避免重复执行，不会自动重发。请回查审计并核对各终端状态。")
            phase = .finished
            activePreview = nil
            clearSubmitTask(token: plan.token)
            return nil
        }
    }

    private func clearSubmitTask(token: UInt64) {
        guard submitTaskToken == token else { return }
        submitTask = nil
        submitTaskToken = nil
    }

    // MARK: - Live state and snapshot matching

    private func currentLive() -> BroadcastLiveState? {
        if let liveProvider { return liveProvider() }
        guard let revision else { return nil }
        return BroadcastLiveState(candidates: candidates, revision: revision)
    }

    /// Live state for a pure validity check. A provider whose instance differs
    /// from the bound revision cannot validate a preview.
    private func currentLiveForCheck() -> BroadcastLiveState? {
        guard let live = currentLive(), live.revision == revision else { return nil }
        return live
    }

    private func snapshotMatchesCurrent(_ snapshot: BroadcastPreviewSnapshot,
                                        live: BroadcastLiveState) -> Bool {
        guard snapshot.revision == revision, live.revision == snapshot.revision else { return false }
        guard Array(command.utf8).elementsEqual(snapshot.commandBytes) else { return false }
        // The current selection derived from the sheet's live candidates must
        // still be exactly the frozen target set.
        guard Self.sameTargets(targets, snapshot.targets) else { return false }
        // The whole live target universe must match too: a closed pane, a
        // reconnect with a new terminal_id, or a newly opened pane invalidates
        // the old verdict rather than being silently substituted or added.
        guard Self.sameTargets(live.candidates.map(\.target), snapshot.liveTargets) else { return false }
        return BroadcastValidation.check(command: snapshot.command,
                                         targets: snapshot.targets,
                                         liveTargets: snapshot.liveTargets) == nil
    }

    private static func sameTargets(_ lhs: [BroadcastTarget],
                                    _ rhs: [BroadcastTarget]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        func map(_ targets: [BroadcastTarget]) -> [[UInt8]: String]? {
            var result: [[UInt8]: String] = [:]
            for target in targets {
                let key = BroadcastBytes.key(target.terminalId)
                guard result[key] == nil else { return nil }
                result[key] = target.host
            }
            return result
        }
        guard let left = map(lhs), let right = map(rhs), left.count == right.count else {
            return false
        }
        for (key, host) in left {
            guard let other = right[key], BroadcastBytes.equal(host, other) else { return false }
        }
        return true
    }

    private static func transportErrorText(_ error: any Error) -> String {
        if let daemon = error as? DaemonError { return daemon.message }
        return error.localizedDescription
    }

    // MARK: - Result reading

    /// One target's outcome in words that do not overstate it.
    ///
    /// `sent` is "已入队" and nothing more: the daemon wrote the line into that
    /// terminal's input queue, and the remote shell may not have run anything.
    static func outcomeText(_ verdict: BroadcastVerdict, ran: Bool) -> String {
        if let error = verdict.error, !error.isEmpty { return error }
        if verdict.authorized == false { return L("未授权") }
        if ran {
            if verdict.sent == true { return L("已入队") }
            if verdict.approvalGranted == true { return L("已批准，未入队") }
            return L("未入队")
        }
        // Preview: authorized only means nothing has refused it yet.
        if verdict.requiresApproval == true { return L("需要审批") }
        if verdict.authorized == true { return L("预览通过") }
        return L("未通过")
    }

    /// A one-line preview status that keeps "allowed to ask for approval" and
    /// "approved" apart.
    var previewStatusText: String? {
        guard phase == .previewed, let active = activePreview else { return nil }
        let response = active.response
        if !active.response.correspondenceIssues(expected: active.snapshot.targets,
                                                 preview: true).isEmpty {
            return L("预览响应无效，请重新预览。")
        }
        let refused = response.refusedTargets.count
        if refused > 0 {
            return L("预览有 \(refused) 个目标未通过；全有或全无授权下不会发送。请修正后重新预览。")
        }
        let approval = response.targets.filter { $0.requiresApproval == true }.count
        let direct = response.targets.count - approval
        if approval > 0 && direct > 0 {
            return L("\(direct) 个目标预览通过；\(approval) 个需要审批（尚未批准，提交时由服务端决定）。")
        }
        if approval > 0 {
            return L("\(approval) 个目标需要审批（尚未批准，提交后等待审批决定）。")
        }
        return L("\(direct) 个目标预览通过（提交时仍由服务端授权）。")
    }

    /// A one-line summary that never claims execution.
    var summary: String {
        guard let result else {
            if phase == .submitting { return L("广播进行中：等待本地服务授权或审批…") }
            if replyLost { return L("广播结果待确认（不会自动重发）") }
            return ""
        }
        let total = result.targets.count
        let enqueued = result.targets.filter { $0.sent == true }.count
        let denied = result.targets.filter { $0.authorized == false }.count
        let notEnqueued = total - enqueued
        var parts: [String] = []
        if total > 0 && enqueued == total {
            parts.append(L("全部已入队 \(enqueued)/\(total) 个终端（不代表远端已执行）"))
        } else if enqueued == 0 {
            parts.append(L("未入队任何终端 0/\(total)"))
        } else {
            parts.append(L("部分投递：已入队 \(enqueued)/\(total) 个终端（不代表远端已执行）"))
        }
        if notEnqueued > 0 {
            if denied > 0 {
                parts.append(L("明确未通过 \(denied) 个"))
            }
            let notDelivered = notEnqueued - denied
            if notDelivered > 0 {
                parts.append(L("未入队 \(notDelivered) 个"))
            }
        }
        parts.append(L("广播 ID \(String(result.broadcastId.prefix(8)))"))
        return parts.joined(separator: " · ")
    }
}
