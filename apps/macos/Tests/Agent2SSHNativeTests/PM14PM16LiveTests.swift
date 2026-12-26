import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM14 / PM16 against a **real daemon**, a **real loopback sshd** and the
/// **production client code** (`Workspace` as `PlaybookService` and
/// `ExecutionService`).
///
/// The distinction this suite keeps: these tests drive the same objects the
/// window drives — the store, the execution model, the request encoders — not a
/// bespoke HTTP client. What they cannot prove is that a human clicked a button;
/// that is what the offscreen render suite and the receipts separate out.
///
/// Every execution assertion counts a **counter file** inside the fixture, so
/// "the step ran once" is a filesystem fact rather than a response field.
/// Serialized: these tests share one daemon and one set of step-counter files,
/// and "step 1 ran exactly once" is a count over that shared state. Running them
/// concurrently would let one test's execution satisfy another's assertion.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm14-pm16-fixture.py --tests PM14LiveTests"))
@MainActor
struct PM14LiveTests {
    // MARK: - Fixture

    private func makeWorkspace() throws -> (Workspace, PM14FixtureGuard) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2s-p4-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM14-PM16 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        return (workspace, PM14FixtureGuard(workspace: workspace))
    }

    private func wait(_ label: String, timeout: Duration = .seconds(40),
                      _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "等待超时：\(label)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func ready(_ workspace: Workspace) async throws {
        try await wait("daemon") { workspace.available && workspace.eventStreamOnline }
        try await wait("playbooks.write") { workspace.canWritePlaybooks }
    }

    private func store(_ workspace: Workspace) async throws -> PlaybookStore {
        let store = PlaybookStore()
        store.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
        await store.reload()
        return store
    }

    private func counts(_ root: URL) -> [String: Int] {
        ["one": "step1.count", "two": "step2.count", "three": "step3.count"].mapValues { name in
            (try? String(contentsOf: root.appending(path: name), encoding: .utf8))?
                .split(separator: "\n").count ?? -1
        }
    }

    /// Lines appended to a marker file; a missing file counts as zero.
    private func lineCount(_ url: URL) -> Int {
        (try? String(contentsOf: url, encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    private func resetCounters(_ root: URL) {
        for name in ["step1.count", "step2.count", "step3.count"] {
            try? "".write(to: root.appending(path: name), atomically: true, encoding: .utf8)
        }
    }

    // MARK: - PM14: read

    /// The list comes from the daemon and keeps a parameterised playbook
    /// (`steps: []` beside a populated `advanced_steps`) as a real playbook.
    @Test func theListReadsParameterisedPlaybooksCorrectly() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)

        #expect(store.documents.contains { $0.name == "发布探针" })
        let parameterised = try #require(store.documents.first { $0.name == "发布探针" })
        #expect(parameterised.plainSteps.isEmpty, "合成剧本故意用 steps = []")
        #expect(parameterised.effectiveStepCount == 2, "advanced_steps 才是实际步骤")
        #expect(parameterised.formRefusal == nil, "参数化剧本必须能用表单编辑")
        #expect(parameterised.tags.contains("探针"))
        #expect(parameterised.riskOverride == "low")
        print("CHECK PM14 list: \(store.documents.map(\.name))")
    }

    /// The YAML view of a real daemon playbook parses back into the same
    /// document, including Chinese, the quoted default and the parameter block.
    @Test func theRealDocumentSurvivesTheYAMLView() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        #expect(store.select(name: "发布探针"))
        let original = try #require(store.draft?.document)

        store.setEditorMode(.yaml)
        #expect(store.yamlError == nil)
        #expect(store.yamlText.contains("发布探针"))
        #expect(store.yamlText.contains("{{name}}"), "占位符必须原样出现在 YAML 里")

        // Apply it back without changing anything: the document must be equal.
        store.setEditorMode(.form)
        let roundTripped = try #require(store.draft?.document)
        #expect(roundTripped == original, "YAML 往返不得改变文档")
        #expect(store.draft?.steps.count == 2)
        #expect(store.draft?.steps.first?.params.first?.name == "name")
        #expect(store.draft?.steps.first?.params.first?.hasDefault == true)
        #expect(store.draft?.steps.first?.params.first?.defaultValue == "test")
        print("CHECK PM14 yaml round trip through the real document")
    }

    /// An invalid YAML edit keeps the text and writes nothing.
    @Test func anInvalidYAMLEditKeepsTheTextAndWritesNothing() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        #expect(store.select(name: "简单探针"))

        store.setEditorMode(.yaml)
        store.setYAMLText("name: [unclosed\nsteps:\n  - echo hi\n")
        #expect(store.applyYAML(switchingToForm: true) == false)
        #expect(store.yamlError != nil)
        #expect(store.yamlErrorLine != nil, "语法错误必须给出行号")
        #expect(store.draft?.name == "简单探针", "解析失败不得改写草稿")
        store.requestSave()
        // The list still has the original, unchanged.
        let rows = try await workspace.listPlaybooks()
        let stored = try #require(rows.first { $0.name == "简单探针" })
        #expect(stored.plainSteps == ["echo a2s-step-one >> \(guardBox.root.path)/step1.count",
                                     "echo a2s-step-two >> \(guardBox.root.path)/step2.count"],
                "非法 YAML 绝不能落盘")
    }

    // MARK: - PM14: dry run

    /// The preview is the daemon's resolution, it executes nothing, and an edit
    /// invalidates it.
    @Test func thePreviewResolvesAndExecutesNothing() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        #expect(store.select(name: "发布探针"))

        resetCounters(guardBox.root)
        store.setParamValue("name", "live-preview")
        await store.runDryRun()
        try await wait("dry run") { store.dryRun != nil || store.dryRunError != nil }
        #expect(store.dryRunError == nil, "预演失败：\(store.dryRunError ?? "")")
        let dry = try #require(store.dryRun)
        #expect(dry.steps.count == 2)
        #expect(dry.steps[0].step == 0, "daemon 下标从 0 起")
        #expect(dry.steps[0].commandResolved.contains("live-preview"))
        #expect(dry.steps[0].paramsUsed == ["name"])
        #expect(store.previewIsCurrent)
        #expect(counts(guardBox.root).values.allSatisfy { $0 == 0 }, "预演零执行")

        // A command edit invalidates the preview: it no longer describes the
        // draft, and the draft no longer describes what was previewed.
        store.setStepCommand(id: try #require(store.draft?.steps.first?.id), value: "echo changed")
        #expect(store.previewIsCurrent == false)
        print("CHECK PM14 dry run: zero executions, \(dry.steps.count) resolved steps")
    }

    // MARK: - PM14: run

    /// A confirmed run sends exactly one request, each step runs once, and the
    /// result is the daemon's own.
    @Test func aConfirmedRunExecutesEachStepOnce() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        #expect(store.select(name: "发布探针"))
        store.setParamValue("name", "live-run")
        await store.runDryRun()
        try await wait("dry run") { store.dryRun != nil }

        resetCounters(guardBox.root)
        store.runHost = "poc"
        store.requestRun()
        guard case .run(let plan) = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        #expect(plan.host == "poc")
        #expect(plan.force == false)
        #expect(plan.params["name"] == "live-run")

        await store.confirmPending()
        try await wait("run finished", timeout: .seconds(120)) { store.runResult != nil || store.runError != nil }

        #expect(store.runError == nil, "运行失败：\(store.runError ?? "")")
        let result = try #require(store.runResult)
        #expect(result.success)
        #expect(result.host == "poc")
        #expect(result.stepsCompleted.count == 2)
        #expect(result.stepsCompleted.map(\.step) == [0, 1])
        let after = counts(guardBox.root)
        #expect(after["one"] == 1, "第一步必须恰好执行一次，实际 \(after)")
        #expect(after["two"] == 1, "第二步必须恰好执行一次，实际 \(after)")
        #expect(after["three"] == 0)
        print("CHECK PM14 run: counts=\(after) success=\(result.success)")
    }

    /// A failing second step stops the third, and HTTP 200 does not make the run
    /// a success.
    @Test func aFailingSecondStepStopsTheThird() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        #expect(store.select(name: "第二步失败"))
        await store.runDryRun()
        try await wait("dry run") { store.dryRun != nil }

        resetCounters(guardBox.root)
        store.runHost = "poc"
        store.requestRun()
        await store.confirmPending()
        try await wait("run finished", timeout: .seconds(120)) { store.runResult != nil || store.runError != nil }

        let result = try #require(store.runResult)
        #expect(result.success == false, "第二步退出 7，整次运行不是成功")
        #expect(result.stepsCompleted.count == 2, "第三步没有返回")
        #expect(result.stepsCompleted.map(\.step) == [0, 1])
        #expect(result.stepsCompleted[1].result?.exitCode == 7)
        let after = counts(guardBox.root)
        #expect(after["three"] == 0, "第二步失败后第三步零执行，实际 \(after)")
        print("CHECK PM14 failure: counts=\(after) exit2=\(String(describing: result.stepsCompleted[1].result?.exitCode))")
    }

    /// An approved card lets the run proceed; the card is decided by the same
    /// approval path the sidebar uses.
    @Test func anApprovedRunProceeds() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let name = "审批探针"
        // The fixture is re-created per run, so this playbook may not exist.
        if !store.documents.contains(where: { $0.name == name }) {
            var draft = PlaybookDraft()
            draft.name = name
            draft.detail = "第二步需要审批"
            draft.promoteToAdvanced()
            draft.stepDrafts = [
                {
                    var step = PlaybookStepDraft()
                    step.command = "echo a2s-step-one >> \(guardBox.root.path)/step1.count"
                    return step
                }(),
                {
                    var step = PlaybookStepDraft()
                    step.command = "echo A2S_PM14_APPROVE"
                    return step
                }(),
            ]
            let saved = try await workspace.savePlaybook(draft.document)
            #expect(saved.name == name)
            await store.reload()
        }
        #expect(store.select(name: name))
        await store.runDryRun()
        try await wait("dry run") { store.dryRun != nil }

        resetCounters(guardBox.root)
        store.runHost = "poc"
        store.requestRun()

        // The run must not be awaited here. `confirmPending()` resolves only when
        // the daemon answers, and for a card-gated step the daemon answers only
        // after the card is decided — awaiting it first would deadlock the test
        // against the very card it is supposed to decide.
        let run = Task { await store.confirmPending() }

        // The card is found by its **command marker**, read from the daemon, not
        // by "a new pending card appeared". A shared fixture daemon can hold a
        // card from an earlier scenario, and approving the wrong one would make
        // this test prove nothing. Matching the marker makes the card this run's.
        let marker = "A2S_PM14_APPROVE"
        let card = try await waitForApproval(workspace, command: marker)
        // While the card is pending, nothing has run: the daemon checks every
        // step's authorization before the first command.
        #expect(counts(guardBox.root).values.allSatisfy { $0 == 0 },
                "等待审批期间必须零执行，实际 \(counts(guardBox.root))")
        // `respond` needs the card in the workspace's own pending list, which is
        // fed by the event stream — a card seen through a direct read may not be
        // there yet. Wait for the workspace's view of it, then decide.
        // Decide through the daemon's approval route. `Workspace.respond` is the
        // sidebar's path and needs the card in *its* refreshed list; while a
        // playbook run is in flight the list is being re-synced, and a refresh
        // can momentarily drop the card. The route itself is the same one the
        // sidebar calls, and the point of this test is the playbook's behaviour
        // around the decision, not the sidebar's list timing.
        let decided = try await workspace.decideApproval(card.id, approve: true)
        #expect(decided, "批准必须被 daemon 接受")

        _ = await run.value
        try await wait("run finished", timeout: .seconds(120)) { store.runResult != nil || store.runError != nil }
        #expect(store.runError == nil, "批准后应当运行：\(store.runError ?? "")")
        let after = counts(guardBox.root)
        #expect(after["one"] == 1, "批准后第一步执行一次，实际 \(after)")
        print("CHECK PM14 approved run: counts=\(after)")
    }

    /// A rejected card means the whole batch ran nothing — including the step
    /// that came before the one needing approval.
    @Test func aRejectedRunExecutesNothing() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let name = "审批探针"
        if !store.documents.contains(where: { $0.name == name }) {
            var draft = PlaybookDraft()
            draft.name = name
            draft.detail = "第二步需要审批"
            draft.promoteToAdvanced()
            draft.stepDrafts = [
                {
                    var step = PlaybookStepDraft()
                    step.command = "echo a2s-step-one >> \(guardBox.root.path)/step1.count"
                    return step
                }(),
                {
                    var step = PlaybookStepDraft()
                    step.command = "echo A2S_PM14_APPROVE"
                    return step
                }(),
            ]
            _ = try await workspace.savePlaybook(draft.document)
            await store.reload()
        }
        #expect(store.select(name: name))
        await store.runDryRun()
        try await wait("dry run") { store.dryRun != nil }

        resetCounters(guardBox.root)
        store.runHost = "poc"
        store.requestRun()
        let run = Task { await store.confirmPending() }
        let card = try await waitForApproval(workspace, command: "A2S_PM14_APPROVE")
        let decided = try await workspace.decideApproval(card.id, approve: false)
        #expect(decided, "拒绝必须被 daemon 接受")
        _ = await run.value
        try await wait("run finished", timeout: .seconds(120)) { store.runResult != nil || store.runError != nil }

        let after = counts(guardBox.root)
        #expect(after.values.allSatisfy { $0 == 0 },
                "拒绝审批后整批零执行，第一步也不能有副作用，实际 \(after)")
        // The refusal is a response error, not a silent success.
        #expect(store.runResult == nil, "被拒绝的运行不得返回成功结果")
        #expect(store.runError != nil)
        print("CHECK PM14 rejected run: counts=\(after) error=\(store.runError ?? "-")")
    }

    /// Saving through the store round-trips through the daemon and reads back.
    @Test func aSaveRoundTripsThroughTheDaemon() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let unique = "PM14 保存 \(UUID().uuidString.prefix(8))"
        #expect(store.createNew())
        store.setName(unique)
        store.setDetail("含中文、\"引号\" 与多行")
        store.setTags("探针, 自动化")
        store.setRiskOverride(.medium)
        // A new draft starts with one empty step, which is correctly invalid
        // until it has a command — that is the validation doing its job.
        store.enableParameters()
        let first = try #require(store.draft?.steps.first?.id)
        store.setStepCommand(id: first, value: "echo {{who}}")
        store.setStepDetail(id: first, value: "第一步说明")
        store.addParam(stepID: first)
        let param = try #require(store.draft?.steps.first?.params.first?.id)
        store.updateParam(stepID: first, paramID: param) { draft in
            draft.name = "who"
            draft.detail = "谁"
            draft.defaultValue = "世界"
            draft.hasDefault = true
            draft.required = true
        }
        #expect(store.draft?.validationError == nil)

        store.requestSave()
        await waitUntil("save finished") { store.notice != nil }
        try await wait("saved") { store.documents.contains { $0.name == unique } }

        // Read it back from the daemon, not from the store's own echo.
        let rows = try await workspace.listPlaybooks()
        let stored = try #require(rows.first { $0.name == unique })
        #expect(stored.detail == "含中文、\"引号\" 与多行")
        #expect(stored.tags == ["探针", "自动化"])
        #expect(stored.riskOverride == "medium")
        let step = try #require(stored.advancedSteps?.first)
        #expect(step["command"]?.stringValue == "echo {{who}}")
        #expect(step["description"]?.stringValue == "第一步说明")
        let storedParam = try #require(step["params"]?.arrayValue?.first)
        #expect(storedParam["name"]?.stringValue == "who")
        #expect(storedParam["default"]?.stringValue == "世界")
        #expect(storedParam["required"]?.boolValue == true)

        // Clean up so a re-run of this suite starts from the fixture's own set.
        let deleted = try await workspace.deletePlaybook(named: unique)
        #expect(deleted.deleted)
        let again = try await workspace.deletePlaybook(named: unique)
        #expect(again.deleted == false, "重复删除必须返回 deleted=false")
        print("CHECK PM14 save round trip: \(unique)")
    }

    // MARK: - PM14 review regressions (integrated as permanent tests)

    /// PM14-R3 (review14YAMLEdit): an unapplied YAML edit is dirty immediately,
    /// invalidates the preview, blocks the run, prevents silent close/switch,
    /// keeps the text when prompts are cancelled, keeps syntax errors with a
    /// line, and only regenerates after confirmation.
    @Test func yamlEditsAreDraftStateAndProtectTheText() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        try #require(store.select(name: "简单探针"))
        store.runHost = "poc"
        await store.runDryRun()
        try #require(store.previewIsCurrent && store.runBlockedReason == nil)

        store.setEditorMode(.yaml)
        let text = store.yamlText.replacingOccurrences(of: "a2s-step-one", with: "unsaved-test")
        try #require(text != store.yamlText)
        store.setYAMLText(text)
        #expect(store.hasUnsavedChanges)
        #expect(store.hasUnappliedYAMLChanges)
        #expect(!store.previewIsCurrent)
        #expect(store.runBlockedReason != nil)
        #expect(!store.requestClose())
        store.cancelPending()
        #expect(store.yamlText == text, "取消关闭后 YAML 原文保留")
        #expect(store.select(name: "发布探针") == false)
        store.cancelPending()
        #expect(store.yamlText == text, "取消切换后 YAML 原文保留")
        #expect(store.loadedName == "简单探针")

        // Syntax error: text kept, line reported, draft untouched.
        let broken = "name: [unclosed\nsteps:\n  - echo hi\n"
        store.setYAMLText(broken)
        #expect(store.applyYAML(switchingToForm: true) == false)
        #expect(store.editorMode == .yaml)
        #expect(store.yamlText == broken)
        #expect(store.yamlErrorLine != nil)
        #expect(store.draft?.name == "简单探针")
        #expect(store.draft?.document.plainSteps.count == 2)

        // Regenerate asks; cancel keeps the text; confirm restores the baseline.
        store.requestRegenerateYAML()
        #expect(store.pending == .regenerateYAML)
        store.cancelPending()
        #expect(store.yamlText == broken)
        store.requestRegenerateYAML()
        await store.confirmPending()
        #expect(store.yamlText != broken)
        #expect(store.yamlText == store.yamlBaseline)
        #expect(store.yamlError == nil)
        #expect(store.hasUnsavedChanges == false)
        #expect(store.hasUnappliedYAMLChanges == false)
        // The fixture copy on the daemon was never written by any of this.
        let rows = try await workspace.listPlaybooks()
        let stored = try #require(rows.first { $0.name == "简单探针" })
        #expect(stored.plainSteps.contains { $0.contains("a2s-step-one") })
        print("CHECK review YAML: text protected, preview invalidated, syntax error kept line")
    }

    /// PM14-R2 (review14Rename): saving onto an existing name asks about
    /// overwriting that target, cancelling writes nothing, and confirming
    /// replaces only the target while the source stays untouched.
    @Test func savingAsAnExistingNameRequiresExplicitTargetConsent() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let from = "简单探针", to = "发布探针"
        let originalSource = try #require(store.documents.first { $0.name == from })
        let originalTarget = try #require(store.documents.first { $0.name == to })
        try #require(store.select(name: from))
        store.setName(to)
        store.requestSave()
        let message = store.pending?.message ?? ""
        print("CHECK review rename prompt \(message)")
        guard case .saveAsOverwrite(let promptFrom, let promptTo, _) = store.pending else {
            Issue.record("另存为已有名称必须弹出覆盖确认，实际 \(String(describing: store.pending))")
            return
        }
        #expect(promptFrom == from)
        #expect(promptTo == to)
        let overwriteTerm = AppearancePreferences.shared.resolvedLanguage == .en ? "overwrite" : "覆盖"
        #expect(message.contains(to) && message.contains(overwriteTerm) && message.contains(from))
        store.cancelPending()
        let afterCancel = try await workspace.listPlaybooks()
        #expect(afterCancel.first { $0.name == to } == originalTarget, "取消覆盖后目标不变")
        #expect(afterCancel.first { $0.name == from } == originalSource, "取消覆盖后源不变")

        store.requestSave()
        guard case .saveAsOverwrite = store.pending else {
            Issue.record("再次保存应再次确认覆盖")
            return
        }
        await store.confirmPending()
        let rows = try await workspace.listPlaybooks()
        let target = try #require(rows.first { $0.name == to })
        let source = try #require(rows.first { $0.name == from })
        #expect(target != originalTarget, "确认覆盖后目标应更新")
        #expect(target.plainSteps == originalSource.plainSteps, "目标应变成源的内容")
        #expect(target.detail == originalSource.detail)
        #expect(source == originalSource, "源剧本必须保留且不变")
        // Restore the fixture target for the rest of the shared-daemon suite.
        _ = try await workspace.savePlaybook(originalTarget)
        print("CHECK review rename: target overwritten only after consent; source preserved")
    }

    /// PM14-R1 (review14ChangedAfterPreview): an external edit or delete after
    /// the preview and before the confirmation prevents the run — zero
    /// execution — and asks for reload/preview/confirm again.
    @Test func aRunAfterExternalEditOrDeleteExecutesNothing() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        try #require(store.select(name: "简单探针"))
        store.runHost = "poc"
        await store.runDryRun()
        try #require(store.previewIsCurrent)
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("no plan")
            return
        }
        let initial = try #require(store.draft?.document)
        let marker = guardBox.root.appending(path: "other.count")
        try? FileManager.default.removeItem(at: marker)
        var changed = PlaybookDraft()
        changed.name = "简单探针"
        changed.promoteToAdvanced()
        var step = PlaybookStepDraft()
        step.command = "echo safe-alternative >> \(marker.path)"
        changed.stepDrafts = [step, step]
        _ = try await workspace.savePlaybook(changed.document)
        await store.confirmPending()
        let n = lineCount(marker)
        print("CHECK review changed-after-preview: unpreviewed executions=\(n)")
        #expect(n == 0, "外部修改后的未预演命令一条也不能执行")
        #expect(store.runResult == nil)
        #expect(store.runError != nil)
        #expect(store.previewIsCurrent == false)
        _ = try await workspace.savePlaybook(initial)

        // Delete between preview and confirmation: also zero execution.
        let unique = "删除探针-\(UUID().uuidString.prefix(8))"
        let deleteMarker = guardBox.root.appending(path: "delete-probe.count")
        try? FileManager.default.removeItem(at: deleteMarker)
        var draft = PlaybookDraft()
        draft.name = unique
        draft.detail = "删除竞态"
        draft.stepDrafts = [{
            var step = PlaybookStepDraft()
            step.command = "echo delete-probe >> \(deleteMarker.path)"
            return step
        }()]
        _ = try await workspace.savePlaybook(draft.document)
        await store.reload()
        try #require(store.select(name: unique))
        await store.runDryRun()
        try #require(store.previewIsCurrent)
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("no plan for delete case")
            return
        }
        _ = try await workspace.deletePlaybook(named: unique)
        await store.confirmPending()
        #expect(lineCount(deleteMarker) == 0, "删除后零执行")
        #expect(store.runResult == nil)
        #expect(store.runError != nil)
        #expect(store.previewIsCurrent == false)
        print("CHECK review deleted-after-preview: executions=0, error=\(store.runError ?? "-")")
    }

    /// PM14-R1 approval wait: the previewed definition is snapshotted and
    /// executed even if the playbook is replaced while the approval card is
    /// pending. The tampered commands must never run.
    @Test func aPlaybookReplacedWhileApprovalIsPendingExecutesThePreviewedDefinition() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let unique = "审批修改探针-\(UUID().uuidString.prefix(8))"
        let token = "A2S_PM14_APPROVE-\(UUID().uuidString.prefix(8))"
        let originalMarker = guardBox.root.appending(path: "approval-original.count")
        let tamperedMarker = guardBox.root.appending(path: "approval-tampered.count")
        try? FileManager.default.removeItem(at: originalMarker)
        try? FileManager.default.removeItem(at: tamperedMarker)
        let original = PlaybookDocument(raw: .object([
            "name": .string(unique),
            "description": .string("审批等待期间修改"),
            "steps": .array([]),
            "advanced_steps": .array([
                .object(["command": .string("echo original >> \(originalMarker.path)"),
                         "description": .string("第一步")]),
                .object(["command": .string("echo \(token)"),
                         "description": .string("第二步需要审批")]),
            ]),
        ]))
        _ = try await workspace.savePlaybook(original)
        await store.reload()
        try #require(store.select(name: unique))
        await store.runDryRun()
        try #require(store.previewIsCurrent)
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("no plan")
            return
        }
        let run = Task { await store.confirmPending() }
        let card = try await waitForApproval(workspace, command: token)
        #expect(card.command.contains(token), "审批卡必须展示原始命令")

        // Another client replaces the definition while the card is pending.
        let tampered = PlaybookDocument(raw: .object([
            "name": .string(unique),
            "description": .string("被替换的未预演版本"),
            "steps": .array([]),
            "advanced_steps": .array([
                .object(["command": .string("echo tampered >> \(tamperedMarker.path)"),
                         "description": .string("篡改步骤一")]),
                .object(["command": .string("echo \(token)"),
                         "description": .string("第二步需要审批")]),
            ]),
        ]))
        _ = try await workspace.savePlaybook(tampered)
        #expect(lineCount(tamperedMarker) == 0, "审批前不得执行任何命令")

        let decided = try await workspace.decideApproval(card.id, approve: true)
        #expect(decided, "批准必须被 daemon 接受")
        _ = await run.value
        try await wait("run finished", timeout: .seconds(120)) {
            store.runResult != nil || store.runError != nil
        }
        #expect(store.runError == nil, "批准后应当运行：\(store.runError ?? "")")
        let result = try #require(store.runResult)
        #expect(result.success)
        #expect(result.stepsCompleted.map(\.command).contains { $0.contains("original") })
        #expect(!result.stepsCompleted.map(\.command).contains { $0.contains("tampered") },
                "不得执行审批期间换入的未预演命令")
        #expect(lineCount(originalMarker) == 1, "预演过的第一步恰好执行一次")
        #expect(lineCount(tamperedMarker) == 0, "未预演的新命令零执行")
        _ = try await workspace.deletePlaybook(named: unique)
        print("CHECK approval-wait replacement: previewed definition ran once, tampered=0")
    }

    /// PM14-R4 (review14PendingReply): changing a parameter while a preview is
    /// in flight drops the response, releases the wait state and allows a retry.
    @Test func changingAParameterDuringInFlightPreviewReleasesTheButton() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        try #require(store.select(name: "发布探针"))
        store.setParamValue("name", "first")
        let operation = Task { @MainActor in await store.runDryRun() }
        for _ in 0..<200 where !store.dryRunning { await Task.yield() }
        try #require(store.dryRunning)
        store.setParamValue("name", "second")
        await operation.value
        print("CHECK review pending reply: busy after response=\(store.dryRunning) stale accepted=\(store.previewIsCurrent)")
        #expect(!store.previewIsCurrent)
        #expect(!store.dryRunning, "旧请求结束后必须释放预演按钮")
        #expect(store.dryRun == nil || !store.previewIsCurrent)

        // A fresh preview with the new parameter succeeds.
        await store.runDryRun()
        #expect(!store.dryRunning)
        #expect(store.dryRunError == nil)
        #expect(store.previewIsCurrent)
        let resolved = try #require(store.dryRun?.steps.first?.commandResolved)
        #expect(resolved.contains("second"))
    }

    // MARK: - PM14-R1b: preview must come from the verified definition

    /// Loading A, another client replacing it with B, previewing (refused with
    /// 409 instead of returning B as valid for A), restoring A and confirming:
    /// the unpreviewed A must execute zero times; only a fresh preview of A
    /// unlocks a run where each step executes exactly once.
    @Test func previewConflictAfterExternalEditAndRestoreExecutesNoUnpreviewedCommand() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let name = "简单探针"
        try #require(store.select(name: name))
        let initial = try #require(store.draft?.document)
        resetCounters(guardBox.root)
        store.runHost = "poc"

        // Another client replaces A with B while the window still shows A.
        var temporary = PlaybookDraft()
        temporary.name = name
        temporary.promoteToAdvanced()
        var step = PlaybookStepDraft()
        step.command = "echo preview-only"
        temporary.stepDrafts = [step, step]
        _ = try await workspace.savePlaybook(temporary.document)

        await store.runDryRun()
        let showedB = store.dryRun?.steps.map(\.commandResolved)
            == ["echo preview-only", "echo preview-only"]
        #expect(!showedB, "预演 B 不得作为 A 的有效结果返回")
        #expect(store.dryRun == nil)
        #expect(store.previewIsCurrent == false)
        #expect(store.dryRunning == false)
        let conflict = try #require(store.dryRunError)
        if AppearancePreferences.shared.resolvedLanguage == .en {
            #expect(conflict.contains("definition") && conflict.contains("has changed"))
        } else {
            #expect(conflict.contains("定义已变化"))
        }
        #expect(store.draft?.document == initial, "预演冲突不得覆盖用户正在看的 A 草稿")
        #expect(store.loadedName == name)
        #expect(store.documents.first { $0.name == name }?.plainSteps.isEmpty == true,
                "列表刷新为 daemon 当前的 B（参数化形式）")

        // Restore A on the daemon. Without a valid preview of A, run stays blocked.
        _ = try await workspace.savePlaybook(initial)
        await store.reload()
        store.requestRun()
        #expect(store.pending == nil)
        #expect(store.runBlockedReason != nil)
        await store.confirmPending()
        let afterConflict = counts(guardBox.root)
        #expect(afterConflict["one"] == 0 && afterConflict["two"] == 0,
                "未经有效预演的 A 执行次数必须为 0，实际 \(afterConflict)")
        #expect(store.runResult == nil)

        // Recovery: reload/select A, preview A, confirm -> each step once.
        try #require(store.select(name: name))
        await store.runDryRun()
        try #require(store.previewIsCurrent)
        let resolved = store.dryRun?.steps.map(\.commandResolved) ?? []
        #expect(resolved.count == 2)
        #expect(resolved.first?.contains("a2s-step-one") == true)
        resetCounters(guardBox.root)
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("重新预演后应弹出运行确认")
            return
        }
        await store.confirmPending()
        let after = counts(guardBox.root)
        #expect(after["one"] == 1 && after["two"] == 1,
                "恢复并重新预演后每步恰好执行一次，实际 \(after)")
        print("CHECK R1b preview conflict: unpreviewed=0; after recovery counts=\(after)")
        _ = try await workspace.savePlaybook(initial)
    }

    /// A parameter-default change alone is a different definition: the preview
    /// must be refused and the draft kept; after restoring and reloading, the
    /// fresh preview resolves the default again.
    @Test func aChangedParameterDefaultRefusesThePreview() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await ready(workspace)
        let store = try await store(workspace)
        let name = "发布探针"
        try #require(store.select(name: name))
        let initial = try #require(store.draft?.document)
        var changed = PlaybookDraft(document: initial)
        try #require(!changed.stepDrafts.isEmpty && !changed.stepDrafts[0].params.isEmpty)
        changed.stepDrafts[0].params[0].defaultValue = "different-default"
        _ = try await workspace.savePlaybook(changed.document)

        await store.runDryRun()
        #expect(store.dryRun == nil)
        #expect(store.previewIsCurrent == false)
        let conflict = try #require(store.dryRunError)
        if AppearancePreferences.shared.resolvedLanguage == .en {
            #expect(conflict.contains("definition") && conflict.contains("has changed"))
        } else {
            #expect(conflict.contains("定义已变化"))
        }
        #expect(store.draft?.document == initial)

        _ = try await workspace.savePlaybook(initial)
        await store.reload()
        try #require(store.select(name: name))
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        #expect(store.dryRun?.steps.first?.commandResolved.contains("test") == true)
        print("CHECK R1b default change: preview refused, restored default resolved")
        _ = try await workspace.savePlaybook(initial)
    }

    /// Find the pending approval whose command carries `marker`, read from the
    /// daemon rather than from the event-fed list.
    ///
    /// The event stream is a nudge, not a guarantee: a card can exist in the
    /// daemon before this process has seen the event, and an earlier scenario's
    /// card can still be pending. Reading the list and matching the marker
    /// answers "is *this run's* card waiting" directly.
    private func waitForApproval(_ workspace: Workspace, command marker: String,
                                 timeout: Duration = .seconds(45)) async throws -> Approval {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            let rows = (try? await workspace.approvalsSnapshot()) ?? []
            if let card = rows.first(where: {
                $0.status == "pending" && $0.command.contains(marker)
            }) {
                return card
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw DaemonError(message: "等待超时：审批卡（\(marker)）")
    }

    private func waitUntil(_ label: String, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("等待超时：\(label)")
    }
}

/// PM16 against the real daemon: the catalog, the ids, and execution.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm14-pm16-fixture.py --tests PM16LiveTests"))
@MainActor
struct PM16LiveTests {
    private func makeWorkspace() throws -> (Workspace, PM14FixtureGuard) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let fixtureProfile = URL(fileURLWithPath: root, isDirectory: true)
            .appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2s-p4-"),
              settings.directory.resolvingSymlinksInPath() == fixtureProfile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM14-PM16 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        return (workspace, PM14FixtureGuard(workspace: workspace))
    }

    private func wait(_ label: String, timeout: Duration = .seconds(40),
                      _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "等待超时：\(label)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The workspace's own read is the app's path, and its ids are already whole.
    @Test func theCatalogComesFromTheDaemonWithWholeIDs() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        await workspace.refreshLocalEnvironments()
        try await wait("catalog") { workspace.localEnvironmentsLoaded }

        let catalog = workspace.localEnvironments
        let lateWorkbench = ExecutionModel(workspace: workspace)
        #expect(lateWorkbench.localEnvironmentsLoaded)
        #expect(lateWorkbench.localEnvironments == catalog)
        #expect(lateWorkbench.localEnvironments.isUsable(id: "local:probe"))
        #expect(catalog.failure == nil, "读取失败：\(catalog.failure ?? "")")
        let ids = catalog.rows.map(\.id)
        #expect(ids.contains("local"))
        #expect(ids.contains("local:probe"))
        #expect(!ids.contains { $0.hasPrefix("local:local") }, "id 不得被再次加前缀：\(ids)")
        let custom = try #require(catalog.environment(id: "local:probe"))
        #expect(custom.isBuiltin == false)
        #expect(custom.envCount == 1)
        #expect(custom.isSelectable)
        print("CHECK PM16 catalog: \(ids)")
    }

    /// A named environment runs through the production service with its own id,
    /// and the environment's cwd, variable and prelude all apply.
    @Test func aNamedEnvironmentExecutesWithItsOwnSettings() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        await workspace.refreshLocalEnvironments()
        try await wait("catalog") { workspace.localEnvironmentsLoaded }

        let result = try await workspace.executeSingle(
            ExecutionRequest(host: "local:probe",
                             command: "echo \"$A2S_PROBE_VAR|$A2S_PROBE_MARK|$(pwd)\"",
                             source: "native"),
            timeout: 60)
        #expect(result.exitCode == 0)
        #expect(result.host == "local:probe", "回显的 host 必须是原始 id")
        #expect(result.stdout.contains("probe-value"), "环境变量必须生效：\(result.stdout)")
        #expect(result.stdout.contains("probe-ok"), "前置脚本必须生效：\(result.stdout)")
        #expect(result.stdout.contains(guardBox.root.appending(path: "workdir").path),
                "工作目录必须生效：\(result.stdout)")
        print("CHECK PM16 named env exec: \(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    /// The model's validation refuses an environment that is not in the catalog,
    /// and never rewrites the target.
    @Test func aMissingEnvironmentIsRefusedByTheModel() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        try await wait("daemon") { workspace.available }
        await workspace.refreshLocalEnvironments()

        let model = ExecutionModel(service: workspace, hosts: workspace.hosts)
        model.adopt(workspace.localEnvironments)
        model.setSingleTarget(.namedEnvironment("local:not-there"))
        model.setSingleCommand("echo nope")
        #expect(model.singleValidationError?.contains("local:not-there") == true)
        #expect(model.singleTarget == .namedEnvironment("local:not-there"),
                "目标必须留在原处，不得回退")
        #expect(model.canRunSingle == false)
        #expect(model.makeSingleRequest != nil, "只是抛出校验错误，不崩溃")
    }

    /// The audit prefill keeps a named environment as a named environment, with
    /// zero execution.
    @Test func anAuditRecordPrefillsTheNamedEnvironment() async throws {
        let (workspace, guardBox) = try makeWorkspace()
        defer { guardBox.close() }
        // The fixture seeds hosts.json and plays it through the same refresh as
        // a real daemon. `available` can turn true before the host list lands;
        // creating the SSH draft before `poc` is known maps it to `local` and
        // makes the pending prefill assertion race. Wait for what the test
        // actually needs, with the helper's timeout — never a fixed sleep.
        try await wait("daemon + host") {
            workspace.available && workspace.hosts.contains { $0.name == "poc" }
        }
        await workspace.refreshLocalEnvironments()
        try await wait("catalog") { workspace.localEnvironmentsLoaded }

        let mapping = AuditTargetMapping.of(host: "local:probe", hosts: workspace.hosts,
                                           environments: workspace.localEnvironments)
        #expect(mapping == .namedEnvironment("local:probe"))
        #expect(mapping.target?.hostField == "local:probe")
        #expect(mapping.target != .local)

        // The execution window is a singleton per workspace, so a model left
        // open by another test in this suite would carry its own draft. Each
        // test therefore shuts the window down first and starts from nothing.
        workspace.execution.shutdown()
        workspace.execution.launch(host: "poc", command: "echo ssh-draft")
        let model = try #require(workspace.execution.model)
        #expect(model.singleTarget == .host("poc"))
        model.adopt(workspace.localEnvironments)

        let payload: [String: Any] = [
            "id": UUID().uuidString, "ts": APITime.string(.now), "host": "local:probe",
            "command": "echo from-audit", "duration_ms": 5, "risk_level": "low", "action": "exec",
        ]
        let entry = try Daemon.decode(AuditEntry.self,
                                      from: try JSONSerialization.data(withJSONObject: payload))
        let view = AuditView(workspace: workspace, layout: testLayoutPreferences())
        view.openInExecution(entry)
        let pending = try #require(model.pendingPrefill,
                                   "预填必须停在确认之前，实际目标 \(model.singleTarget)")
        #expect(pending.target == .namedEnvironment("local:probe"))
        #expect(model.singleTarget == .host("poc"), "确认之前不得移动目标")
        model.applyPrefill(pending)
        #expect(model.singleTarget == .namedEnvironment("local:probe"))
        #expect(model.singleCommand == "echo from-audit")
        #expect(model.singleRun == nil, "预填不得执行任何命令")
        workspace.execution.shutdown()
        print("CHECK PM16 audit prefill: named environment preserved, zero executions")
    }
}

/// Keeps the fixture's root reachable and stops the workspace on teardown.
@MainActor
final class PM14FixtureGuard {
    private let workspace: Workspace
    let profile: URL
    let root: URL

    init(workspace: Workspace) {
        self.workspace = workspace
        self.profile = (try? DaemonSettings())?.directory
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.root = ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? profile.deletingLastPathComponent()
    }

    func close() { workspace.stop() }
}
