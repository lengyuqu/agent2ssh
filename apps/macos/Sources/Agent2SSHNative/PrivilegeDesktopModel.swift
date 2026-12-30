import Foundation
import Observation

extension PrivilegeDesktopTask {
    func pendingApproval(in scope: PrivilegeDesktopScope) -> DesktopPrivilegeApproval? {
        guard task.status == .waitingApproval, task.commandStarted == .no, !task.outcomeUnknown,
              let approval, approval.daemonInstanceID == scope.daemonInstanceID,
              approval.taskID == id, !approval.approvalID.isEmpty, !approval.planID.isEmpty,
              approval.preview.decision == "approval_required" else { return nil }
        return approval
    }

    func pendingPrompt(in scope: PrivilegeDesktopScope) -> DesktopPrivilegePrompt? {
        guard task.status == .running, task.phase == .waitingUser,
              task.commandStarted == .no, !task.outcomeUnknown,
              let prompt, prompt.binding.daemonInstanceID == scope.daemonInstanceID,
              prompt.binding.taskID == id, !prompt.binding.planID.isEmpty, !prompt.binding.promptID.isEmpty else {
            return nil
        }
        return prompt
    }

    func deadline(for prompt: DesktopPrivilegePrompt) -> Date {
        min(prompt.expiresAt, task.waitingUserUntil ?? prompt.expiresAt)
    }
}

@MainActor @Observable
final class PrivilegeDesktopModel {
    enum Feedback: Equatable {
        case sending, received, cancelledRequested, approvalSubmitted, alreadyHandled, expired, stale, unknown

        var label: String {
            switch self {
            case .sending: L("正在提交…")
            case .received: L("已收到应答，等待任务更新。")
            case .cancelledRequested: L("已提交取消请求，等待任务更新。")
            case .approvalSubmitted: L("已提交审批决定，等待任务更新。")
            case .alreadyHandled: L("这项验证已被处理，正在核对任务。")
            case .expired: L("验证已过期，正在核对任务。")
            case .stale: L("原验证请求已失效，正在核对任务。")
            case .unknown: L("提交回执未确认。请查看原任务状态。")
            }
        }

        init(receipt: DesktopPrivilegeReceipt) {
            switch receipt {
            case .received: self = .received
            case .alreadyHandled: self = .alreadyHandled
            case .expired: self = .expired
            case .stale: self = .stale
            }
        }
    }

    private enum Action: Hashable {
        case approval(task: String, plan: String, approval: String)
        case prompt(DesktopPrivilegePrompt.Binding)
    }

    private(set) var scope: PrivilegeDesktopScope?
    private(set) var rows: [PrivilegeDesktopTask] = []
    private(set) var ownedApprovalIDs: Set<String> = []
    private var inboxIDs: Set<String> = []
    var inbox: [PrivilegeDesktopTask] { rows.filter { inboxIDs.contains($0.id) || locatedTask == $0.id } }
    private(set) var isCurrent = false
    private(set) var notice: String?
    private(set) var locatedTask: String?
    private(set) var locateTicket = UUID()
    private var feedback: [Action: Feedback] = [:]
    @ObservationIgnored private var latestRead = UUID()

    func bind(_ newScope: PrivilegeDesktopScope?) {
        guard newScope != scope else { return }
        latestRead = UUID()
        isCurrent = false
        locatedTask = nil
        // Hiding the local workspace or losing the connection must not reopen
        // an action with an uncertain receipt in the same daemon instance.
        feedback = feedback.mapValues { $0 == .sending ? .unknown : $0 }
        guard let newScope else { return }
        if scope != nil, !rows.isEmpty {
            notice = L("原服务绑定已变化，旧审批和验证已失效。")
        }
        if newScope.daemonInstanceID != scope?.daemonInstanceID {
            ownedApprovalIDs = []
            inboxIDs = []
            feedback = [:]
        }
        scope = newScope
        rows = []
    }

    func refresh(in scope: PrivilegeDesktopScope, adapter: any PrivilegeTaskAdapter,
                 stillCurrent: @MainActor () -> Bool) async -> Bool {
        guard stillCurrent() else { return false }
        bind(scope)
        let ticket = UUID()
        latestRead = ticket
        do {
            let received = try await adapter.snapshot(in: scope)
            guard !Task.isCancelled, stillCurrent(), self.scope == scope, latestRead == ticket else { return false }
            let groups = Dictionary(grouping: received, by: \.id)
            rows = received.filter { !$0.id.isEmpty && groups[$0.id]?.count == 1 }
            ownedApprovalIDs.formUnion(rows.compactMap { $0.pendingApproval(in: scope)?.approvalID })
            inboxIDs.formUnion(rows.filter {
                $0.pendingApproval(in: scope) != nil || $0.pendingPrompt(in: scope) != nil
            }.map(\.id))
            isCurrent = true
            return true
        } catch {
            guard !Task.isCancelled, stillCurrent(), self.scope == scope, latestRead == ticket else { return false }
            isCurrent = false
            return false
        }
    }

    func locate(_ id: String, in scope: PrivilegeDesktopScope) -> Bool {
        guard self.scope == scope, isCurrent, rows.contains(where: { $0.id == id }) else { return false }
        locatedTask = id
        locateTicket = UUID()
        notice = nil
        return true
    }

    func feedback(for approval: DesktopPrivilegeApproval) -> Feedback? {
        feedback[.approval(task: approval.taskID, plan: approval.planID, approval: approval.approvalID)]
    }

    func feedback(for prompt: DesktopPrivilegePrompt) -> Feedback? {
        feedback[.prompt(prompt.binding)]
    }

    func decide(_ approval: DesktopPrivilegeApproval, decision: ApprovalNotificationDecision,
                now: Date = .now, in scope: PrivilegeDesktopScope, adapter: any PrivilegeTaskAdapter,
                stillCurrent: @MainActor () -> Bool) async {
        let action = Action.approval(task: approval.taskID, plan: approval.planID, approval: approval.approvalID)
        guard stillCurrent(), isCurrent, self.scope == scope, approval.expiresAt > now,
              current(approval.taskID)?.pendingApproval(in: scope) == approval, feedback[action] == nil else { return }
        await perform(action, in: scope, adapter: adapter, stillCurrent: stillCurrent) {
            try await adapter.decide(approval, decision: decision, in: scope)
            return .approvalSubmitted
        }
    }

    func answer(_ value: String, save: Bool, confirmedReplacement: Bool, for prompt: DesktopPrivilegePrompt,
                now: Date = .now, in scope: PrivilegeDesktopScope, adapter: any PrivilegeTaskAdapter,
                stillCurrent: @MainActor () -> Bool) async {
        guard !value.isEmpty, stillCurrent(),
              let row = actionable(prompt, in: scope, now: now) else { return }
        let saveTarget = prompt.offeredSaveTarget(credentialState: row.savedCredential)
        guard !save || (saveTarget != nil && (row.savedCredential == .notConfigured || confirmedReplacement)) else { return }
        await perform(.prompt(prompt.binding), in: scope, adapter: adapter, stillCurrent: stillCurrent) {
            let answer = DesktopPrivilegeAnswer(value: value, saveTarget: save ? saveTarget : nil,
                                                allowReplacement: save && confirmedReplacement)
            return Feedback(receipt: try await adapter.answer(answer, for: prompt.binding, in: scope))
        }
    }

    func useSavedPassword(for prompt: DesktopPrivilegePrompt, now: Date = .now,
                          in scope: PrivilegeDesktopScope, adapter: any SavedPrivilegeTaskAdapter,
                          stillCurrent: @MainActor () -> Bool) async {
        guard stillCurrent(), actionable(prompt, in: scope, now: now)?.offerSavedPassword(for: prompt) != nil else { return }
        await perform(.prompt(prompt.binding), in: scope, adapter: adapter, stillCurrent: stillCurrent) {
            Feedback(receipt: try await adapter.useSavedPassword(for: prompt.binding, in: scope))
        }
    }

    func cancel(_ prompt: DesktopPrivilegePrompt, now: Date = .now, in scope: PrivilegeDesktopScope,
                adapter: any PrivilegeTaskAdapter, stillCurrent: @MainActor () -> Bool) async {
        guard stillCurrent(), actionable(prompt, in: scope, now: now) != nil else { return }
        await perform(.prompt(prompt.binding), in: scope, adapter: adapter, stillCurrent: stillCurrent) {
            try await adapter.cancel(prompt.binding, in: scope)
            return .cancelledRequested
        }
    }

    private func actionable(_ prompt: DesktopPrivilegePrompt, in scope: PrivilegeDesktopScope,
                            now: Date) -> PrivilegeDesktopTask? {
        guard isCurrent, self.scope == scope, let row = current(prompt.binding.taskID),
              row.pendingPrompt(in: scope) == prompt, row.deadline(for: prompt) > now,
              feedback(for: prompt) == nil else { return nil }
        return row
    }

    private func current(_ id: String) -> PrivilegeDesktopTask? {
        rows.first { $0.id == id }
    }

    private func perform(_ action: Action, in scope: PrivilegeDesktopScope, adapter: any PrivilegeTaskAdapter,
                         stillCurrent: @MainActor () -> Bool,
                         submit: @MainActor () async throws -> Feedback) async {
        feedback[action] = .sending
        let result: Feedback
        do { result = try await submit() }
        catch { result = .unknown }
        guard stillCurrent(), self.scope == scope else { return }
        feedback[action] = result
        // A dropped reply only triggers a read. This path never replays a write.
        _ = await refresh(in: scope, adapter: adapter, stillCurrent: stillCurrent)
    }
}
