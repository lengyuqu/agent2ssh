import Foundation
import Testing
@testable import Agent2SSHNative

/// PM14: the playbook document, the draft, and the YAML round trip.
///
/// The properties asserted here are the ones whose failure is silent: a field
/// that disappears on save, a parameterised playbook that reads as empty, a
/// `steps: []` + `advanced_steps` pair that collapses into "no steps", a YAML
/// view that rewrites Chinese or a multi-line command, and an unknown key that a
/// round trip drops. None of them would produce a compile error or a crash —
/// they would just quietly change what runs on the far end of an SSH connection.
@Suite struct PM14PlaybookModelTests {
    private func document(_ json: String) throws -> PlaybookDocument {
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        return PlaybookDocument(raw: value)
    }

    // MARK: - Reading

    /// `advanced_steps` wins when it has content, and `steps: []` beside it is a
    /// valid playbook — not an empty one.
    @Test func anAdvancedPlaybookWithNoPlainStepsIsNotEmpty() throws {
        let playbook = try document("""
        {"name":"deploy","description":"d","steps":[],"tags":["ops"],
         "advanced_steps":[{"command":"echo {{x}}","params":[{"name":"x","required":true}]}]}
        """)
        #expect(playbook.plainSteps.isEmpty)
        #expect(playbook.hasAdvancedSteps)
        #expect(playbook.effectiveStepCount == 1)
        #expect(playbook.summary.contains("1 步"))
        #expect(playbook.formRefusal == nil, "参数化剧本必须能用表单编辑")
    }

    /// A plain playbook still works, and `advanced_steps` is absent rather than
    /// an empty list.
    @Test func aPlainPlaybookCountsItsSteps() throws {
        let playbook = try document("""
        {"name":"health","description":"d","steps":["uptime","df -h"]}
        """)
        #expect(playbook.hasAdvancedSteps == false)
        #expect(playbook.effectiveStepCount == 2)
    }

    /// A shape the form editor would have to rewrite is refused with a reason
    /// rather than opened and degraded.
    @Test func aNonStringStepIsRefusedForTheForm() throws {
        let playbook = try document("""
        {"name":"odd","description":"d","steps":["ok",{"command":"nested"}]}
        """)
        #expect(playbook.hasNonStringStep)
        #expect(playbook.formRefusal?.contains("steps") == true)
    }

    @Test func aStepWithoutACommandIsRefusedForTheForm() throws {
        let playbook = try document("""
        {"name":"odd","description":"d","steps":[],"advanced_steps":[{"params":[{"name":"x"}]}]}
        """)
        #expect(playbook.formRefusal?.contains("command") == true)
    }

    // MARK: - Draft round trip

    /// Everything the form does not model survives: unknown top-level keys,
    /// unknown per-step keys and unknown per-parameter keys.
    @Test func unknownFieldsSurviveAnEditAndSave() throws {
        let original = try document("""
        {"name":"deploy","description":"发布","steps":[],
         "x_vendor":{"keep":true},
         "advanced_steps":[
           {"command":"echo hi","description":"第一步","x_step_tag":"a",
            "params":[{"name":"who","default":"world","x_param_flag":7}]}]}
        """)
        var draft = PlaybookDraft(document: original)
        // A real edit, through the same entry points the window uses.
        draft.detail = "发布（改）"
        let saved = draft.document

        #expect(saved.raw["x_vendor"] == .object(["keep": .bool(true)]),
                "未知顶层字段必须保留")
        let step = try #require(saved.advancedSteps?.first)
        #expect(step["x_step_tag"] == .string("a"), "未知步骤字段必须保留")
        let param = try #require(step["params"]?.arrayValue?.first)
        #expect(param["x_param_flag"] == .int(7), "未知参数字段必须保留")
        #expect(param["default"] == .string("world"), "默认值必须保留")
        #expect(saved.detail == "发布（改）")
    }

    /// Promoting a plain list to parameterised steps keeps every command and its
    /// order — nothing is reordered or dropped.
    @Test func promotingKeepsEveryCommandInOrder() throws {
        let original = try document("""
        {"name":"p","description":"d","steps":["one","two","three"]}
        """)
        var draft = PlaybookDraft(document: original)
        #expect(draft.isParameterised == false)
        draft.promoteToAdvanced()
        #expect(draft.isParameterised)
        #expect(draft.steps.map(\.command) == ["one", "two", "three"])
        let saved = draft.document
        #expect(saved.advancedSteps?.count == 3)
        #expect(saved.plainSteps == ["one", "two", "three"],
                "`steps` 保留原值，daemon 在 advanced_steps 存在时忽略它")
    }

    /// A rename is a save under a new name. The old document is not touched by
    /// anything the client does.
    @Test func aRenameDoesNotDeleteTheOriginal() throws {
        let original = try document("""
        {"name":"old","description":"d","steps":["echo hi"]}
        """)
        let draft = PlaybookDraft(document: original)
        var renamed = draft
        renamed.name = "new"
        #expect(renamed.document.name == "new")
        #expect(renamed.original?.name == "old")
        #expect(renamed.isDirty)
    }

    /// Saving without touching anything is not a write: the daemon's copy is
    /// byte-identical, so the UI must not claim a change.
    @Test func anUntouchedDraftIsNotDirty() throws {
        let original = try document("""
        {"name":"same","description":"d","steps":["echo hi"],"tags":["a"],
         "risk_override":"medium"}
        """)
        let draft = PlaybookDraft(document: original)
        #expect(draft.document == original)
        #expect(!draft.isDirty)
    }

    /// An unrecognised `risk_override` is kept verbatim instead of being dropped
    /// or replaced by "no override".
    @Test func anUnknownRiskOverrideIsPreserved() throws {
        let original = try document("""
        {"name":"r","description":"d","steps":["echo hi"],"risk_override":"severe"}
        """)
        let draft = PlaybookDraft(document: original)
        #expect(draft.riskOverride == nil)
        #expect(draft.unrecognisedRiskOverride == "severe")
        #expect(draft.document.riskOverride == "severe")
    }

    /// The form's validation mirrors the daemon's two hard rules, so the obvious
    /// mistakes do not need a round trip to be reported.
    @Test func validationCatchesTheDaemonsOwnRefusals() {
        var draft = PlaybookDraft()
        draft.name = ""
        draft.stepDrafts = [step("echo hi")]
        #expect(draft.validationError?.contains("名称") == true)

        draft.name = "ok"
        draft.stepDrafts = []
        #expect(draft.validationError?.contains("步骤") == true)

        draft.stepDrafts = [step("echo hi"), step("  ")]
        #expect(draft.validationError?.contains("第 2 步") == true)

        draft.stepDrafts = [step("echo hi")]
        #expect(draft.validationError == nil)
    }

    private func step(_ command: String) -> PlaybookStepDraft {
        var step = PlaybookStepDraft()
        step.command = command
        return step
    }

    /// Tags split on both comma forms, because a Chinese input method produces
    /// the full-width one.
    @Test func tagsAcceptBothCommaForms() {
        var draft = PlaybookDraft()
        draft.tagsText = "运维, 发布，监控  ,,"
        #expect(draft.tags == ["运维", "发布", "监控"])
    }

    /// Placeholders are found in order, deduplicated, and tolerate spaces.
    @Test func placeholdersAreFoundInOrder() {
        #expect(PlaybookDraft.placeholders(in: "echo {{a}} {{ b }} {{a}}") == ["a", "b"])
        #expect(PlaybookDraft.placeholders(in: "echo {{unclosed") == [])
        #expect(PlaybookDraft.placeholders(in: "no params") == [])
    }
}

/// PM14: YAML ⇄ document.
///
/// The round trip is the contract: what the YAML view shows must parse back into
/// the same document, and a document must render to YAML that parses back
/// unchanged. Anything less is a silent rewrite of a file somebody else may also
/// be editing.
@Suite struct PM14PlaybookYAMLTests {
    private func document(_ json: String) throws -> PlaybookDocument {
        PlaybookDocument(raw: try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    /// The headline: a document renders, parses back, and compares equal.
    @Test func aDocumentSurvivesTheRoundTrip() throws {
        let original = try document("""
        {"name":"发布剧本","description":"含中文与特殊字符 \\"引号\\" 和 '单引号'",
         "steps":[],"tags":["运维","发布"],"risk_override":"medium",
         "advanced_steps":[
           {"command":"echo \\"{{who}}\\" && printf 'a b'","description":"第一步",
            "params":[{"name":"who","description":"目标","default":"世界","required":true}]}]}
        """)
        let text = try PlaybookYAML.render(original)
        let parsed = try PlaybookYAML.parse(text)
        #expect(parsed.document == original, "往返后文档必须完全一致：\n\(text)")
    }

    /// A multi-line command keeps its newlines and its indentation.
    @Test func multiLineCommandsKeepTheirText() throws {
        let command = "set -e\nif [ -f x ]; then\n  echo found\nfi"
        let original = try document("""
        {"name":"multi","description":"d","steps":[],"advanced_steps":[
          {"command":\(String(data: try JSONEncoder().encode(command), encoding: .utf8)!)}]}
        """)
        let text = try PlaybookYAML.render(original)
        let parsed = try PlaybookYAML.parse(text)
        #expect(parsed.document == original)
        #expect(parsed.document.advancedSteps?.first?["command"]?.stringValue == command)
    }

    /// A quoted `"123"` stays a string and `true` stays a bool. Getting this
    /// wrong turns a default into a number and a required flag into a string.
    @Test func scalarTypesAreDecidedByTheirTagNotTheirText() throws {
        let text = """
        name: typed
        description: d
        steps: []
        advanced_steps:
          - command: echo {{n}}
            params:
              - name: n
                default: "123"
                required: true
        """
        let parsed = try PlaybookYAML.parse(text)
        let param = try #require(parsed.document.advancedSteps?.first?["params"]?.arrayValue?.first)
        #expect(param["default"] == .string("123"), "带引号的 123 必须是字符串")
        #expect(param["required"] == .bool(true), "true 必须是布尔")
    }

    /// A syntax error reports the line the problem **started** on, not the one
    /// where the parser gave up.
    ///
    /// Measured against Yams: an unclosed `[` on line 1 reports `2:6` in front of
    /// the message ("the parser stopped here") and "in line 1, column 7" in the
    /// prose ("the bracket is here"). The prose position is the actionable one.
    @Test func aSyntaxErrorReportsTheLineTheProblemStartedOn() throws {
        let text = "name: [unclosed\nsteps:\n  - a\n"
        do {
            _ = try PlaybookYAML.parse(text)
            Issue.record("应当拒绝")
        } catch {
            let failure = try #require(error as? PlaybookYAML.Failure)
            #expect(failure.line == 1, "行号必须是 1（问题开始处），实际 \(String(describing: failure.line))")
            #expect(failure.errorDescription?.contains("第 1 行") == true)
        }
    }

    /// Duplicate keys are refused: which one wins is an emitter detail, and
    /// picking one silently loses the other.
    @Test func duplicateKeysAreRefused() {
        let text = "name: a\nname: b\nsteps: [x]\n"
        do {
            _ = try PlaybookYAML.parse(text)
            Issue.record("应当拒绝重复键")
        } catch {
            #expect((error as? PlaybookYAML.Failure)?.errorDescription?.contains("不止一次") == true)
        }
    }

    /// A YAML alias is refused rather than expanded: expansion changes the
    /// document's shape on the next save.
    @Test func anAliasIsRefused() {
        let text = "name: a\nsteps: [x]\nbase: &b {k: v}\ncopy: *b\n"
        do {
            _ = try PlaybookYAML.parse(text)
            Issue.record("应当拒绝别名")
        } catch {
            #expect((error as? PlaybookYAML.Failure)?.errorDescription?.contains("别名") == true)
        }
    }

    /// A scalar that is not a mapping is not a playbook.
    @Test func aScalarDocumentIsRefused() {
        do {
            _ = try PlaybookYAML.parse("- just\n- a list\n")
            Issue.record("应当拒绝")
        } catch {
            #expect((error as? PlaybookYAML.Failure)?.errorDescription?.contains("键值映射") == true)
        }
    }

    /// Every string the editor can hold survives: Yams' plain style leaves
    /// `true`, `123` and `~` looking like strings while parsing back as other
    /// types, which is why the emitter uses the double-quoted style.
    @Test func awkwardStringsSurviveTheRoundTrip() throws {
        let values = ["true", "123", "~", "null", "", " ", "a: b", "#hash", "中文 命令",
                      "{{x}}", "|", ">", "- dash", "a\tb", "line1\nline2"]
        for value in values {
            let original = PlaybookDocument(raw: .object([
                "name": .string("t"), "description": .string(value),
                "steps": .array([.string(value)]),
            ]))
            let text = try PlaybookYAML.render(original)
            let parsed = try PlaybookYAML.parse(text)
            #expect(parsed.document == original, "值 \(value.debugDescription) 往返后变了：\n\(text)")
        }
    }
}

/// PM14: the store's safety properties.
///
/// A fake service that counts calls, so "nothing was written" and "the preview
/// was not reused" are assertions about requests, not about strings.
@Suite @MainActor struct PM14PlaybookStoreTests {
    @MainActor
    private final class FakeService: PlaybookService {
        var documents: [PlaybookDocument] = []
        var listCalls = 0
        var saveCalls: [PlaybookDocument] = []
        var deleteCalls: [String] = []
        var dryRunCalls: [(String, [String: String])] = []
        var runCalls: [PlaybookRunRequest] = []

        var dryRunResult: PlaybookDryRun?
        var runResult: PlaybookRunResult?
        var saveError: (any Error)?
        var deleteResult = PlaybookDeleteResult(deleted: true)

        func listPlaybooks() async throws -> [PlaybookDocument] {
            listCalls += 1
            return documents
        }

        func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument {
            if let saveError { throw saveError }
            saveCalls.append(document)
            documents.removeAll { $0.name == document.name }
            documents.append(document)
            return document
        }

        func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult {
            deleteCalls.append(name)
            documents.removeAll { $0.name == name }
            return deleteResult
        }

        func dryRun(playbook name: String, params: [String: String]) async throws -> PlaybookDryRun {
            dryRunCalls.append((name, params))
            return dryRunResult ?? PlaybookDryRun(playbook: name, steps: [])
        }

        func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult {
            runCalls.append(request)
            return runResult ?? PlaybookRunResult(playbook: request.playbook, host: request.host,
                                                  stepsCompleted: [], success: true,
                                                  totalDurationMs: 1)
        }
    }

    private func doc(_ json: String) -> PlaybookDocument {
        PlaybookDocument(raw: try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    private func store(_ service: FakeService, canWrite: Bool = true) async -> PlaybookStore {
        let store = PlaybookStore()
        store.bind(service, revision: UUID(), canWrite: canWrite)
        await store.reload()
        return store
    }

    /// Without `playbooks.write` the store still reads, previews and runs, and
    /// every write path is closed.
    @Test func withoutTheWriteCapabilityEverythingButWritingWorks() async {
        let service = FakeService()
        service.documents = [doc("""
        {"name":"p","description":"d","steps":["echo hi"]}
        """)]
        let store = await store(service, canWrite: false)
        #expect(store.documents.count == 1)
        #expect(store.select(name: "p"))
        #expect(store.canSave == false)
        #expect(store.saveBlockedReason?.contains("playbooks.write") == true)
        store.requestSave()
        #expect(store.pending == nil, "不能保存时不得弹出覆盖确认")
        store.requestDelete(name: "p")
        #expect(store.pending == nil, "不能删除时不得弹出删除确认")
        #expect(service.saveCalls.isEmpty)
        #expect(service.deleteCalls.isEmpty)
    }

    /// Selecting another playbook with an unsaved draft asks first, and the
    /// question's cancel path writes nothing.
    @Test func switchingAwayFromADraftAsksFirst() async {
        let service = FakeService()
        service.documents = [
            doc("{\"name\":\"a\",\"description\":\"d\",\"steps\":[\"echo a\"]}"),
            doc("{\"name\":\"b\",\"description\":\"d\",\"steps\":[\"echo b\"]}"),
        ]
        let store = await store(service)
        #expect(store.select(name: "a"))
        store.setDetail("changed")
        #expect(store.hasUnsavedChanges)

        #expect(store.select(name: "b") == false, "有草稿时必须先问")
        #expect(store.pending == .discardDraft(target: "b"))
        #expect(store.loadedName == "a")
        store.cancelPending()
        #expect(store.loadedName == "a", "取消后仍停在原剧本")
        #expect(store.draft?.detail == "changed", "取消后草稿保留")

        // Confirming the switch discards the draft and loads the other one.
        #expect(store.select(name: "b") == false)
        await store.confirmPending()
        #expect(store.loadedName == "b")
        #expect(service.saveCalls.isEmpty, "整个切换过程零写入")
    }

    /// Saving a new playbook whose name already exists asks before overwriting.
    @Test func aSameNameSaveAsksBeforeOverwriting() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"taken\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.createNew())
        store.setName("taken")
        store.setStepCommand(id: store.draft!.steps[0].id, value: "echo mine")
        store.requestSave()
        #expect(store.pending == .overwrite(name: "taken"))
        #expect(service.saveCalls.isEmpty, "确认之前不得写入")

        store.cancelPending()
        #expect(service.saveCalls.isEmpty, "取消后零写入")

        store.requestSave()
        await store.confirmPending()
        #expect(service.saveCalls.count == 1)
    }

    /// An external edit between load and save is a conflict: the user is asked,
    /// and cancelling keeps the draft without writing.
    @Test func anExternalEditIsAConflict() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"original\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setDetail("mine")

        // Somebody else changed the stored copy.
        service.documents = [doc("{\"name\":\"p\",\"description\":\"theirs\",\"steps\":[\"echo hi\"]}")]

        store.requestSave()
        // `requestSave` is synchronous; the conflict is detected inside the task.
        await waitUntil { store.pending != nil }
        guard case .conflict(let name, let stored) = store.pending else {
            Issue.record("应当检测到冲突，实际 \(String(describing: store.pending))")
            return
        }
        #expect(name == "p")
        #expect(stored.contains("theirs"))
        #expect(service.saveCalls.isEmpty, "冲突未确认时不得写入")

        store.cancelPending()
        #expect(store.draft?.detail == "mine", "取消后草稿保留")
        #expect(service.saveCalls.isEmpty)
    }

    /// A preview made from one draft is not reused after the draft changes.
    @Test func editingInvalidatesThePreview() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo {{x}}\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        #expect(service.dryRunCalls.count == 1)

        // A command change invalidates it.
        store.setStepCommand(id: store.draft!.steps[0].id, value: "echo changed")
        #expect(store.previewIsCurrent == false, "命令变了，旧预演必须作废")
        // And an edited draft cannot be previewed at all: the preview would
        // describe the stored version, not what is on screen.
        await store.runDryRun()
        #expect(service.dryRunCalls.count == 1, "未保存的修改不得触发预演")
    }

    /// A parameter change invalidates a current preview, with no edit to the
    /// playbook itself.
    @Test func changingAParameterInvalidatesThePreview() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo {{x}}\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        store.setParamValue("x", "v")
        #expect(store.previewIsCurrent == false, "参数变了，旧预演必须作废")
    }

    /// A dirty draft cannot be previewed: the preview would describe the stored
    /// version, not what the user is looking at.
    @Test func aDirtyDraftIsNotPreviewed() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setDetail("changed")
        #expect(store.previewNeedsSave)
        await store.runDryRun()
        #expect(service.dryRunCalls.isEmpty, "未保存的修改不得用旧定义预演")
        #expect(store.dryRunError?.contains("保存") == true)
    }

    /// A run is one request, sent only after the confirmation, and it carries
    /// the frozen fields.
    @Test func aRunSendsExactlyOneRequestWithTheFrozenFields() async {
        let service = FakeService()
        service.documents = [doc("""
        {"name":"p","description":"d","steps":[],"advanced_steps":[
          {"command":"echo {{x}}","params":[{"name":"x","required":true}]}]}
        """)]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo {{x}}", commandResolved: "echo v",
                               paramsUsed: ["x"]),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setParamValue("x", "v")
        await store.runDryRun()
        store.runHost = "poc"
        store.runReason = "变更单 42"

        store.requestRun()
        guard case .run(let plan) = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        #expect(plan.host == "poc")
        #expect(plan.params == ["x": "v"])
        #expect(plan.force == false, "force 默认关闭")
        #expect(plan.reason == "变更单 42")
        #expect(service.runCalls.isEmpty, "确认之前不得发送")

        store.cancelPending()
        #expect(service.runCalls.isEmpty, "取消后零请求")

        store.requestRun()
        await store.confirmPending()
        #expect(service.runCalls.count == 1, "每次确认只发送一次")
        let request = try! #require(service.runCalls.first)
        #expect(request.playbook == "p")
        #expect(request.host == "poc")
        #expect(request.params == ["x": "v"])
        #expect(request.force == false)
        #expect(request.source == "native")
    }

    /// A run without a preview is refused: the resolved parameters have not been
    /// shown to anyone.
    @Test func aRunWithoutAPreviewIsRefused() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.runHost = "poc"
        #expect(store.runBlockedReason?.contains("预演") == true)
        store.requestRun()
        #expect(store.pending == nil)
        #expect(service.runCalls.isEmpty)
    }

    /// `deleted: false` with HTTP 200 is reported as "nothing was deleted", not
    /// as a deletion.
    @Test func aDeleteThatRemovedNothingIsReportedHonestly() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        service.deleteResult = PlaybookDeleteResult(deleted: false)
        let store = await store(service)
        store.requestDelete(name: "p")
        await store.confirmDelete()
        #expect(service.deleteCalls == ["p"])
        #expect(store.notice?.contains("deleted=false") == true)
    }

    /// A lost reply is reconciled by reading, never by resending.
    @Test func aLostRunReplyIsNeverResent() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo hi", commandResolved: "echo hi",
                               paramsUsed: []),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        // A lost reply is a distinct outcome from a refusal, so it gets its own
        // service that answers with `resultUnknown`.
        let store2 = PlaybookStore()
        let unknown = UnknownOutcomeService()
        store2.bind(unknown, revision: UUID(), canWrite: true)
        await store2.reload()
        #expect(store2.select(name: "p"))
        await store2.runDryRun()
        store2.runHost = "poc"
        store2.requestRun()
        await store2.confirmPending()
        #expect(unknown.runCalls == 1)
        #expect(store2.runUncertain, "回复丢失必须标为结果未知")
        #expect(store2.runError?.contains("不会自动重发") == true)
    }

    /// A daemon instance change invalidates the open draft and every pending
    /// question.
    @Test func anInstanceChangeInvalidatesEverything() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setDetail("draft")
        store.bind(service, revision: UUID(), canWrite: true)
        #expect(store.draft == nil, "换代后草稿失效")
        #expect(store.documents.isEmpty)
        #expect(store.pending == nil)
        #expect(store.notice?.contains("实例已变化") == true)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    private final class UnknownOutcomeService: PlaybookService {
        var runCalls = 0
        func listPlaybooks() async throws -> [PlaybookDocument] {
            [PlaybookDocument(raw: .object([
                "name": .string("p"), "description": .string("d"),
                "steps": .array([.string("echo hi")]),
            ]))]
        }
        func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument { document }
        func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult {
            PlaybookDeleteResult(deleted: true)
        }
        func dryRun(playbook name: String, params: [String: String]) async throws -> PlaybookDryRun {
            PlaybookDryRun(playbook: name, steps: [
                PlaybookDryRunStep(step: 0, commandTemplate: "echo hi", commandResolved: "echo hi",
                                   paramsUsed: []),
            ])
        }
        func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult {
            runCalls += 1
            throw DaemonError(message: "连接在回复前中断", kind: .resultUnknown)
        }
    }
}

/// PM14 / PM16: the entry points and the window's singleton rule.
///
/// These are source-and-model assertions, not screenshots: they answer "is the
/// entry where the card says, and does asking twice focus rather than open a
/// second editor". The render suite covers what it looks like.
@Suite @MainActor struct PM14EntryPointTests {
    /// The menu and the host menu both exist, and neither adds a sidebar page.
    @Test func theEntryPointsAreTheMenuAndTheHostContextMenu() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let commands = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Views/ConsoleCommands.swift"),
                                  encoding: .utf8)
        #expect(commands.contains("Playbooks…"), "系统菜单必须有 Playbooks 入口")
        #expect(commands.contains("openPlaybooks"), "菜单必须接到 coordinator")
        #expect(commands.contains("CommandMenu(\"工具\")"), "入口属于「工具」菜单")

        let sidebar = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Views/HostSidebar.swift"),
                                 encoding: .utf8)
        #expect(sidebar.contains("运行剧本…"), "主机右键必须有运行剧本入口")
        #expect(sidebar.contains("workspace.playbooks.launch(host: host.name)"),
                "主机入口必须预选该主机")

        // No new main navigation: the console pages are unchanged.
        let app = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Agent2SSHNative.swift"),
                             encoding: .utf8)
        for page in [".terminal", ".activity", ".audit", ".credentials"] {
            #expect(app.contains(page) || app.contains("case " + page.dropFirst()),
                    "既有页面 \(page) 必须保留")
        }
    }

    /// Asking for the window twice focuses one window; it does not open two.
    @Test func theWindowIsASingleton() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Views/PlaybooksWindow.swift"),
                                encoding: .utf8)
        // One stored controller, and `showWindow` reuses it.
        #expect(source.contains("private var controller: PlaybooksWindowController?"))
        #expect(source.contains("if let controller {"))
        #expect(source.contains("controller.window?.makeKeyAndOrderFront(nil)"),
                "重复唤起必须聚焦已有窗口")
        // Closing must not silently discard a draft.
        #expect(source.contains("func windowShouldClose"))
        #expect(source.contains("store.requestClose()"))
    }
}

/// PM14: the run result's reading rules.
@Suite struct PM14RunResultTests {
    private func decode(_ json: String) throws -> PlaybookRunResult {
        try Daemon.decode(PlaybookRunResult.self, from: Data(json.utf8))
    }

    /// HTTP 200 with `success: false` and a non-zero second step: the third step
    /// is simply absent, and must not be reported as anything.
    @Test func aFailedSecondStepLeavesTheThirdAbsent() throws {
        let result = try decode("""
        {"playbook":"p","host":"poc","success":false,"total_duration_ms":42,
         "steps_completed":[
           {"step":0,"command":"echo one","result":{"host":"poc","command":"echo one",
             "exit_code":0,"stdout":"one\\n","stderr":"","duration_ms":10,
             "risk_level":"low","truncated":false,"dropped_bytes":0}},
           {"step":1,"command":"exit 7","result":{"host":"poc","command":"exit 7",
             "exit_code":7,"stdout":"","stderr":"boom","duration_ms":5,
             "risk_level":"low","truncated":false,"dropped_bytes":0}}]}
        """)
        #expect(result.success == false)
        #expect(result.stepsCompleted.count == 2, "第三步没有返回，不得伪造")
        #expect(result.stepsCompleted[0].step == 0)
        #expect(result.stepsCompleted[0].result?.exitCode == 0)
        #expect(result.stepsCompleted[1].step == 1)
        #expect(result.stepsCompleted[1].result?.exitCode == 7)
        #expect(result.stepsCompleted[1].result?.stderr == "boom")
    }

    /// A step error (no result at all) is a different state from a non-zero exit.
    @Test func aStepErrorIsDistinctFromANonZeroExit() throws {
        let result = try decode("""
        {"playbook":"p","host":"poc","success":false,"total_duration_ms":1,
         "steps_completed":[{"step":0,"command":"x","error":"connection lost"}]}
        """)
        let step = try #require(result.stepsCompleted.first)
        #expect(step.result == nil)
        #expect(step.error == "connection lost")
    }

    /// A whole-batch refusal returns no steps at all — the state the approval
    /// rejection produces.
    @Test func aZeroExecutionResultHasNoSteps() throws {
        let result = try decode("""
        {"playbook":"p","host":"poc","success":false,"total_duration_ms":0,"steps_completed":[]}
        """)
        #expect(result.stepsCompleted.isEmpty)
        #expect(result.success == false)
    }

    /// A dry-run step's unresolved placeholders are visible, not guessed.
    @Test func unresolvedPlaceholdersAreVisible() throws {
        let step = PlaybookDryRunStep(step: 0, commandTemplate: "echo {{a}} {{b}}",
                                      commandResolved: "echo v {{b}}", paramsUsed: ["a"])
        #expect(step.unresolvedPlaceholders == ["b"])
        #expect(step.droppedPlaceholders == ["b"])
    }

    /// The daemon's step index is used as-is; the UI adds one.
    @Test func stepIndexesStartAtZero() throws {
        let run = try Daemon.decode(PlaybookDryRun.self, from: Data("""
        {"playbook":"p","steps":[
          {"step":0,"command_template":"a","command_resolved":"a","params_used":[]},
          {"step":1,"command_template":"b","command_resolved":"b","params_used":[]}]}
        """.utf8))
        #expect(run.steps.map(\.step) == [0, 1])
    }
}
