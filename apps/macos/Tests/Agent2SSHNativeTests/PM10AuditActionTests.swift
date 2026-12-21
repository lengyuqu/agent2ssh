import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM10: audit actions — what may be replayed, onto which target, and with what
/// consent.
///
/// The acceptance findings were three:
/// * inserting from the audit page returned `pageHidden`, because the terminal
///   page is hidden while the audit page shows;
/// * prefilling a `local` record over an SSH draft kept the SSH target and
///   replaced the command;
/// * the workbench had no way to say "this host cannot be mapped".
@Suite @MainActor struct PM10AuditActionTests {
    private func entry(_ command: String, host: String = "poc", action: String? = "exec",
                       decision: String? = nil, outcome: String? = nil,
                       original: String? = nil, exit: Int? = 0) -> AuditEntry {
        var payload: [String: Any] = [
            "id": UUID().uuidString, "ts": APITime.string(.now), "host": host,
            "command": command, "duration_ms": 12, "risk_level": "low",
        ]
        payload["action"] = action
        payload["decision"] = decision
        payload["outcome"] = outcome
        payload["original_command"] = original
        payload["exit_code"] = exit
        return try! Daemon.decode(AuditEntry.self,
                                  from: try! JSONSerialization.data(withJSONObject: payload))
    }

    private func host(_ name: String) -> Agent2SSHNative.Host {
        Host(name: name, host: "127.0.0.1", user: "fixture", port: 22)
    }

    // MARK: - What counts as a replayable command

    /// An ordinary exec row is a command.
    @Test func anExecRowIsAReplayableCommand() {
        let replay = AuditReplay.of(entry("echo hi"))
        #expect(replay == .command("echo hi"))
        #expect(replay.isReplayable)
        #expect(!replay.needsPreview)
        #expect(replay.copyText == "echo hi")
    }

    /// A PTY write is delivery, not execution: it is described, never replayed.
    @Test func aTerminalWriteIsNotACommand() {
        let replay = AuditReplay.of(entry("terminal command echo hi", action: "terminal_send",
                                          outcome: "submitted", exit: nil))
        #expect(!replay.isReplayable)
        #expect(replay.refusal?.contains("终端输入") == true)
        // Copying is still allowed: the text is what the user sees.
        #expect(replay.copyText == nil, "非命令记录不提供复制命令动作")
    }

    /// An SFTP or forward row describes an operation.
    @Test func aControlOperationIsNotACommand() {
        for action in ["sftp_upload", "forward_add", "config_update"] {
            let replay = AuditReplay.of(entry("sftp upload a b", action: action))
            #expect(!replay.isReplayable, "\(action) 不是可重放命令")
        }
    }

    /// A refused request never ran. Its text is shown but not inserted.
    @Test func aRejectedRequestIsShownButNotReplayable() {
        let replay = AuditReplay.of(entry("rm -rf /tmp/x", decision: "rejected", exit: nil))
        #expect(!replay.isReplayable)
        #expect(replay.refusal?.contains("没有执行") == true)
    }

    /// A redacted command cannot be reconstructed, so it is not replayed. This is
    /// the "descriptive text is not the command" rule: what is visible is not
    /// what ran.
    @Test func aRedactedCommandIsNotReplayable() {
        let replay = AuditReplay.of(entry("curl -H 'Authorization: Bearer <REDACTED:bearer>' https://x"))
        guard case .unrecoverable = replay else {
            Issue.record("脱敏命令应为不可还原，实际 \(replay)")
            return
        }
        #expect(!replay.isReplayable)
        #expect(replay.refusal?.contains("脱敏") == true)
    }

    /// The token-pass marker family is recognised too.
    @Test func theTokenRedactionMarkerIsRecognised() {
        #expect(AuditReplay.redactionMarker(in: "mysql -p[REDACTED]") != nil)
        #expect(AuditReplay.redactionMarker(in: "echo hi") == nil)
    }

    /// A multi-line command keeps its breaks, demands a preview, and is never
    /// auto-submitted.
    @Test func aMultiLineCommandKeepsItsBreaksAndNeedsAPreview() {
        let replay = AuditReplay.of(entry("echo one\necho two"))
        guard case .multiLine(let text, let breaks) = replay else {
            Issue.record("多行命令应为 multiLine，实际 \(replay)")
            return
        }
        #expect(text == "echo one\necho two")
        #expect(breaks == 1)
        #expect(replay.needsPreview)
        #expect(replay.insertableText == text)
    }

    /// An empty command body is not something to insert.
    @Test func anEmptyCommandIsNotReplayable() {
        #expect(!AuditReplay.of(entry("   ")).isReplayable)
    }

    // MARK: - Target mapping

    /// `local` maps to the local target — the one case the acceptance probe saw
    /// go wrong, where it kept an SSH host instead.
    @Test func localMapsToTheLocalTarget() {
        let mapping = AuditTargetMapping.of(host: "local", hosts: [host("poc")])
        #expect(mapping == .local)
        #expect(mapping.target == .local)
        #expect(mapping.isUsable)
        #expect(mapping.refusal == nil)
    }

    /// An SSH host maps only when the list really contains it.
    @Test func aKnownHostMapsToItself() {
        let mapping = AuditTargetMapping.of(host: "poc", hosts: [host("poc"), host("db")])
        #expect(mapping == .target("poc"))
        #expect(mapping.target == .host("poc"))
    }

    /// A missing alias must not fall back to the first host or to `local`.
    @Test func aMissingAliasRequiresAReselection() {
        let mapping = AuditTargetMapping.of(host: "gone", hosts: [host("poc")])
        #expect(mapping == .missingHost("gone"))
        #expect(mapping.target == nil)
        #expect(mapping.refusal?.contains("gone") == true)
        #expect(mapping.refusal?.contains("未执行任何命令") == true)
    }

    /// A named local environment the catalog cannot confirm is refused rather
    /// than silently turned into plain `local` — a different shell, a different
    /// working directory, a different prelude.
    ///
    /// PM16 made a **confirmed** environment a real target. The refusal path is
    /// what must not change, and with no catalog loaded nothing is confirmed.
    @Test func anUnconfirmedNamedEnvironmentIsRefusedRatherThanFlattened() {
        let mapping = AuditTargetMapping.of(host: "local:vs", hosts: [host("poc")])
        guard case .unavailableEnvironment(let id, _) = mapping else {
            Issue.record("应当拒绝未确认的环境，实际 \(mapping)")
            return
        }
        #expect(id == "local:vs")
        #expect(mapping.target == nil)
        #expect(mapping.refusal?.contains("local:vs") == true)
    }

    /// A confirmed environment is a precise typed target, and its id is the one
    /// the daemon gave — never re-prefixed.
    @Test func aConfirmedNamedEnvironmentIsAPreciseTarget() {
        let catalog = LocalEnvironmentCatalog(rows: [
            LocalEnvironment(id: "local:vs", base: "vs", description: "Visual Studio",
                             envCount: 0, source: "builtin", valid: true),
        ])
        let mapping = AuditTargetMapping.of(host: "local:vs", hosts: [host("poc")],
                                           environments: catalog)
        #expect(mapping == .namedEnvironment("local:vs"))
        #expect(mapping.target == .namedEnvironment("local:vs"))
        #expect(mapping.target != .local, "命名环境绝不能塌成 local")
        #expect(mapping.target?.hostField == "local:vs")
    }

    /// `local` is case-sensitive, exactly as the daemon treats it: an alias
    /// spelled `Local` is a host.
    @Test func localIsCaseSensitive() {
        #expect(AuditTargetMapping.of(host: "Local", hosts: []) == .missingHost("Local"))
        #expect(AuditTargetMapping.of(host: "Local", hosts: [host("Local")]) == .target("Local"))
    }

    /// No host at all is not a target.
    @Test func anEmptyHostIsUnmappable() {
        #expect(AuditTargetMapping.of(host: "", hosts: []) == .noHost)
        #expect(AuditTargetMapping.of(host: "  ", hosts: []) == .noHost)
    }

    // MARK: - Draft protection

    private func model() -> ExecutionModel {
        ExecutionModel(service: Workspace(),
                       hosts: [host("poc"), host("db")], groups: [],
                       previewDebounce: .milliseconds(10))
    }

    /// The exact acceptance scenario: SSH host selected, a draft typed, then a
    /// `local` record opened. The draft must survive until the user agrees.
    @Test func aPrefillNeverSilentlyReplacesADraft() {
        let model = model()
        model.setSingleTarget(.host("poc"))
        model.setSingleCommand("echo saved-draft")
        let prefill = model.requestPrefill(target: .local, command: "echo from-audit")
        #expect(prefill.needsConfirmation, "覆盖草稿前必须确认")
        // Nothing changed yet.
        #expect(model.singleCommand == "echo saved-draft")
        #expect(model.singleTarget == .host("poc"))
        #expect(model.pendingPrefill != nil)
    }

    /// Cancelling leaves both the command and the target exactly as they were.
    @Test func cancellingAPrefillChangesNothing() {
        let model = model()
        model.setSingleTarget(.host("poc"))
        model.setSingleCommand("echo saved-draft")
        _ = model.requestPrefill(target: .local, command: "echo from-audit")
        model.cancelPrefill()
        #expect(model.pendingPrefill == nil)
        #expect(model.singleCommand == "echo saved-draft")
        #expect(model.singleTarget == .host("poc"))
    }

    /// Confirming applies both, so a local command never lands on the SSH host.
    @Test func confirmingAPrefillMovesBothTheCommandAndTheTarget() {
        let model = model()
        model.setSingleTarget(.host("poc"))
        model.setSingleCommand("echo saved-draft")
        let prefill = model.requestPrefill(target: .local, command: "echo from-audit")
        model.applyPrefill(prefill)
        #expect(model.singleCommand == "echo from-audit")
        #expect(model.singleTarget == .local, "本机命令不得留在 SSH 主机上")
    }

    /// An identical text is not a loss, so it does not need a confirmation.
    @Test func anIdenticalPrefillNeedsNoConfirmation() {
        let model = model()
        model.setSingleCommand("echo same")
        let prefill = model.requestPrefill(target: .host("poc"), command: "echo same")
        #expect(!prefill.needsConfirmation)
    }

    /// A prefill with no draft to protect applies without asking.
    @Test func aPrefillOntoAnEmptyDraftAppliesDirectly() {
        let model = model()
        let prefill = model.requestPrefill(target: .host("db"), command: "echo new")
        #expect(!prefill.needsConfirmation)
        model.applyPrefill(prefill)
        #expect(model.singleCommand == "echo new")
        #expect(model.singleTarget == .host("db"))
    }

    /// An unmappable target is not guessed: the refusal is surfaced and the
    /// target stays where the user had it.
    @Test func anUnmappableTargetKeepsTheUsersChoiceAndExplains() {
        let model = model()
        model.setSingleTarget(.host("poc"))
        let mapping = AuditTargetMapping.of(host: "gone", hosts: model.hosts)
        let prefill = model.requestPrefill(target: mapping.target, command: "echo hi",
                                           refusal: mapping.refusal)
        model.applyPrefill(prefill)
        #expect(model.singleTarget == .host("poc"), "无法映射时不得换成首台主机或本机")
        #expect(model.singleFormError?.contains("gone") == true)
    }

    /// The audit page's prefill goes through the same mapping, so a `local`
    /// record arrives as `local` and a missing alias arrives as a refusal.
    @Test func theAuditPrefillUsesTheSharedMapping() {
        let model = model()
        model.setSingleCommand("draft")
        model.launchPreselect(host: "local", command: "echo from-audit")
        #expect(model.pendingPrefill?.needsConfirmation == true)
        #expect(model.singleTarget == .host("poc") || model.singleTarget == .host("db"))
        model.cancelPrefill()
        #expect(model.singleCommand == "draft")
        model.launchPreselect(host: "gone", command: "echo x")
        model.applyPrefill(try! #require(model.pendingPrefill))
        #expect(model.singleFormError?.contains("gone") == true)
    }

    /// Prefilling never executes: no request is made until the user submits.
    @Test func prefillingNeverExecutes() async {
        // A workspace with no daemon: any attempt to execute would leave a run
        // behind, so "no run" is observable without a service double.
        let model = ExecutionModel(service: Workspace(), hosts: [host("poc")], groups: [],
                                   previewDebounce: .milliseconds(10))
        _ = model.requestPrefill(target: .host("poc"), command: "echo hi")
        try? await Task.sleep(for: .milliseconds(60))
        #expect(model.singleRun == nil, "预填不得执行命令")
    }

    // MARK: - The audit page does not deliver into a hidden page

    /// The visibility guard is what the audit page hit. It must stay: the fix is
    /// to switch pages and re-verify, not to remove the guard.
    @Test func aHiddenTerminalPageStillRefusesDelivery() {
        let workspace = Workspace()
        workspace.tabs.displayed = false
        let plan = SnippetPlan(snippet: Snippet(name: "审计命令", command: "echo hi",
                                                description: nil),
                               insertion: SnippetInsertion.prepare("echo hi")!,
                               entryPoint: .other, target: nil, host: nil, composing: false)
        let outcome = workspace.deliverSnippet(plan, pageDisplayed: workspace.tabs.displayed)
        #expect(outcome == .pageHidden || outcome == .noTerminal,
                "审计页隐藏终端时必须拒绝投递，实际 \(outcome)")
    }

    /// The audit view's own source still refuses to call any exec route: the
    /// three actions are copy, insert-through-the-snippet-path, and prefill.
    @Test func theAuditPageNeverCallsAnExecRoute() throws {
        let source = try String(contentsOf: Self.sourceURL("Views/AuditView.swift"),
                                encoding: .utf8)
        for route in ["/exec/compare", "/exec-multi", "\"/exec\"", "/local-exec"] {
            #expect(!source.contains(route), "审计页不得调用 \(route)")
        }
        #expect(source.contains("insertSnippet"), "插入必须走片段投递路径")
        #expect(!source.contains("pressReturn"), "插入不得自动回车")
        #expect(!source.contains("sendReturn"))
    }

    /// The audit page asks the window to leave for the terminal instead of
    /// un-hiding itself.
    @Test func theAuditPageAsksTheWindowToSwitchPages() throws {
        let source = try String(contentsOf: Self.sourceURL("Views/AuditView.swift"),
                                encoding: .utf8)
        #expect(source.contains("goToTerminal"), "审计页必须通过窗口切回终端")
        #expect(!source.contains("tabs.displayed = true"),
                "审计页不得自行把终端页标记为可见")
    }

    private static func sourceURL(_ relative: String) -> URL {
        // `#filePath` is .../apps/macos/Tests/Agent2SSHNativeTests/<file>.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/Agent2SSHNative")
            .appending(path: relative)
    }
}
