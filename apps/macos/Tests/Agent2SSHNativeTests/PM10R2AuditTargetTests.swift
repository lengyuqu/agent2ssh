import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM10-R2a: the audit page's "open in the execution window" action, through the
/// production chain.
///
/// The retest's finding was precise: the previous round's test called
/// `model.launchPreselect(host: "local", …)` directly and passed, while the real
/// `AuditView.openInExecution` went through `mapping.target?.hostName` — and
/// `SingleTarget.local` spells its `hostName` as nil. A definite "run this on this
/// machine" became "no target specified", so the workbench kept the SSH host.
///
/// These assertions therefore go through `AuditView` → `ExecutionCoordinator` →
/// `ExecutionModel`, and never hand a correct target to the model themselves.
@Suite @MainActor struct PM10R2AuditPrefillTests {
    private func host(_ name: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "fixture", port: 22)
    }

    private func entry(_ command: String, host: String) -> AuditEntry {
        let payload: [String: Any] = [
            "id": UUID().uuidString, "ts": APITime.string(.now), "host": host,
            "command": command, "duration_ms": 12, "risk_level": "low", "action": "exec",
        ]
        return try! Daemon.decode(AuditEntry.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    /// A workspace with a host list but no daemon: every prefill assertion is about
    /// the draft and the target, and a run would show up as `singleRun != nil`.
    private func workspace(hosts: [String] = ["poc", "db"]) -> Workspace {
        let workspace = Workspace()
        workspace.hosts = hosts.map(host)
        return workspace
    }

    /// The headline: `local` survives the whole chain as `local`.
    @Test func aLocalRecordPrefillsTheLocalTargetThroughTheRealAction() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo my-ssh-draft")
        let model = try #require(workspace.execution.model)
        // A fresh window applies a first prefill directly, so this is the draft.
        try #require(model.singleTarget == .host("poc"))
        try #require(model.singleCommand == "echo my-ssh-draft")

        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo local-history", host: "local"))

        let pending = try #require(model.pendingPrefill)
        #expect(pending.target == .local,
                "审计入口必须把 local 作为类型化目标传下去，实际 \(String(describing: pending.target))")
        // Nothing has moved yet.
        #expect(model.singleTarget == .host("poc"))
        #expect(model.singleCommand == "echo my-ssh-draft")

        model.applyPrefill(pending)
        #expect(model.singleTarget == .local, "确认后目标必须是本机")
        #expect(model.singleCommand == "echo local-history")
        #expect(model.singleRun == nil, "预填不得执行")
    }

    /// Cancelling leaves both halves exactly as they were.
    @Test func cancellingKeepsTheSSHTargetAndTheDraft() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo my-ssh-draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo local-history", host: "local"))
        try #require(model.pendingPrefill != nil)
        model.cancelPrefill()
        #expect(model.singleTarget == .host("poc"))
        #expect(model.singleCommand == "echo my-ssh-draft")
        #expect(model.pendingPrefill == nil)
    }

    /// local → SSH moves the other way, through the same action.
    @Test func aSSHRecordMovesALocalDraftToThatHost() throws {
        let workspace = workspace()
        workspace.execution.launch(target: .local, command: "echo local-draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo remote-history", host: "db"))
        let pending = try #require(model.pendingPrefill)
        #expect(pending.target == .host("db"))
        model.applyPrefill(pending)
        #expect(model.singleTarget == .host("db"))
        #expect(model.singleCommand == "echo remote-history")
    }

    /// SSH A → SSH B is a target change, so it asks — even though both are hosts.
    @Test func aDifferentSSHHostIsAlsoConfirmed() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo on-poc")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo on-db", host: "db"))
        let pending = try #require(model.pendingPrefill)
        #expect(pending.needsConfirmation, "换主机同样需要确认")
        #expect(model.singleTarget == .host("poc"))
        model.applyPrefill(pending)
        #expect(model.singleTarget == .host("db"))
    }

    /// An identical command on a different target still asks: the risk is the
    /// target moving, not the text changing.
    @Test func theSameCommandOnAnotherTargetStillConfirms() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo same")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo same", host: "local"))
        let pending = try #require(model.pendingPrefill)
        #expect(pending.needsConfirmation,
                "命令相同但目标从 SSH 变成本机，不能静默生效")
    }

    /// A deleted alias must not leave the command on the previous host, the first
    /// host, or `local`.
    @Test func aMissingAliasRefusesInsteadOfGuessing() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo my-ssh-draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo gone", host: "deleted-host"))
        let pending = try #require(model.pendingPrefill)
        #expect(pending.target == nil)
        #expect(pending.unmapped == .missingHost("deleted-host"),
                "不可映射的原因必须保留类型，实际 \(String(describing: pending.unmapped))")
        model.applyPrefill(pending)
        #expect(model.singleTarget == .host("poc"), "不得回退到首台主机或本机")
        #expect(model.singleCommand == "echo my-ssh-draft", "不得把命令写到错误目标上")
        #expect(model.singleFormError?.contains("deleted-host") == true)
    }

    /// A named local environment the catalog does not confirm is refused rather
    /// than flattened into plain `local`.
    ///
    /// PM16 changed the answer for a **confirmed** environment (it is now a real
    /// target); what must not change is the fallback. With no environment list
    /// loaded — this workspace has no daemon — `local:vs` cannot be verified, so
    /// the record is refused and the SSH draft stays untouched. Running it as
    /// `local` would use a different shell and a different working directory.
    @Test func anUnconfirmedNamedEnvironmentIsRefusedNotFlattened() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo in-vs", host: "local:vs"))
        let pending = try #require(model.pendingPrefill)
        guard case .unavailableEnvironment(let id, _) = pending.unmapped else {
            Issue.record("应当拒绝未确认的环境，实际 \(String(describing: pending.unmapped))")
            return
        }
        #expect(id == "local:vs")
        model.applyPrefill(pending)
        #expect(model.singleTarget == .host("poc"), "不得回退到本机或首台主机")
        #expect(model.singleFormError?.contains("local:vs") == true)
    }

    /// A record with no host cannot be aimed anywhere.
    @Test func aRecordWithoutAHostIsRefused() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo nowhere", host: ""))
        let pending = try #require(model.pendingPrefill)
        #expect(pending.unmapped == .noHost)
        model.applyPrefill(pending)
        #expect(model.singleTarget == .host("poc"))
    }

    /// Re-opening an existing window takes the same path, not a second one.
    @Test func anAlreadyOpenWindowUsesTheSameMapping() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo first")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo local-history", host: "local"))
        model.applyPrefill(try #require(model.pendingPrefill))
        #expect(model.singleTarget == .local)
        // A second record, same window: the target is re-mapped from the record.
        view.openInExecution(entry("echo back-on-poc", host: "poc"))
        model.applyPrefill(try #require(model.pendingPrefill))
        #expect(model.singleTarget == .host("poc"))
        #expect(model.singleCommand == "echo back-on-poc")
    }

    /// A record that is not a command cannot be prefilled at all.
    @Test func aNonCommandRecordIsNotPrefilled() throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        let ptyRow = try! Daemon.decode(AuditEntry.self,
            from: try! JSONSerialization.data(withJSONObject: [
                "id": UUID().uuidString, "ts": APITime.string(.now), "host": "local",
                "command": "terminal command echo hi", "duration_ms": 0,
                "risk_level": "low", "action": "terminal_send", "outcome": "submitted",
            ]))
        view.openInExecution(ptyRow)
        #expect(model.pendingPrefill == nil, "PTY 记录不得预填")
        #expect(model.singleTarget == .host("poc"))
    }

    /// The whole flow issues no execution request.
    @Test func prefillingNeverExecutesAnything() async throws {
        let workspace = workspace()
        workspace.execution.launch(host: "poc", command: "echo draft")
        let model = try #require(workspace.execution.model)
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry("echo local-history", host: "local"))
        model.applyPrefill(try #require(model.pendingPrefill))
        try await Task.sleep(for: .milliseconds(120))
        #expect(model.singleRun == nil, "预填不得产生执行请求")
        #expect(model.batchRun == nil)
    }

    /// The confirmation body names the target, so "which machine" is answerable
    /// before the user agrees.
    @Test func theConfirmationNamesTheRealTarget() {
        let prefill = ExecutionModel.Prefill(target: .local, command: "echo x",
                                            unmapped: nil, refusal: nil,
                                            replacesDraft: true)
        let text = MainWindow.prefillMessage(prefill, current: .host("poc"))
        #expect(text.contains("本机"))
        #expect(text.contains("echo x"))
        #expect(text.contains("poc"), "确认框必须说明当前目标是什么")
    }

    /// An unmappable prefill says nothing will be applied.
    @Test func theConfirmationExplainsAnUnmappedTarget() {
        let prefill = ExecutionModel.Prefill(
            target: nil, command: "echo x", unmapped: .missingHost("gone"),
            refusal: "审计记录的主机「gone」不在当前主机列表中。", replacesDraft: false)
        let text = MainWindow.prefillMessage(prefill, current: .host("poc"))
        #expect(text.contains("gone"))
        #expect(text.contains("保持不变"))
    }
}

/// PM10-R2b: the audit insertion keeps the pane the user confirmed.
///
/// The retest's finding: the old `deliver` waited 80 ms and then called
/// `Workspace.insertSnippet`, which builds its plan from `tabs.current`. Selecting
/// another pane in those 80 ms re-bound the already-confirmed insertion.
@Suite @MainActor struct PM10R2InsertionPlanTests {
    private func host(_ name: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "fixture", port: 22)
    }

    private func pane(_ workspace: Workspace, host name: String = "poc") -> TerminalSession {
        let session = workspace.tabs.insert(host(name))
        return session
    }

    /// The plan freezes the pane, and the delivery is judged against it — never
    /// against whichever pane happens to be active.
    @Test func thePlanFreezesItsPaneAndHost() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        #expect(plan.paneId == a.id)
        #expect(plan.host == "poc")
        #expect(plan.command == "echo hi")
        #expect(plan.generation == workspace.auditInsertionGeneration)
    }

    /// A second confirmation supersedes the first: the older plan is refused
    /// rather than delivered after the newer one.
    @Test func aNewerConfirmationSupersedesTheOlderPlan() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let first = workspace.beginAuditInsertion(pane: a, command: "echo one", entryId: "e1")
        _ = workspace.beginAuditInsertion(pane: a, command: "echo two", entryId: "e2")
        let invalidity = workspace.auditInsertionInvalidity(first,
                                                           generation: first.generation)
        #expect(invalidity == .superseded, "旧确认不得覆盖新状态")
    }

    /// A closed pane is refused, and nothing is re-bound to another pane.
    @Test func aClosedPaneIsRefused() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        workspace.tabs.remove(a)
        let invalidity = workspace.auditInsertionInvalidity(plan,
                                                           generation: plan.generation)
        #expect(invalidity == .paneGone)
        // The delivery reports it and sends nothing.
        let outcome = workspace.deliverAuditInsertion(plan)
        #expect(outcome != .inserted)
    }

    /// A pane that reconnected under the same host is a different shell, so the
    /// frozen `terminal_id` no longer matches and the plan is refused.
    @Test func aReconnectedPaneIsNotTheConfirmedOne() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let started = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        // The same plan, but the shell it was confirmed against is gone: a
        // reconnect keeps the pane object and changes the daemon's terminal id.
        let reconnected = AuditInsertionPlan(
            paneId: started.paneId, terminalId: "a-different-session", host: started.host,
            revision: started.revision, command: started.command, entryId: started.entryId,
            paneTitle: started.paneTitle, generation: started.generation)
        #expect(workspace.auditInsertionInvalidity(reconnected,
                                                   generation: reconnected.generation)
                == .terminalReplaced)
    }

    /// A host change on the same pane object is refused.
    @Test func aPaneThatChangedHostIsRefused() {
        let workspace = Workspace()
        workspace.hosts = [host("poc"), host("db")]
        let a = pane(workspace)
        let started = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        // The plan was confirmed against `db`; the live pane is `poc`.
        let mismatched = AuditInsertionPlan(
            paneId: started.paneId, terminalId: started.terminalId, host: "db",
            revision: started.revision, command: started.command, entryId: started.entryId,
            paneTitle: started.paneTitle, generation: started.generation)
        let invalidity = workspace.auditInsertionInvalidity(mismatched,
                                                            generation: mismatched.generation)
        #expect(invalidity == .hostChanged("poc"))
    }

    /// A daemon instance change invalidates the frozen plan.
    @Test func anInstanceChangeInvalidatesThePlan() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let started = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        // A plan from another daemon instance: the frozen revision is set, the
        // workspace's own is not (no daemon here), so they cannot agree.
        let stale = AuditInsertionPlan(
            paneId: started.paneId, terminalId: started.terminalId, host: started.host,
            revision: UUID(), command: started.command, entryId: started.entryId,
            paneTitle: started.paneTitle, generation: started.generation)
        #expect(workspace.auditInsertionInvalidity(stale, generation: stale.generation)
                == .instanceChanged)
    }

    /// A hidden terminal page is refused — the guard the audit page originally hit
    /// stays in place; the fix is switching pages, not removing the check.
    @Test func aHiddenPageIsRefused() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        workspace.tabs.displayed = false
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        #expect(workspace.auditInsertionInvalidity(plan, generation: plan.generation)
                == .pageHidden)
    }

    /// The frozen pane is judged, not the active one: selecting another pane does
    /// not make the plan valid or invalid, it only means the active pane is not
    /// the target.
    @Test func theActivePaneIsIrrelevantToTheFrozenPlan() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let b = pane(workspace)
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        workspace.selectTerminal(b)
        // Whatever else is wrong with this fixture, it is never "valid because B is
        // active" and the plan still names A.
        #expect(plan.paneId == a.id)
        #expect(workspace.tabs.current?.id == b.id)
        #expect(plan.paneId != b.id, "确认的窗格不随活动窗格变化")
    }

    /// A multi-line command parks for the snippet preview, and the parked plan
    /// carries the frozen pane — so the dialog cannot deliver elsewhere.
    /// A multi-line command parks for the snippet preview, and the parked plan
    /// carries the frozen pane — so the dialog cannot deliver elsewhere. Checked
    /// on the plan itself, because a fixture pane is not attached and the delivery
    /// guard refuses it first (correctly).
    @Test func aMultiLineCommandParksWithTheFrozenPane() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo one\necho two",
                                                 entryId: "e1")
        #expect(plan.needsPreview)
        #expect(plan.lineBreaks == 1)
        #expect(plan.insertion?.text == "echo one\necho two",
                "多行文本按原样保留，换行不被吞掉")
        // A pane that is not attached is refused before any preview is parked —
        // the guard is not bypassed to make the multi-line path reachable.
        let outcome = workspace.deliverAuditInsertion(plan)
        #expect(outcome != .inserted, "未连接的窗格不得插入")
        #expect(workspace.pendingSnippet == nil, "未连接时不应停在待确认")
    }

    /// A single-line command carries no terminator, so nothing runs until the user
    /// presses Return.
    @Test func aSingleLinePlanNeverCarriesATerminator() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        let plan = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        let insertion = plan.insertion
        #expect(insertion?.text == "echo hi")
        #expect(insertion?.text.hasSuffix("\n") == false)
        #expect(insertion?.needsPreview == false)
    }

    /// Cancelling a plan sends nothing and clears it.
    @Test func cancellingClearsThePendingPlan() {
        let workspace = Workspace()
        workspace.hosts = [host("poc")]
        let a = pane(workspace)
        _ = workspace.beginAuditInsertion(pane: a, command: "echo hi", entryId: "e1")
        #expect(workspace.pendingAuditInsertion != nil)
        workspace.cancelAuditInsertion()
        #expect(workspace.pendingAuditInsertion == nil)
    }
}
