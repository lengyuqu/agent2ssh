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

    @Test func identifiesExtensionFieldsAtEveryLevelForLegacyDaemonCompatibility() throws {
        let known = try document("""
        {"name":"p","description":"d","steps":[],"advanced_steps":[{"command":"echo a","capture_stdout_as":"a"}]}
        """)
        #expect(!known.hasExtensionFields)
        for json in [
            #"{"x_top":true}"#,
            #"{"advanced_steps":[{"command":"echo a","x_step":true}]}"#,
            #"{"advanced_steps":[{"command":"echo a","params":[{"name":"a","x_param":true}]}]}"#,
        ] {
            #expect(try document(json).hasExtensionFields)
        }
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

    @Test func aliasesReuseScalarsSequencesAndMappingsAsValues() throws {
        let text = """
        # Comments, whitespace and aliases stay in the editor.
        name: a
        x_command: &cmd "printf fizz"
        x_steps: &steps [*cmd, *cmd, 'echo *.log', "echo *literal"]
        steps: *steps
        x_detail: &detail {retries: 3, enabled: true}
        x_copy: *detail
        """
        let parsed = try PlaybookYAML.parse(text)
        #expect(parsed.text == text)
        #expect(parsed.document.plainSteps == ["printf fizz", "printf fizz", "echo *.log", "echo *literal"])
        #expect(parsed.document.raw["steps"] == parsed.document.raw["x_steps"])
        #expect(parsed.document.raw["x_detail"] == parsed.document.raw["x_copy"])
        let expanded = try PlaybookYAML.render(parsed.document)
        #expect(!expanded.contains("&cmd"))
        #expect(!expanded.contains("*steps"))
        #expect(try PlaybookYAML.parse(expanded).document == parsed.document)
    }

    @Test func aliasesInBlockScalarsAndNamesAreDistinguished() throws {
        let text = """
        name: playbook
        steps:
          - &command |-
            printf '%s' '*' & echo done # command content
          - *command
        """
        let expected = "printf '%s' '*' & echo done # command content"
        let parsed = try PlaybookYAML.parse(text)
        #expect(parsed.document.plainSteps == [expected, expected])
    }

    @Test func mergeUsesExplicitKeysThenEarlierMappingsAndRetainsUnknownFields() throws {
        let parsed = try PlaybookYAML.parse("""
        name: merged
        steps: []
        x_common: &common {command: "echo old", x_vendor: from-first, x_nested: {enabled: true}}
        x_other: &other {command: "echo other", x_vendor: from-second, x_tag: second}
        advanced_steps:
          - command: "echo explicit"
            <<: [*common, *other]
            "<<": "literal field"
          - <<: *common
        """)
        let list = try #require(parsed.document.advancedSteps)
        #expect(list[0]["command"] == .string("echo explicit"))
        #expect(list[0]["x_vendor"] == .string("from-first"))
        #expect(list[0]["x_tag"] == .string("second"))
        #expect(list[0]["<<"] == .string("literal field"))
        #expect(list[1] == parsed.document.raw["x_common"])
        #expect(try PlaybookYAML.parse(PlaybookYAML.render(parsed.document)).document == parsed.document)
    }

    @Test(arguments: [
        ("name: p\nsteps: [*missing]\n", 2, "*missing"),
        ("name: p\nsteps: &self [*self]\n", 2, "循环"),
        ("name: p\nx: &a {nested: &b {again: *a}}\n", 2, "循环"),
        ("name: p\nx: &same 1\ny: &same 2\n", 3, "重复定义"),
        ("name: p\nx: {<<: [3]}\n", 2, "映射列表"),
        ("name: p\nx: {<<: {}, <<: {}}\n", 2, "不止一次"),
        ("name: p\n---\nname: q\n", 2, "只能包含一份"),
    ])
    func invalidReferencesAndConflictsReportTheSource(text: String, line: Int, reason: String) throws {
        do {
            _ = try PlaybookYAML.parse(text)
            Issue.record("应当拒绝 YAML：\(text)")
        } catch {
            let failure = try #require(error as? PlaybookYAML.Failure)
            #expect(failure.line == line)
            #expect(failure.errorDescription?.contains(reason) == true)
        }
    }

    @Test func excessiveExpansionIsRejectedBeforeBuildingTheExpandedDocument() throws {
        let levels = (1...8).map { level in
            "x_\(level): &a\(level) [\(Array(repeating: "*a\(level - 1)", count: 8).joined(separator: ", "))]"
        }
        let large = (["name: p", "x_0: &a0 [x]"] + levels).joined(separator: "\n")
        let longString = String(repeating: "x", count: 260_000)
        let wide = "name: p\nx: &long \(longString)\ny: [\(Array(repeating: "*long", count: 17).joined(separator: ", "))]"
        let deep = "name: p\nx: " + String(repeating: "[", count: 80) + "x" + String(repeating: "]", count: 80)
        for text in [large, wide, deep] {
            do {
                _ = try PlaybookYAML.parse(text)
                Issue.record("应当拒绝过度展开")
            } catch {
                let failure = try #require(error as? PlaybookYAML.Failure)
                #expect(failure.line != nil)
                #expect(failure.errorDescription?.contains("超过限制") == true)
            }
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
        var saveExpected: [PlaybookDocument?] = []
        var deleteCalls: [String] = []
        var dryRunCalls: [(String, [String: String])] = []
        var runCalls: [PlaybookRunRequest] = []

        var supportsPlaybookRunGuard = true
        var supportsPlaybookDryRunGuard = true
        var dryRunResult: PlaybookDryRun?
        var dryRunError: (any Error)?
        var dryRunExpected: [PlaybookDocument?] = []
        var runResult: PlaybookRunResult?
        var runError: (any Error)?
        var saveError: (any Error)?
        var savedResponse: PlaybookDocument?
        var storedAfterSave: PlaybookDocument?
        var failReadback = false
        var deleteResult = PlaybookDeleteResult(deleted: true)

        func listPlaybooks() async throws -> [PlaybookDocument] {
            listCalls += 1
            if failReadback, !saveCalls.isEmpty { throw DaemonError(message: "list unavailable") }
            return documents
        }

        func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument {
            if let saveError { throw saveError }
            saveCalls.append(document)
            let saved = savedResponse ?? document
            documents.removeAll { $0.name == saved.name }
            documents.append(storedAfterSave ?? saved)
            return saved
        }

        func savePlaybook(_ document: PlaybookDocument, expected: PlaybookDocument?) async throws -> PlaybookDocument {
            saveExpected.append(expected)
            return try await savePlaybook(document)
        }

        func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult {
            deleteCalls.append(name)
            documents.removeAll { $0.name == name }
            return deleteResult
        }

        func dryRun(playbook name: String, params: [String: String],
                    expected: PlaybookDocument?) async throws -> PlaybookDryRun {
            dryRunCalls.append((name, params))
            dryRunExpected.append(expected)
            if let dryRunError { throw dryRunError }
            return dryRunResult ?? PlaybookDryRun(playbook: name, steps: [])
        }

        func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult {
            runCalls.append(request)
            if let runError { throw runError }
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

    // MARK: - PM14-R2: save-as onto an existing name

    /// Saving the open playbook under a name that already exists asks about
    /// overwriting *that target*, not merely about keeping the source. Cancel
    /// writes nothing; confirming replaces only the target and keeps the source.
    @Test func saveAsOntoAnExistingNameAsksForExplicitOverwriteConsent() async {
        let service = FakeService()
        let source = doc("{\"name\":\"a\",\"description\":\"source\",\"steps\":[\"echo a\"]}")
        let target = doc("{\"name\":\"b\",\"description\":\"target\",\"steps\":[\"echo b\"]}")
        service.documents = [source, target]
        let store = await store(service)
        #expect(store.select(name: "a"))
        store.setName("b")
        store.requestSave()

        guard case .saveAsOverwrite(let from, let to, let targetDescription) = store.pending else {
            Issue.record("应当弹出另存覆盖确认，实际 \(String(describing: store.pending))")
            return
        }
        #expect(from == "a")
        #expect(to == "b")
        #expect(targetDescription == "target")
        let message = store.pending?.message ?? ""
        #expect(message.contains("b"), "必须点名目标剧本")
        #expect(message.contains("覆盖"), "必须说明覆盖后果")
        #expect(message.contains("a") && message.contains("保留"), "必须说明源剧本保留")
        #expect(service.saveCalls.isEmpty, "确认之前不得写入")

        // Cancel: both stored copies stay byte-identical.
        store.cancelPending()
        #expect(service.saveCalls.isEmpty)
        #expect(service.documents.first { $0.name == "a" } == source)
        #expect(service.documents.first { $0.name == "b" } == target)

        // Confirm: only b changes; a stays exactly as it was.
        store.requestSave()
        guard case .saveAsOverwrite = store.pending else {
            Issue.record("再次保存应仍询问覆盖目标")
            return
        }
        // A button click schedules the save, then SwiftUI dismisses the
        // dialog before the task gets a turn on the main actor.
        let window = PlaybooksWindow(workspace: Workspace(), store: store,
                                     coordinator: PlaybooksCoordinator())
        let prompt = try! #require(store.pending)
        let submission = window.confirm(prompt)
        window.promptBinding.wrappedValue = false
        await submission.value
        await window.confirm(prompt).value
        #expect(service.saveCalls.count == 1)
        let saved = try! #require(service.saveCalls.first)
        #expect(saved.name == "b")
        #expect(saved.detail == "source")
        #expect(saved.plainSteps == ["echo a"])
        #expect(service.documents.first { $0.name == "a" } == source, "源剧本必须保留")
        #expect(service.documents.first { $0.name == "b" }?.detail == "source")
        #expect(store.loadedName == "b")
        #expect(store.notice?.contains("保留") == true)
    }

    /// Saving under a free name stays the ordinary save-as with its own prompt.
    @Test func saveAsToAFreeNameKeepsTheRenamePrompt() async {
        let service = FakeService()
        let source = doc("{\"name\":\"a\",\"description\":\"source\",\"steps\":[\"echo a\"]}")
        service.documents = [source]
        let store = await store(service)
        #expect(store.select(name: "a"))
        store.setName("c")
        store.requestSave()
        #expect(store.pending == .renameKeepsOriginal(from: "a", to: "c"))
        await store.confirmPending()
        #expect(service.saveCalls.count == 1)
        #expect(service.documents.first { $0.name == "a" } == source)
        #expect(service.documents.contains { $0.name == "c" })
    }

    /// If the target changes again while the overwrite dialog is open, the
    /// confirmation does not carry over: the question is raised again for the
    /// new version, and only a fresh confirmation writes.
    @Test func aTargetChangedDuringOverwriteConfirmationIsAskedAboutAgain() async {
        let service = FakeService()
        let source = doc("{\"name\":\"a\",\"description\":\"source\",\"steps\":[\"echo a\"]}")
        let firstTarget = doc("{\"name\":\"b\",\"description\":\"v1\",\"steps\":[\"echo v1\"]}")
        service.documents = [source, firstTarget]
        let store = await store(service)
        #expect(store.select(name: "a"))
        store.setName("b")
        store.requestSave()
        guard case .saveAsOverwrite = store.pending else {
            Issue.record("应当询问覆盖")
            return
        }

        // Another client edits the target while the dialog is up.
        let secondTarget = doc("{\"name\":\"b\",\"description\":\"v2\",\"steps\":[\"echo v2\"]}")
        service.documents = [source, secondTarget]

        // Confirming the stale question must not overwrite the newer target.
        await store.confirmPending()
        #expect(service.saveCalls.isEmpty, "目标又变了，必须先重新确认")
        guard case .saveAsOverwrite(let from, let to, let description) = store.pending else {
            Issue.record("应当重新询问覆盖，实际 \(String(describing: store.pending))")
            return
        }
        #expect(from == "a")
        #expect(to == "b")
        #expect(description == "v2", "重新询问必须描述新版本目标")
        #expect(service.documents.first { $0.name == "b" } == secondTarget)

        // Cancelling the refreshed question still writes nothing.
        store.cancelPending()
        #expect(service.saveCalls.isEmpty)
        #expect(service.documents.first { $0.name == "b" } == secondTarget)

        // Asking again shows the current target; confirming this one writes once.
        store.requestSave()
        guard case .saveAsOverwrite(_, _, let currentDescription) = store.pending else {
            Issue.record("应再次询问覆盖")
            return
        }
        #expect(currentDescription == "v2")
        await store.confirmPending()
        #expect(service.saveCalls.count == 1)
        #expect(service.documents.first { $0.name == "a" } == source)
        #expect(service.documents.first { $0.name == "b" }?.detail == "source")
        #expect(store.pending == nil, "确认后不得循环追问")
    }

    /// Ordinary saves of the open playbook do not grow an overwrite prompt.
    @Test func aNormalEditSaveDoesNotAskForConfirmation() async {
        let service = FakeService()
        let original = doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")
        service.documents = [original]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setDetail("edited")
        store.requestSave()
        #expect(store.pending == nil)
        for _ in 0..<200 where service.saveCalls.isEmpty {
            await Task.yield()
        }
        #expect(service.saveCalls.count == 1)
        #expect(service.saveCalls.first?.detail == "edited")
        #expect(store.loadedName == "p")
        #expect(store.notice?.contains("已保存") == true)
    }

    @Test func theStoredVersionTracksReadbackAndNeverTheUnsavedDraft() async throws {
        let service = FakeService()
        let original = doc(#"{"name":"p","description":"original","steps":["echo hi"]}"#)
        let stored = doc(#"{"name":"p","description":"normalized","steps":["echo hi"]}"#)
        service.documents = [original]
        service.storedAfterSave = stored
        let store = await store(service)
        #expect(store.select(name: "p"))
        let originalVersion = try #require(store.storedVersion)
        let reordered = doc(#"{"steps":["echo hi"],"description":"original","name":"p"}"#)
        #expect(originalVersion == reordered.contentVersion)

        await store.runDryRun()
        #expect(store.previewIsCurrent)
        store.setDetail("draft before normalization")
        #expect(store.storedVersion == originalVersion)
        store.requestSave()
        await waitUntil { store.notice != nil }
        #expect(service.saveCalls.count == 1)
        #expect(store.draft?.original == stored)
        let savedVersion = try #require(store.storedVersion)
        #expect(savedVersion != originalVersion)
        #expect(savedVersion == stored.contentVersion)
        #expect(savedVersion != service.saveCalls.first?.contentVersion)
        #expect(!store.previewIsCurrent)
        #expect(service.runCalls.isEmpty)
    }

    @Test func aConfirmedNewSaveDisplaysItsReturnedVersionWhenTheListReadFails() async throws {
        let service = FakeService()
        service.failReadback = true
        let saved = doc(#"{"name":"new","description":"normalized","steps":["echo hi"]}"#)
        service.savedResponse = saved
        let store = await store(service)
        #expect(store.createNew())
        #expect(store.storedVersion == nil)
        store.setName("new")
        let firstStep = try #require(store.draft?.steps.first)
        store.setStepCommand(id: firstStep.id, value: "echo hi")
        store.requestSave()
        await waitUntil { store.notice != nil }

        let version = try #require(store.storedVersion)
        #expect(version == saved.contentVersion)
        #expect(store.documents == [saved])
        #expect(service.saveCalls.count == 1)
    }

    @Test func refreshingAChangedVersionInvalidatesAnOpenRunConfirmation() async throws {
        let service = FakeService()
        let original = doc(#"{"name":"p","description":"","steps":["echo hi"]}"#)
        let changed = doc(#"{"name":"p","description":"","steps":["echo changed"]}"#)
        service.documents = [original]
        let store = await store(service)
        #expect(store.select(name: "p"))
        try #require(store.draft?.isDirty == false)
        store.runHost = "server"
        await store.runDryRun()
        try #require(store.previewIsCurrent)
        store.requestRun()
        try #require(store.pending != nil)

        service.documents = [changed]
        await store.reload()
        #expect(store.storedVersion != nil)
        #expect(store.storedVersion == changed.contentVersion)
        #expect(store.draft?.original == original)
        #expect(!store.previewIsCurrent)
        #expect(store.pending == nil)
        await store.confirmRun()
        #expect(service.runCalls.isEmpty)
    }

    // MARK: - PM14-R3: YAML edits are draft state

    /// Editing YAML without applying it is unsaved work immediately: it
    /// invalidates the preview, blocks the run, prevents silent close/switch,
    /// and cancelling every prompt keeps the text.
    @Test func anUnappliedYAMLEditIsDirtyInvalidatesThePreviewAndBlocksRun() async {
        let service = FakeService()
        service.documents = [
            doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}"),
            doc("{\"name\":\"q\",\"description\":\"d\",\"steps\":[\"echo other\"]}"),
        ]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        store.runHost = "poc"
        #expect(store.runBlockedReason == nil)

        store.setEditorMode(.yaml)
        let text = store.yamlText.replacingOccurrences(of: "echo hi", with: "echo unsaved")
        #expect(text != store.yamlText)
        store.setYAMLText(text)

        #expect(store.hasUnsavedChanges)
        #expect(store.hasUnappliedYAMLChanges)
        #expect(store.previewIsCurrent == false, "YAML 改动必须立即作废旧预演")
        #expect(store.runBlockedReason != nil, "不得直接运行旧版本")
        #expect(store.previewNeedsSave)
        #expect(store.requestClose() == false)
        guard case .closeWithDraft = store.pending else {
            Issue.record("关闭窗口必须先询问")
            return
        }
        store.cancelPending()
        #expect(store.yamlText == text, "取消关闭保留 YAML 原文")

        // Switching asks and keeps the text when cancelled.
        #expect(store.select(name: "q") == false)
        guard case .discardDraft(let target) = store.pending else {
            Issue.record("切换必须询问是否放弃")
            return
        }
        #expect(target == "q")
        store.cancelPending()
        #expect(store.loadedName == "p")
        #expect(store.yamlText == text, "取消切换后 YAML 原文仍在")
        #expect(store.editorMode == .yaml)

        // Creating new asks as well.
        #expect(store.createNew() == false)
        guard case .discardDraft = store.pending else {
            Issue.record("新建必须先询问")
            return
        }
        store.cancelPending()
        #expect(store.yamlText == text)
        #expect(service.saveCalls.isEmpty, "全程零写入")
    }

    /// Switching between form and YAML without changing content is not an edit
    /// and must not mark the draft dirty or drop a valid preview.
    @Test func switchingEditorModesWithoutChangesIsNotDirty() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        #expect(store.previewIsCurrent)

        store.setEditorMode(.yaml)
        #expect(store.hasUnsavedChanges == false)
        #expect(store.hasUnappliedYAMLChanges == false)
        #expect(store.previewIsCurrent)
        store.setEditorMode(.form)
        #expect(store.hasUnsavedChanges == false)
        #expect(store.previewIsCurrent, "内容未变不应作废预演")
        #expect(service.saveCalls.isEmpty)
    }

    /// A syntax error keeps the YAML text and reports its line; nothing is
    /// applied and the draft stays on the old definition. Regenerating from the
    /// form asks first, cancels without loss, and confirms back to the baseline.
    @Test func aYAMLSyntaxErrorKeepsTextAndLineAndRegenerateAsksFirst() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setEditorMode(.yaml)
        let broken = "name: [unclosed\nsteps:\n  - echo hi\n"
        store.setYAMLText(broken)
        #expect(store.applyYAML(switchingToForm: true) == false)
        #expect(store.editorMode == .yaml, "解析失败不得离开 YAML")
        #expect(store.yamlText == broken, "原文必须保留")
        #expect(store.yamlError != nil)
        #expect(store.yamlErrorLine != nil, "语法错误必须带行号")
        #expect(store.draft?.document.plainSteps == ["echo hi"], "草案未被改写")
        #expect(store.hasUnsavedChanges)
        #expect(store.runBlockedReason?.contains("YAML") == true)
        #expect(service.saveCalls.isEmpty)

        store.requestRegenerateYAML()
        #expect(store.pending == .regenerateYAML)
        store.cancelPending()
        #expect(store.yamlText == broken, "取消重新生成保留原文")

        store.requestRegenerateYAML()
        await store.confirmPending()
        #expect(store.yamlText != broken)
        #expect(store.yamlText == store.yamlBaseline)
        #expect(store.yamlError == nil)
        #expect(store.yamlErrorLine == nil)
        #expect(store.hasUnappliedYAMLChanges == false)
        #expect(store.hasUnsavedChanges == false)
        #expect(service.saveCalls.isEmpty, "重新生成不写 daemon")
    }

    /// Applying valid YAML updates the draft and the baseline, keeps dirty
    /// state relative to the stored definition, and saving from YAML writes
    /// the parsed document and clears the dirty state.
    @Test func applyingAndSavingYAMLUpdatesTheDraftAndClearsDirtyState() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setEditorMode(.yaml)
        let text = store.yamlText.replacingOccurrences(of: "echo hi", with: "echo applied")
        store.setYAMLText(text)
        #expect(store.applyYAML(switchingToForm: true))
        #expect(store.editorMode == .form)
        #expect(store.draft?.document.plainSteps == ["echo applied"])
        #expect(store.hasUnappliedYAMLChanges == false)
        #expect(store.hasUnsavedChanges, "与已保存定义不同仍是未保存")
        #expect(store.previewIsCurrent == false)
        #expect(store.runBlockedReason != nil)

        store.setEditorMode(.yaml)
        store.requestSave()
        for _ in 0..<400 where service.saveCalls.isEmpty {
            await Task.yield()
        }
        #expect(service.saveCalls.count == 1)
        #expect(service.saveCalls.first?.plainSteps == ["echo applied"])
        await waitUntil { store.notice != nil }
        #expect(store.hasUnsavedChanges == false)
        #expect(store.hasUnappliedYAMLChanges == false)
        #expect(store.draft?.document.plainSteps == ["echo applied"])
        #expect(store.yamlText.contains("echo applied"))
    }

    /// A brand-new playbook stays a new draft after YAML is applied (it does
    /// not silently acquire a saved baseline).
    @Test func applyingYAMLOnANewDraftKeepsItUnsaved() async {
        let service = FakeService()
        let store = await store(service)
        #expect(store.createNew())
        store.setEditorMode(.yaml)
        store.setYAMLText("name: fresh\ndescription: d\nsteps:\n  - echo new\n")
        #expect(store.applyYAML(switchingToForm: true))
        #expect(store.draft?.original == nil)
        #expect(store.hasUnsavedChanges)
        #expect(service.saveCalls.isEmpty)
    }

    @Test func aliasesSurviveEditorSwitchesSaveReadbackAndGuardedRun() async throws {
        let service = FakeService()
        let store = await store(service)
        #expect(store.createNew())
        store.setEditorMode(.yaml)
        let text = """
        # keep this comment
        name: aliases
        description: sample
        x_common: &common "echo confirmed"
        x_other: &other "echo ignored"
        steps: [*common, *common]
        """
        store.setYAMLText(text)
        #expect(store.canSave)
        #expect(store.applyYAML(switchingToForm: true))
        for _ in 0..<3 {
            store.setEditorMode(.yaml)
            #expect(store.yamlText == text)
            #expect(!store.hasUnappliedYAMLChanges)
            store.setEditorMode(.form)
        }
        #expect(store.draft?.steps.map(\.command) == ["echo confirmed", "echo confirmed"])
        store.setEditorMode(.yaml)
        store.requestSave()
        await waitUntil { store.notice != nil }
        let saved = try #require(service.saveCalls.first)
        #expect(saved.raw["x_other"] == .string("echo ignored"))
        #expect(store.documents.first == saved)
        #expect(service.saveExpected == [nil])
        #expect(store.draft?.document == saved)
        #expect(store.yamlText == text)
        #expect(!store.hasUnsavedChanges)

        service.dryRunResult = PlaybookDryRun(playbook: "aliases", steps: (0..<2).map {
            PlaybookDryRunStep(step: $0, commandTemplate: "echo confirmed",
                               commandResolved: "echo confirmed", paramsUsed: [])
        })
        await store.runDryRun()
        #expect(service.dryRunExpected == [saved])
        #expect(store.previewIsCurrent)
        store.runHost = "isolated-loopback"
        store.requestRun()
        guard case .run(let plan) = store.pending else {
            Issue.record("应确认运行")
            return
        }
        #expect(plan.stepCount == 2)
        #expect(plan.expectedDocument.plainSteps == ["echo confirmed", "echo confirmed"])
        #expect(service.runCalls.isEmpty)
        await store.confirmRun()
        await store.confirmRun()
        #expect(service.runCalls.count == 1)
        #expect(service.runCalls.first?.expectedPlaybook == saved.raw)
    }

    @Test func unappliedOrStaleAliasSourceRetainsTheOriginalUntilConfirmed() async throws {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo previous\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setEditorMode(.yaml)
        let invalid = "name: p\nsteps: [*missing]\n"
        store.setYAMLText(invalid)
        store.requestSave()
        #expect(store.yamlText == invalid)
        #expect(store.yamlErrorLine == 2)
        #expect(store.requestClose() == false)
        store.cancelPending()
        #expect(service.saveCalls.isEmpty)

        let valid = "# local note\nname: p\ndescription: d\nsteps: [&cmd echo applied, *cmd]"
        store.setYAMLText(valid)
        #expect(store.applyYAML(switchingToForm: true))
        let id = try #require(store.draft?.steps.first?.id)
        store.setStepCommand(id: id, value: "echo form")
        store.setEditorMode(.yaml)
        #expect(store.yamlSourceDiverged)
        #expect(store.yamlText == valid)
        #expect(!store.canSave)
        #expect(!store.previewIsCurrent)
        let changed = valid.replacingOccurrences(of: "echo applied", with: "echo from YAML")
        store.setYAMLText(changed)
        #expect(!store.applyYAML(switchingToForm: true))
        #expect(store.pending == .replaceFormFromYAML)
        store.cancelPending()
        #expect(store.yamlText == changed)
        #expect(store.draft?.document.plainSteps == ["echo form", "echo applied"])
        let checkpoint = try #require(store.workDraft)
        let restored = await self.store(service)
        restored.restoreWorkDraft(checkpoint)
        #expect(restored.yamlSourceDiverged)
        #expect(restored.yamlText == changed)

        store.requestRegenerateYAML()
        #expect(store.pending == .regenerateYAML)
        store.cancelPending()
        #expect(store.yamlText == changed)
        store.requestRegenerateYAML()
        await store.confirmPending()
        #expect(store.yamlText != changed)
        #expect(store.yamlText.contains("echo form"))
        #expect(!store.yamlSourceDiverged)
        #expect(service.saveCalls.isEmpty)
    }

    // MARK: - PM14-R1: the confirmed definition is the one executed

    /// An external edit between the preview and the confirmation stops the run
    /// before a request is sent, and asks for a new reload/preview/confirm.
    @Test func aRunStopsWhenTheStoredPlaybookChangedBeforeConfirmation() async {
        let service = FakeService()
        let original = doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo old\"]}")
        service.documents = [original]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }

        let changed = doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo new\",\"echo new2\"]}")
        service.documents = [changed]
        await store.confirmPending()

        #expect(service.runCalls.isEmpty, "定义已变，不得发送运行请求")
        #expect(store.runResult == nil)
        #expect(store.runError?.contains("修改") == true)
        #expect(store.runError?.contains("重新") == true)
        #expect(store.previewIsCurrent == false, "旧预演必须作废")
        #expect(store.pending == nil)
        #expect(store.notice?.contains("重新") == true)
        #expect(store.documents.first { $0.name == "p" } == changed)
    }

    /// A deleted playbook is the same refusal, with a delete-specific message.
    @Test func aRunStopsWhenThePlaybookDisappearsBeforeConfirmation() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        service.documents = []
        await store.confirmPending()
        #expect(service.runCalls.isEmpty)
        #expect(store.runResult == nil)
        #expect(store.runError?.contains("不在") == true)
        #expect(store.previewIsCurrent == false)
        #expect(store.documents.isEmpty)
    }

    /// A parameter change while the run confirmation is open invalidates the
    /// plan; confirming the stale dialog sends nothing.
    @Test func aParameterChangeInvalidatesAnOpenRunConfirmation() async {
        let service = FakeService()
        service.documents = [doc("""
        {"name":"p","description":"d","steps":[],"advanced_steps":[
          {"command":"echo {{x}}","params":[{"name":"x","required":true}]}]}
        """)]
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setParamValue("x", "one")
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        store.setParamValue("x", "two")
        #expect(store.pending == nil, "旧确认必须随预演一起失效")
        #expect(store.runPlan == nil)
        await store.confirmPending()
        #expect(service.runCalls.isEmpty)
        #expect(store.runResult == nil)
    }

    /// The request carries the frozen fields and the exact expected definition
    /// tree; the JSON body keeps unknown camelCase keys untouched.
    @Test func aRunSendsFrozenFieldsAndTheExpectedDefinitionVerbatim() async {
        let service = FakeService()
        let document = doc("""
        {"name":"p","description":"d","steps":["echo hi"],"xVendorFlag":{"keep":true}}
        """)
        service.documents = [document]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.runForce = true
        store.runReason = "变更 42"
        store.runChangeID = "CHG-42"
        store.requestRun()
        guard case .run(let plan) = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        #expect(plan.expectedDocument == document)
        #expect(plan.documentFingerprint == document.raw.fingerprint)
        await store.confirmPending()
        #expect(service.runCalls.count == 1)
        let request = try! #require(service.runCalls.first)
        #expect(request.playbook == "p")
        #expect(request.host == "poc")
        #expect(request.force == true)
        #expect(request.reason == "变更 42")
        #expect(request.changeId == "CHG-42")
        #expect(request.expectedPlaybook == document.raw)
        let body = request.jsonBody
        #expect(body["playbook"] == .string("p"))
        #expect(body["change_id"] == .string("CHG-42"))
        #expect(body["force"] == .bool(true))
        #expect(body["expected_playbook"]?["xVendorFlag"] == .object(["keep": .bool(true)]),
                "原样树提交不得把未知键改成蛇形")
        #expect(store.runResult != nil)
        #expect(store.runPlan == nil)
    }

    /// A daemon that cannot verify `expected_playbook` is refused explicitly,
    /// both when the run is requested and if the capability disappears before
    /// the confirmation is answered.
    @Test func anOldDaemonWithoutTheRunGuardCannotRunSilently() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        service.supportsPlaybookRunGuard = false
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        #expect(store.dryRun != nil, "旧 daemon 仍可预演")
        store.runHost = "poc"
        #expect(store.runBlockedReason?.contains("playbooks.run_expected") == true)
        store.requestRun()
        #expect(store.pending == nil)
        #expect(store.notice?.contains("playbooks.run_expected") == true)
        #expect(service.runCalls.isEmpty)

        // Capability disappears between the confirmation dialog and the answer.
        service.supportsPlaybookRunGuard = true
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("能力存在时应当弹出确认")
            return
        }
        service.supportsPlaybookRunGuard = false
        await store.confirmPending()
        #expect(service.runCalls.isEmpty, "能力缺失时不得发送")
        #expect(store.runError?.contains("playbooks.run_expected") == true)
        #expect(store.runResult == nil)
        #expect(store.runPlan == nil)
    }

    /// A 409 from the daemon means the definition changed between the client's
    /// re-read and the daemon's own check: nothing ran, no retry, re-preview.
    @Test func aDaemon409DefinitionMismatchRequiresANewPreviewAndNeverRetries() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        service.runError = DaemonError(
            message: "playbook definition changed since the preview; reload, preview and confirm again",
            status: 409, kind: .response)
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        await store.confirmPending()
        #expect(service.runCalls.count == 1, "发出且只发出一次，不得自动重试")
        #expect(store.runResult == nil)
        #expect(store.runUncertain == false, "明确的 409 不是结果未知")
        #expect(store.runError?.contains("拒绝") == true)
        #expect(store.runError?.contains("重新") == true)
        #expect(store.previewIsCurrent == false)
        #expect(store.runPlan == nil)
        #expect(store.running == false)
        // Without a fresh preview the run button stays blocked.
        store.requestRun()
        #expect(store.pending == nil)
        #expect(service.runCalls.count == 1)
    }

    /// An approval refusal stays a refusal (not "result unknown"), and a lost
    /// reply still stops without resending (existing behaviour preserved).
    @Test func aRefusedRunIsNotReportedAsUnknown() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        service.runError = DaemonError(message: "command rejected by approver",
                                       status: 403, kind: .response)
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        await store.confirmPending()
        #expect(service.runCalls.count == 1)
        #expect(store.runUncertain == false)
        #expect(store.runError?.contains("审批未通过") == true)
        #expect(store.runResult == nil)
        #expect(store.running == false)
    }

    /// A daemon instance change while the run dialog is open clears it.
    @Test func anInstanceChangeWhileRunDialogIsOpenSendsNothing() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))
        await store.runDryRun()
        store.runHost = "poc"
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }
        store.bind(service, revision: UUID(), canWrite: true)
        #expect(store.pending == nil)
        #expect(store.runPlan == nil)
        #expect(store.draft == nil)
        await store.confirmPending()
        #expect(service.runCalls.isEmpty)
    }

    // MARK: - PM14-R1b: preview definition guard and compatibility matrix

    /// The preview sends the frozen document the user is looking at; unknown
    /// camelCase keys in it stay verbatim in the raw JSON body.
    @Test func aDryRunSendsTheFrozenExpectedDocumentAndKeepsKeysVerbatim() async {
        let service = FakeService()
        let original = doc("""
        {"name":"p","description":"d","steps":[],"advanced_steps":[
          {"command":"echo {{x}}","params":[{"name":"x","required":false}]}],
         "xVendorFlag":{"keep":true}}
        """)
        service.documents = [original]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo {{x}}",
                               commandResolved: "echo v", paramsUsed: ["x"]),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.setParamValue("x", "v")
        await store.runDryRun()
        #expect(service.dryRunCalls.count == 1)
        #expect(service.dryRunCalls.first?.0 == "p")
        #expect(service.dryRunCalls.first?.1 == ["x": "v"])
        #expect(service.dryRunExpected.count == 1)
        #expect(service.dryRunExpected.first! == original, "必须提交本地加载/编辑的冻结文档")
        #expect(store.dryRun != nil)
        #expect(store.previewIsCurrent)
        #expect(store.dryRunUnverified == false)
        #expect(store.dryRunError == nil)

        let request = PlaybookDryRunRequest(params: ["x": "v"], expectedPlaybook: original.raw)
        let body = request.jsonBody
        #expect(body["params"]?["x"] == .string("v"))
        #expect(body["expected_playbook"]?["xVendorFlag"] == .object(["keep": .bool(true)]),
                "原样树提交不得把未知键改成蛇形")
        #expect(body["expected_playbook"]?["advanced_steps"]?.arrayValue?.count == 1)
        // Empty params are omitted rather than sent as an empty map.
        #expect(PlaybookDryRunRequest(params: nil, expectedPlaybook: original.raw)
            .jsonBody["params"] == nil)
    }

    /// A 409 preview conflict invalidates the previous preview and any open
    /// run plan, keeps the draft text untouched, refreshes the list, and offers
    /// an explicit reload/re-preview recovery.
    @Test func a409PreviewConflictInvalidatesOldPreviewAndPreservesTheDraft() async {
        let service = FakeService()
        let original = doc("{\"name\":\"p\",\"description\":\"A\",\"steps\":[\"echo a\"]}")
        let changed = doc("{\"name\":\"p\",\"description\":\"B\",\"steps\":[\"echo b\"]}")
        service.documents = [original]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo a", commandResolved: "echo a",
                               paramsUsed: []),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.runHost = "poc"
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("应当弹出运行确认")
            return
        }

        // Another client replaced the definition; the daemon now refuses the
        // preview of the old local document with 409.
        service.documents = [changed]
        service.dryRunError = DaemonError(
            message: "playbook definition changed since it was loaded; reload and preview again",
            status: 409, kind: .response)
        await store.runDryRun()

        #expect(service.dryRunCalls.count == 2)
        #expect(service.dryRunExpected.last! == original)
        #expect(store.dryRun == nil, "冲突预演不得留下任何可运行结果")
        #expect(store.dryRunFingerprint == nil)
        #expect(store.previewIsCurrent == false)
        #expect(store.dryRunning == false)
        #expect(store.dryRunError?.contains("定义已变化") == true)
        #expect(store.dryRunError?.contains("daemon 拒绝了本次预演") == true)
        #expect(store.notice?.contains("重新载入") == true)
        #expect(store.pending == nil, "旧运行确认必须一并失效")
        #expect(store.runPlan == nil)
        #expect(store.draft?.document == original, "冲突不得覆盖用户正在看的草稿")
        #expect(store.loadedName == "p")
        #expect(store.documents.first == changed, "列表刷新到 daemon 当前定义")
        #expect(store.runBlockedReason != nil, "冲突后未重新预演不得运行")
        store.requestRun()
        #expect(store.pending == nil)
        #expect(service.runCalls.isEmpty, "冲突预演后零执行")

        // Recovery: reloading the listed definition and previewing it binds new
        // preview to the new document and makes run available again.
        service.dryRunError = nil
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo b", commandResolved: "echo b",
                               paramsUsed: []),
        ])
        #expect(store.select(name: "p"), "草稿干净时重新载入应直接载入新定义")
        #expect(store.draft?.document == changed)
        await store.runDryRun()
        #expect(service.dryRunExpected.last! == changed)
        #expect(store.previewIsCurrent)
        #expect(store.runBlockedReason == nil)
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("重新预演后应可运行")
            return
        }
    }

    /// Legacy daemon (neither guard): preview is allowed only as an explicit
    /// unverified degradation; it never becomes current and run stays blocked
    /// by the missing run guard.
    @Test func aLegacyDaemonDegradesPreviewExplicitlyAndRefusesRun() async {
        let service = FakeService()
        service.supportsPlaybookRunGuard = false
        service.supportsPlaybookDryRunGuard = false
        let original = doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")
        service.documents = [original]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo hi", commandResolved: "echo hi",
                               paramsUsed: []),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.runHost = "poc"
        await store.runDryRun()

        #expect(service.dryRunCalls.count == 1)
        #expect(service.dryRunExpected.first! == nil, "旧 daemon 请求不携带新字段")
        #expect(store.dryRun != nil, "降级仍返回只读结果供查看")
        #expect(store.dryRunUnverified)
        #expect(store.dryRunFingerprint == nil)
        #expect(store.previewIsCurrent == false, "未校验定义的结果绝不能标记为有效")
        #expect(store.dryRunError?.contains("playbooks.dry_run_expected") == true)
        #expect(store.previewGuardUnavailableReason?.contains("playbooks.dry_run_expected") == true)
        #expect(store.runBlockedReason?.contains("playbooks.run_expected") == true,
                "完全旧 daemon 的拒绝原因优先指出 run_expected")
        store.requestRun()
        #expect(store.pending == nil)
        #expect(store.notice?.contains("playbooks.run_expected") == true)
        #expect(service.runCalls.isEmpty, "旧 daemon 零执行")
        #expect(store.dryRunning == false)
    }

    /// Middle daemon (has only `playbooks.run_expected`): must not be mistaken
    /// for full protection. Preview stays explicitly unverified and run is
    /// refused with a dry-run capability reason.
    @Test func aRunOnlyMiddleDaemonIsRefusedWithDryRunCapabilityReason() async {
        let service = FakeService()
        service.supportsPlaybookRunGuard = true
        service.supportsPlaybookDryRunGuard = false
        let original = doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")
        service.documents = [original]
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo hi", commandResolved: "echo hi",
                               paramsUsed: []),
        ])
        let store = await store(service)
        #expect(store.select(name: "p"))
        store.runHost = "poc"
        await store.runDryRun()

        #expect(service.dryRunExpected.first! == nil)
        #expect(store.dryRun != nil)
        #expect(store.dryRunUnverified)
        #expect(store.previewIsCurrent == false)
        // The old run-guard mistake would accept this daemon; it must not.
        #expect(store.runBlockedReason?.contains("playbooks.dry_run_expected") == true)
        #expect(store.runBlockedReason?.contains("playbooks.run_expected") == false)
        store.requestRun()
        #expect(store.pending == nil)
        #expect(store.notice?.contains("playbooks.dry_run_expected") == true)
        #expect(service.runCalls.isEmpty, "中间版本 daemon 零执行")

        // Even if a plan existed before the capability disappeared, confirming
        // it sends nothing.
        store.cancelPending()
        service.supportsPlaybookDryRunGuard = true
        await store.runDryRun()
        #expect(store.previewIsCurrent)
        #expect(store.runBlockedReason == nil)
        store.requestRun()
        guard case .run = store.pending else {
            Issue.record("完整能力下应可弹出运行确认")
            return
        }
        service.supportsPlaybookDryRunGuard = false
        await store.confirmPending()
        #expect(service.runCalls.isEmpty, "确认时缺少预演校验能力不得发送")
        #expect(store.runError?.contains("playbooks.dry_run_expected") == true)
        #expect(store.notice?.contains("playbooks.dry_run_expected") == true)
        #expect(store.runPlan == nil)
    }

    /// Timeouts and lost replies surface accurately and never resend; a later
    /// retry can succeed. 409 conflicts are distinct from result-unknown.
    @Test func previewErrorsReportAccuratelyWithoutAutomaticRetry() async {
        let service = FakeService()
        service.documents = [doc("{\"name\":\"p\",\"description\":\"d\",\"steps\":[\"echo hi\"]}")]
        let store = await store(service)
        #expect(store.select(name: "p"))

        service.dryRunError = DaemonError(message: "request timed out", kind: .diagnostic)
        await store.runDryRun()
        #expect(service.dryRunCalls.count == 1, "失败不得自动重试")
        #expect(store.dryRun == nil)
        #expect(store.dryRunError?.contains("request timed out") == true)
        #expect(store.dryRunning == false)

        service.dryRunError = DaemonError(message: "连接在回复前中断", kind: .resultUnknown)
        await store.runDryRun()
        #expect(service.dryRunCalls.count == 2)
        #expect(store.dryRunError?.contains("结果待确认") == true)
        #expect(store.dryRun == nil)
        #expect(store.runUncertain == false, "预演不执行，不把结果标成运行未知")

        service.dryRunError = nil
        service.dryRunResult = PlaybookDryRun(playbook: "p", steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: "echo hi", commandResolved: "echo hi",
                               paramsUsed: []),
        ])
        await store.runDryRun()
        #expect(service.dryRunCalls.count == 3)
        #expect(store.dryRunError == nil)
        #expect(store.previewIsCurrent)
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
        func dryRun(playbook name: String, params: [String: String],
                    expected: PlaybookDocument?) async throws -> PlaybookDryRun {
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
    @Test func theMenuKeepsItsLocalizedTitleAndShortcut() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let commands = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Views/ConsoleCommands.swift"),
                                  encoding: .utf8)
        #expect(commands.contains(#"Button(L("剧本…")) { actions?.openPlaybooks() }"#))
        #expect(commands.contains(#".keyboardShortcut("p", modifiers: [.command, .option])"#))
        #expect(commands.contains(#".accessibilityIdentifier("menu-open-playbooks")"#))
        #expect(commands.contains("CommandMenu(L(\"工具\"))"), "入口属于「工具」菜单")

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

    @Test func theHistoryAlwaysOffersTheCurrentServicesEditor() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(contentsOf: root.appending(path: "Sources/Agent2SSHNative/Views/SharedJobsView.swift"),
                                encoding: .utf8)
        let editorButton = try #require(source.range(of: #"Button(L("管理剧本…")"#))
        let historyList = try #require(source.range(of: "@ViewBuilder private var historyList"))
        let action = String(source[editorButton.lowerBound..<historyList.lowerBound])
        #expect(action.contains("workspace.playbooks.launch()"))
        #expect(action.contains(#".accessibilityIdentifier("playbook-run-history-editor")"#))
        #expect(source.contains(#".accessibilityIdentifier("playbook-run-history-empty")"#))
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

/// PM14-R4: dry-run request identity and wait-state lifecycle.
///
/// A controllable service suspends every preview until the test resumes it, so
/// "the old response arrives late", "two requests return out of order" and
/// "the old cleanup must not clear the new wait state" are deterministic
/// ordering assertions rather than timing races.
@Suite @MainActor struct PM14DryRunLifecycleTests {
    @MainActor
    private final class ControlledDryRunService: PlaybookService {
        var documents: [PlaybookDocument]
        var pending: [CheckedContinuation<PlaybookDryRun, any Error>] = []
        var dryRunExpected: [PlaybookDocument?] = []

        init(_ documents: [PlaybookDocument]) { self.documents = documents }

        func listPlaybooks() async throws -> [PlaybookDocument] { documents }
        func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument { document }
        func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult {
            PlaybookDeleteResult(deleted: true)
        }
        func dryRun(playbook name: String, params: [String: String],
                    expected: PlaybookDocument?) async throws -> PlaybookDryRun {
            dryRunExpected.append(expected)
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(continuation)
            }
        }
        func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult {
            PlaybookRunResult(playbook: request.playbook, host: request.host,
                              stepsCompleted: [], success: true, totalDurationMs: 1)
        }

        func resume(_ index: Int, with result: PlaybookDryRun) {
            pending[index].resume(returning: result)
        }

        func fail(_ index: Int, with error: any Error) {
            pending[index].resume(throwing: error)
        }
    }

    private func doc(_ json: String) -> PlaybookDocument {
        PlaybookDocument(raw: try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
    }

    private var playbookP: PlaybookDocument {
        doc("""
        {"name":"p","description":"d","steps":[],"advanced_steps":[
          {"command":"echo {{x}}","params":[{"name":"x","required":false}]}]}
        """)
    }

    private var playbookQ: PlaybookDocument {
        doc("""
        {"name":"q","description":"d","steps":["echo q"]}
        """)
    }

    private func dry(_ name: String, _ command: String) -> PlaybookDryRun {
        PlaybookDryRun(playbook: name, steps: [
            PlaybookDryRunStep(step: 0, commandTemplate: command,
                               commandResolved: command, paramsUsed: []),
        ])
    }

    private func makeStore(_ service: ControlledDryRunService) async -> PlaybookStore {
        let store = PlaybookStore()
        store.bind(service, revision: UUID(), canWrite: true)
        await store.reload()
        return store
    }

    private func waitForCalls(_ service: ControlledDryRunService, _ count: Int) async {
        for _ in 0..<2000 where service.pending.count < count {
            await Task.yield()
        }
        #expect(service.pending.count >= count, "等待预演请求启动超时")
    }

    /// 1. Changing a parameter while the preview is in flight releases the wait
    /// state immediately and discards the stale response; a retry works.
    @Test func changingAParameterDuringPreviewReleasesTheWaitState() async {
        let service = ControlledDryRunService([playbookP])
        let store = await makeStore(service)
        #expect(store.select(name: "p"))
        let first = Task { await store.runDryRun() }
        await waitForCalls(service, 1)
        #expect(store.dryRunning)

        store.setParamValue("x", "first")
        #expect(store.dryRunning == false, "参数变化必须立即释放等待状态")
        service.resume(0, with: dry("p", "echo first"))
        await first.value
        #expect(store.dryRun == nil, "旧请求的响应不得被接受")
        #expect(store.previewIsCurrent == false)
        #expect(store.dryRunning == false)

        let retry = Task { await store.runDryRun() }
        await waitForCalls(service, 2)
        #expect(store.dryRunning)
        service.resume(1, with: dry("p", "echo first"))
        await retry.value
        #expect(store.dryRunning == false)
        #expect(store.dryRun == dry("p", "echo first"))
        #expect(store.previewIsCurrent)
    }

    /// 2. Editing a step while the preview is in flight releases the wait state
    /// and the old response is discarded.
    @Test func editingAStepDuringPreviewReleasesTheWaitState() async {
        let service = ControlledDryRunService([playbookP])
        let store = await makeStore(service)
        #expect(store.select(name: "p"))
        let request = Task { await store.runDryRun() }
        await waitForCalls(service, 1)
        #expect(store.dryRunning)

        store.setStepCommand(id: store.draft!.steps[0].id, value: "echo {{x}} edited")
        #expect(store.dryRunning == false)
        #expect(store.hasUnsavedChanges)
        service.resume(0, with: dry("p", "echo {{x}}"))
        await request.value
        #expect(store.dryRun == nil)
        #expect(store.previewIsCurrent == false)
        #expect(store.dryRunning == false)
    }

    /// 3. Switching playbooks while the preview is in flight releases the wait
    /// state; the old response cannot appear under the newly selected playbook.
    @Test func switchingPlaybooksDuringPreviewReleasesTheWaitState() async {
        let service = ControlledDryRunService([playbookP, playbookQ])
        let store = await makeStore(service)
        #expect(store.select(name: "p"))
        let request = Task { await store.runDryRun() }
        await waitForCalls(service, 1)
        #expect(store.dryRunning)

        #expect(store.select(name: "q"))
        #expect(store.loadedName == "q")
        #expect(store.dryRunning == false)
        service.resume(0, with: dry("p", "echo {{x}}"))
        await request.value
        #expect(store.dryRun == nil, "旧剧本的预演不得落到新剧本上")
        #expect(store.previewIsCurrent == false)
        #expect(store.draft?.name == "q")
    }

    /// 4. Out-of-order responses: a newer request's result is accepted, an
    /// older one arriving later neither overwrites it nor ends the newer wait.
    @Test func outOfOrderResponsesNeverOverwriteOrClearTheNewerRequest() async {
        // (a) Older request answers after the newer one already finished.
        let serviceA = ControlledDryRunService([playbookP])
        let storeA = await makeStore(serviceA)
        #expect(storeA.select(name: "p"))
        let first = Task { await storeA.runDryRun() }
        await waitForCalls(serviceA, 1)
        let second = Task { await storeA.runDryRun() }
        await waitForCalls(serviceA, 2)
        #expect(storeA.dryRunning)

        serviceA.resume(1, with: dry("p", "newer"))
        await second.value
        #expect(storeA.dryRunning == false)
        #expect(storeA.dryRun == dry("p", "newer"))
        #expect(storeA.previewIsCurrent)

        serviceA.resume(0, with: dry("p", "older"))
        await first.value
        #expect(storeA.dryRun == dry("p", "newer"), "旧响应不得覆盖新结果")
        #expect(storeA.previewIsCurrent)
        #expect(storeA.dryRunError == nil)
        #expect(storeA.dryRunning == false)

        // (b) Older responses (success and error) arrive while a newer request
        // is still pending: neither may change the result or end the wait.
        let serviceB = ControlledDryRunService([playbookP])
        let storeB = await makeStore(serviceB)
        #expect(storeB.select(name: "p"))
        let a = Task { await storeB.runDryRun() }
        await waitForCalls(serviceB, 1)
        let b = Task { await storeB.runDryRun() }
        await waitForCalls(serviceB, 2)
        #expect(storeB.dryRunning)

        serviceB.resume(0, with: dry("p", "stale-success"))
        await a.value
        #expect(storeB.dryRunning, "旧响应不得提前结束新请求的等待状态")
        #expect(storeB.dryRun == nil)
        #expect(storeB.previewIsCurrent == false)

        let c = Task { await storeB.runDryRun() }
        await waitForCalls(serviceB, 3)
        serviceB.fail(1, with: DaemonError(message: "stale failure", kind: .diagnostic))
        await b.value
        #expect(storeB.dryRunning, "旧请求的错误清理不得结束新请求的等待状态")
        #expect(storeB.dryRunError == nil)
        #expect(storeB.dryRun == nil)

        serviceB.resume(2, with: dry("p", "newest"))
        await c.value
        #expect(storeB.dryRunning == false)
        #expect(storeB.dryRun == dry("p", "newest"))
        #expect(storeB.dryRunError == nil)
        #expect(storeB.previewIsCurrent)
    }

    /// 5. A failed preview clears the wait state and error, and a retry works.
    @Test func aFailedPreviewCanBeRetried() async {
        let service = ControlledDryRunService([playbookP])
        let store = await makeStore(service)
        #expect(store.select(name: "p"))
        let first = Task { await store.runDryRun() }
        await waitForCalls(service, 1)
        service.fail(0, with: DaemonError(message: "boom", kind: .diagnostic))
        await first.value
        #expect(store.dryRunning == false)
        #expect(store.dryRun == nil)
        #expect(store.dryRunError?.contains("boom") == true)
        #expect(store.previewIsCurrent == false)

        let retry = Task { await store.runDryRun() }
        await waitForCalls(service, 2)
        #expect(store.dryRunning)
        #expect(store.dryRunError == nil)
        service.resume(1, with: dry("p", "echo ok"))
        await retry.value
        #expect(store.dryRunning == false)
        #expect(store.dryRunError == nil)
        #expect(store.dryRun == dry("p", "echo ok"))
        #expect(store.previewIsCurrent)
    }

    /// 6. A late response from the old daemon instance is dropped and does not
    /// disturb a request made on the new instance.
    @Test func aLateResponseFromTheOldInstanceDoesNotTouchTheNewInstance() async {
        let service = ControlledDryRunService([playbookP])
        let store = await makeStore(service)
        #expect(store.select(name: "p"))
        let old = Task { await store.runDryRun() }
        await waitForCalls(service, 1)
        #expect(store.dryRunning)

        store.bind(service, revision: UUID(), canWrite: true)
        #expect(store.dryRunning == false)
        #expect(store.draft == nil)
        #expect(store.dryRun == nil)
        await store.reload()
        #expect(store.select(name: "p"))

        let fresh = Task { await store.runDryRun() }
        await waitForCalls(service, 2)
        #expect(store.dryRunning)

        service.resume(0, with: dry("p", "old-instance"))
        await old.value
        #expect(store.dryRunning, "旧实例回复迟到不得结束新实例请求的等待")
        #expect(store.dryRun == nil)
        #expect(store.previewIsCurrent == false)

        service.resume(1, with: dry("p", "new-instance"))
        await fresh.value
        #expect(store.dryRunning == false)
        #expect(store.dryRun == dry("p", "new-instance"))
        #expect(store.previewIsCurrent)
    }
}
