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

    /// What the sheet shows for this pane. Two panes on one host must read
    /// differently, so the pane number is always present.
    var label: String { "\(tabTitle) · 窗格 \(paneNumber)" }
}

/// The broadcast sheet's state machine.
///
/// The rules it encodes, in the order they bite:
///
/// 1. A target set is frozen when previewed. Changing the command, the targets,
///    a target's `terminal_id`, or the daemon instance invalidates the preview —
///    the run route would otherwise act on a plan the user never saw.
/// 2. Submitting is one request per confirmation. A second click while one is in
///    flight is ignored, never queued.
/// 3. The run's answer is read per target. `sent` means enqueued; nothing in
///    this model ever calls that "executed".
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
    var selected: Set<String> = []
    var command = ""
    private(set) var preview: BroadcastResponse?
    private(set) var result: BroadcastResponse?
    private(set) var previewError: String?
    private(set) var submitError: String?
    private(set) var validation: BroadcastValidation?
    /// Set when the run's reply never arrived. Nothing is retried; the user
    /// re-opens the sheet and re-previews if they want to try again.
    private(set) var replyLost = false

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    /// Guards against a slow preview landing after a newer one.
    @ObservationIgnored private var previewGeneration = UUID()
    @ObservationIgnored private var submitting = false
    /// The exact command and targets the preview was built from.
    @ObservationIgnored private var previewedCommand: String?
    @ObservationIgnored private var previewedTargets: [BroadcastTarget] = []
    @ObservationIgnored private var previewedRevision: UUID?

    func bind(_ daemon: Daemon, revision: UUID?) {
        if self.revision != revision, self.revision != nil {
            reset()
        }
        self.daemon = daemon
        self.revision = revision
    }

    /// Seed the candidate list from the panes that are actually connected now.
    ///
    /// Only panes with a `terminal_id` qualify: a pane still opening, or one
    /// whose socket closed, has no id the daemon could resolve.
    func present(candidates: [BroadcastCandidate], revision: UUID?) {
        self.candidates = candidates
        self.revision = revision
        // Every eligible pane is ticked by default, per the task card, and the
        // count is stated in the sheet rather than left implicit.
        selected = Set(candidates.map(\.terminalId))
        phase = .selecting
        preview = nil
        result = nil
        previewError = nil
        submitError = nil
        validation = nil
        replyLost = false
        previewedCommand = nil
        previewedTargets = []
        previewedRevision = nil
    }

    func reset() {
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
        previewedCommand = nil
        previewedTargets = []
        previewedRevision = nil
        previewGeneration = UUID()
        submitting = false
        daemon = nil
        revision = nil
    }

    var liveIDs: Set<String> { Set(candidates.map(\.terminalId)) }

    var chosen: [BroadcastCandidate] {
        candidates.filter { selected.contains($0.terminalId) }
    }

    var targets: [BroadcastTarget] {
        chosen.map { BroadcastTarget(terminalId: $0.terminalId, host: $0.host) }
    }

    /// The validation the current inputs would fail, if any.
    func currentValidation() -> BroadcastValidation? {
        BroadcastValidation.check(command: command, targets: targets, live: liveIDs)
    }

    /// Whether the preview still describes what a submit would send.
    var previewIsCurrent: Bool {
        guard phase == .previewed || phase == .submitting else { return false }
        return previewedCommand == command
            && previewedTargets == targets
            && previewedRevision == revision
    }

    /// Whether submit may be pressed: a current, non-refusing preview.
    var canSubmit: Bool {
        guard previewIsCurrent, let preview else { return false }
        guard !submitting else { return false }
        // A preview that names a refused target must not be submitted: the run
        // would be all-or-nothing, so it would send nothing anyway, and the
        // sheet would have shown a plan it knew could not go.
        return preview.targets.allSatisfy { $0.error == nil && $0.authorized != false }
    }

    /// Drop a preview whose inputs no longer match.
    ///
    /// Called when the command or the target set changes. The sheet keeps
    /// showing the old verdicts but marks them stale and refuses to submit.
    func invalidatePreview() {
        guard phase == .previewed else { return }
        phase = .selecting
        preview = nil
        previewedCommand = nil
        previewedTargets = []
        previewedRevision = nil
        previewGeneration = UUID()
    }

    // MARK: - Preview

    func previewNow() async {
        guard let daemon, let revision else { return }
        if let problem = currentValidation() {
            validation = problem
            preview = nil
            phase = .selecting
            return
        }
        validation = nil
        previewError = nil
        let generation = UUID()
        previewGeneration = generation
        phase = .previewing
        let request = BroadcastRequest(targets: targets, command: command)
        let frozen = request.targets
        do {
            let response = try await daemon.post(BroadcastResponse.self,
                                                 "/terminal/broadcast/preview",
                                                 body: request, revision: revision)
            // A newer preview (or a reset) wins.
            guard previewGeneration == generation, self.revision == revision else { return }
            preview = response
            previewedCommand = command
            previewedTargets = frozen
            previewedRevision = revision
            phase = .previewed
        } catch {
            guard previewGeneration == generation, self.revision == revision else { return }
            preview = nil
            previewError = SessionFailure.classify(error).text
            phase = .selecting
        }
    }

    // MARK: - Submit

    /// Send once. Returns the response, or nil when nothing was sent.
    @discardableResult
    func submit() async -> BroadcastResponse? {
        guard let daemon, let revision, canSubmit, !submitting else { return nil }
        submitting = true
        phase = .submitting
        submitError = nil
        replyLost = false
        let request = BroadcastRequest(targets: previewedTargets, command: command)
        do {
            let response = try await daemon.post(BroadcastResponse.self,
                                                 "/terminal/broadcast",
                                                 body: request, revision: revision)
            submitting = false
            guard self.revision == revision else { return nil }
            result = response
            phase = .finished
            return response
        } catch let error as DaemonError where error.kind == .resultUnknown {
            // The request may have reached the daemon. Saying "failed" would be
            // wrong and resending could run the command twice.
            submitting = false
            replyLost = true
            submitError = "提交结果未知：\(error.message)。为避免重复执行，不会自动重发。请稍后在审计中核对是否已发送。"
            phase = .finished
            return nil
        } catch {
            submitting = false
            submitError = SessionFailure.classify(error).text
            phase = .previewed
            return nil
        }
    }

    // MARK: - Result reading

    /// One target's outcome in words that do not overstate it.
    ///
    /// `sent` is "已入队" and nothing more: the daemon wrote the line into that
    /// terminal's input queue, and the remote shell may not have run anything.
    static func outcomeText(_ verdict: BroadcastVerdict, ran: Bool) -> String {
        if let error = verdict.error, !error.isEmpty { return error }
        if verdict.authorized == false { return "未授权" }
        if ran {
            if verdict.sent == true { return "已入队" }
            return "未入队"
        }
        // Preview: authorized only means nothing has refused it yet.
        if verdict.requiresApproval == true { return "需要审批" }
        if verdict.authorized == true { return "预览通过" }
        return "未通过"
    }

    /// A one-line summary that never claims execution.
    var summary: String {
        guard let result else { return "" }
        let enqueued = result.targets.filter { $0.sent == true }.count
        let refused = result.targets.filter { $0.error != nil || $0.authorized == false }.count
        var parts = ["已入队 \(enqueued) 个终端"]
        if refused > 0 { parts.append("未通过 \(refused) 个") }
        parts.append("广播 ID \(String(result.broadcastId.prefix(8)))")
        return parts.joined(separator: " · ")
    }
}
