import Foundation
import Observation

/// PM14: the playbook window's state.
///
/// Three invariants drive every decision here, and each of them exists because
/// the alternative is a silent wrong action:
///
/// 1. **The daemon is the source of truth.** Every write is followed by a re-read
///    of `GET /playbooks`, and the list the UI shows is what that read returned —
///    never the document that was sent. `POST /playbooks` normalises (trims, fills
///    a default description, sorts), so echoing the request would show fields that
///    are not stored.
/// 2. **A draft is never discarded by anything but the user.** Switching playbooks,
///    closing the window, an external edit, a daemon restart — each of them asks,
///    and each of them can be cancelled with zero writes.
/// 3. **A preview or a run is bound to the exact document it was made from.**
///    Editing a command, changing a parameter, picking another host, reloading,
///    or a daemon instance change invalidates it. A stale answer can therefore
///    never be presented as covering the current draft.
@MainActor @Observable
final class PlaybookStore {
    @ObservationIgnored private weak var workRecovery: WorkRecovery?

    func attachWorkRecovery(_ recovery: WorkRecovery) {
        workRecovery = recovery
        recovery.observe(.playbook) { [weak self] in self?.workDraft.map(WorkRecoveryRecord.Payload.playbook) }
    }

    var workDraft: PlaybookWorkDraft? {
        guard let draft, hasDraftToDiscard else { return nil }
        return PlaybookWorkDraft(draft: draft, loadedName: loadedName, yamlMode: editorMode == .yaml,
                                 yamlText: yamlText, yamlBaseline: yamlBaseline,
                                 yamlError: yamlError, yamlErrorLine: yamlErrorLine,
                                 yamlSourceDocument: yamlSourceDocument)
    }

    func restoreWorkDraft(_ restored: PlaybookWorkDraft) {
        draft = restored.draft
        loadedName = restored.loadedName
        editorMode = restored.yamlMode ? .yaml : .form
        yamlText = restored.yamlText
        yamlBaseline = restored.yamlBaseline
        yamlSourceDocument = restored.yamlSourceDocument
        yamlError = restored.yamlError
        yamlErrorLine = restored.yamlErrorLine
        pending = nil
        pendingTargetFingerprint = nil
        paramValues = [:]
        runHost = nil
        runForce = false
        runReason = ""
        runChangeID = ""
        runResult = nil
        runError = nil
        runUncertain = false
        invalidatePreview(clearResult: true)
    }

    // MARK: - Identity

    @ObservationIgnored private var service: (any PlaybookService)?
    /// The daemon instance this store is bound to. A change invalidates every
    /// pending confirmation, preview and in-flight write.
    private(set) var revision: UUID?
    /// `playbooks.write`. Without it the list, the preview and the run stay
    /// available; editing, saving and deleting are hidden.
    private(set) var canWrite = false

    // MARK: - List

    private(set) var documents: [PlaybookDocument] = []
    private(set) var loading = false
    private(set) var listError: String?
    /// The list could not be read at all, as opposed to being empty.
    private(set) var listFailed = false
    var searchText = ""
    var tagFilter: String?
    var paletteFocus: PlaybookPaletteFocus?

    var tags: [String] {
        Array(Set(documents.flatMap(\.tags))).sorted()
    }

    var visibleDocuments: [PlaybookDocument] {
        let words = searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
        return documents.filter { document in
            if let tagFilter, !document.tags.contains(tagFilter) { return false }
            guard !words.isEmpty else { return true }
            let fields = [document.name, document.detail] + document.tags
            return words.allSatisfy { word in
                fields.contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
    }

    // MARK: - Editing

    private(set) var draft: PlaybookDraft?
    /// The name the draft was loaded under. Differs from `draft.name` after a
    /// rename, which is how "save as" is detected.
    private(set) var loadedName: String?

    /// The selected playbook in the most recent service response.
    var storedCopyOfOpenPlaybook: PlaybookDocument? {
        guard let loadedName else { return nil }
        return documents.first { $0.name == loadedName }
    }

    var storedVersion: String? {
        storedCopyOfOpenPlaybook?.contentVersion
    }

    /// Form or YAML. Switching modes never drops what the other mode holds.
    var editorMode: PlaybookEditorMode = .form
    /// The YAML editor's text. Authoritative while `.yaml` is active.
    private(set) var yamlText = ""
    /// The YAML text at the moment the YAML view and the form last agreed.
    ///
    /// While `.yaml` is active, `yamlText != yamlBaseline` is an **unapplied
    /// YAML edit**: it is unsaved work, it invalidates the preview and the run
    /// plan, and it must be protected exactly like a dirty form draft.
    private(set) var yamlBaseline = ""
    /// The form definition last applied from user-authored YAML. A later form
    /// edit or daemon normalization can make the source diverge from the draft.
    private var yamlSourceDocument: PlaybookDocument?

    var yamlSourceDiverged: Bool {
        guard let yamlSourceDocument else { return false }
        return yamlSourceDocument != draft?.document
    }
    /// Why the YAML text could not be applied to the draft. The text stays as the
    /// user typed it; nothing is overwritten.
    private(set) var yamlError: String?
    /// A YAML error that has a position, for the line to be highlighted.
    private(set) var yamlErrorLine: Int?

    /// The last save/delete/run outcome shown to the user.
    private(set) var notice: String?
    private(set) var noticeIsError = false
    private(set) var busy = false

    // MARK: - Pending questions

    /// What the window is waiting for an answer on. One at a time: a second
    /// question while the first is open would let the answers be applied to the
    /// wrong target.
    private(set) var pending: PlaybookPrompt?

    enum PlaybookPrompt: Equatable, Identifiable {
        /// Switching away from an unsaved draft.
        case discardDraft(target: String)
        /// Closing the window with an unsaved draft.
        case closeWithDraft(name: String)
        /// Saving over an existing playbook with the same name.
        case overwrite(name: String)
        /// Deleting a playbook.
        case delete(name: String)
        /// Renaming to a free name would leave the old playbook behind.
        case renameKeepsOriginal(from: String, to: String)
        /// Saving under a new name that already exists: overwriting the target
        /// needs its own explicit consent.
        case saveAsOverwrite(from: String, to: String, targetDescription: String)
        /// Regenerating YAML from the form would discard previously authored text.
        case regenerateYAML
        /// Applying edits to older YAML would replace a more recent form draft.
        case replaceFormFromYAML
        /// The daemon's copy changed since it was loaded.
        case conflict(name: String, storedDescription: String)
        /// Confirming a run of the frozen plan.
        case run(PlaybookRunPlan)

        var id: String {
            switch self {
            case .discardDraft(let target): "discard-\(target)"
            case .closeWithDraft(let name): "close-\(name)"
            case .overwrite(let name): "overwrite-\(name)"
            case .delete(let name): "delete-\(name)"
            case .renameKeepsOriginal(let from, let to): "rename-\(from)-\(to)"
            case .saveAsOverwrite(let from, let to, _): "save-as-overwrite-\(from)-\(to)"
            case .regenerateYAML: "regenerate-yaml"
            case .replaceFormFromYAML: "replace-form-from-yaml"
            case .conflict(let name, _): "conflict-\(name)"
            case .run(let plan): "run-\(plan.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .discardDraft(let target): L("放弃未保存的修改并切换到「\(target)」？")
            case .closeWithDraft(let name): L("「\(name)」有未保存的修改")
            case .overwrite(let name): L("覆盖已有剧本「\(name)」？")
            case .delete(let name): L("删除剧本「\(name)」？")
            case .renameKeepsOriginal(let from, let to): L("「\(from)」改名后如何处理原剧本？")
            case .saveAsOverwrite(_, let to, _): L("另存为「\(to)」会覆盖已有剧本")
            case .regenerateYAML: L("替换当前 YAML 原文？")
            case .replaceFormFromYAML: L("用 YAML 替换当前表单？")
            case .conflict(let name, _): L("「\(name)」已被其他客户端修改")
            case .run: L("确认在目标主机运行剧本？")
            }
        }

        var message: String {
            switch self {
            case .discardDraft:
                L("当前编辑内容还没有保存。继续会丢弃这些修改，不会写入任何内容。")
            case .closeWithDraft(let name):
                L("关闭窗口会丢弃对「\(name)」的未保存修改。不会写入任何内容。")
            case .overwrite(let name):
                L("daemon 会用这次提交整体替换「\(name)」。同名保存是覆盖，不是合并；原剧本的其他字段会被这次编辑的内容取代。")
            case .delete(let name):
                L("删除后无法从本窗口恢复。daemon 返回 deleted=true 才代表确实删除了一条记录。")
            case .renameKeepsOriginal(let from, let to):
                L("保存为「\(to)」不会删除原来的「\(from)」。如果需要，请在新剧本保存成功后单独删除它。")
            case .saveAsOverwrite(let from, let to, let targetDescription):
                L("daemon 上已经存在名为「\(to)」的剧本\(targetDescription.isEmpty ? "" : L("（当前描述：\(targetDescription)）"))。\n继续保存会用当前编辑内容整体替换它：这是覆盖，不是合并，它原有的步骤和字段会被取代。\n原剧本「\(from)」会保留，不会被修改或删除。\n取消则不会写入任何内容，草稿和原文都会保留。")
            case .regenerateYAML:
                L("重新生成会用当前表单替换 YAML 原文，丢弃原文中的注释、锚点和别名。此操作只修改编辑器。")
            case .replaceFormFromYAML:
                L("表单已与这份 YAML 原文不同。继续会用 YAML 展开的内容替换当前表单草稿。此操作只修改编辑器。")
            case .conflict(let name, let stored):
                L("daemon 上的「\(name)」已经不是你打开时的那一份了。\n当前服务端描述：\(stored)\n\n继续保存会用你的草稿覆盖它。取消则保留草稿，不会写入。")
            case .run(let plan):
                plan.confirmationText
            }
        }

        /// The answer that does nothing, for the destructive prompts.
        var cancelTitle: String { L("取消") }
    }

    // MARK: - Dry run

    /// Values the user typed for the playbook's parameters, by name.
    private(set) var paramValues: [String: String] = [:]
    private(set) var dryRun: PlaybookDryRun?
    private(set) var dryRunning = false
    private(set) var dryRunError: String?
    /// The fingerprint of everything the current preview was made from. Nil when
    /// there is no preview.
    private(set) var dryRunFingerprint: String?
    /// True when the preview was accepted in the explicit degraded mode: the
    /// daemon lacks `playbooks.dry_run_expected`, so its result was never
    /// verified against the definition the client loaded. Such a result is
    /// shown only with a warning and can never satisfy `previewIsCurrent` or
    /// unlock a run.
    private(set) var dryRunUnverified = false

    // MARK: - Run

    /// The target of the next run. Only real SSH hosts: a playbook runs over SSH,
    /// so `local`, a named local environment, a container or a PTY is not a legal
    /// target and is refused rather than silently coerced.
    var runHost: String?
    var runForce = false
    var runReason = ""
    var runChangeID = ""
    /// The frozen plan waiting for confirmation.
    private(set) var runPlan: PlaybookRunPlan?
    private(set) var running = false
    private(set) var runResult: PlaybookRunResult?
    private(set) var runError: String?
    /// A write whose reply never arrived. The UI offers a re-read, never a retry.
    private(set) var runUncertain = false

    /// The fingerprint of the existing playbook the user was asked about when
    /// the current overwrite prompt was raised. Confirming overwrites only
    /// that version; if the target changed again in the meantime, the conflict
    /// question is asked again with the new copy instead of writing blind.
    @ObservationIgnored private var pendingTargetFingerprint: String?

    // MARK: - Instance

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var listTask: Task<Void, Never>?
    /// Identity of the one dry-run request allowed to write `dryRun` and
    /// `dryRunning`. Any edit, parameter change, selection or instance change
    /// releases it; a late response holding an old id is ignored and can never
    /// clear a newer request's wait state.
    @ObservationIgnored private var dryRunSequence = 0
    @ObservationIgnored private var activeDryRunRequest: Int?

    func bind(_ service: (any PlaybookService)?, revision: UUID?, canWrite: Bool) {
        let changed = self.revision != revision
        self.service = service
        self.revision = revision
        self.canWrite = canWrite
        if changed {
            if let workDraft {
                workRecovery?.checkpoint(.playbook(workDraft), kind: .playbook)
                workRecovery?.park(.playbook)
            }
            generation = UUID()
            listTask?.cancel()
            resetForNewInstance()
        }
    }

    /// Everything that belonged to the previous daemon instance.
    private func resetForNewInstance() {
        documents = []
        loading = false
        listError = nil
        listFailed = false
        draft = nil
        loadedName = nil
        yamlText = ""
        yamlBaseline = ""
        yamlSourceDocument = nil
        yamlError = nil
        yamlErrorLine = nil
        pending = nil
        pendingTargetFingerprint = nil
        busy = false
        paramValues = [:]
        dryRunSequence += 1
        activeDryRunRequest = nil
        dryRun = nil
        dryRunning = false
        dryRunError = nil
        dryRunFingerprint = nil
        dryRunUnverified = false
        runPlan = nil
        running = false
        runResult = nil
        runError = nil
        runUncertain = false
        notice = L("daemon 实例已变化，之前打开的内容和确认都已失效。")
        noticeIsError = false
    }

    // MARK: - Reading

    func reload() async {
        guard let service, let revision else {
            listFailed = true
            listError = L("本地服务不可用。")
            return
        }
        let expected = generation
        loading = true
        listError = nil
        listFailed = false
        do {
            let rows = try await service.listPlaybooks()
            guard expected == generation, self.revision == revision else { return }
            documents = rows
            loading = false
            if let original = draft?.original, storedCopyOfOpenPlaybook != original {
                invalidatePreview(clearResult: false)
            }
            // A draft whose playbook disappeared from the server is not
            // re-created here: the list is the fact, and the draft says so.
            if let loadedName, !rows.contains(where: { $0.name == loadedName }),
               draft?.original != nil {
                notice = L("「\(loadedName)」已不在 daemon 的列表中（可能被其他客户端删除）。草稿保留，保存会重新创建它。")
                noticeIsError = false
            }
        } catch {
            guard expected == generation else { return }
            loading = false
            listFailed = true
            listError = Self.describe(error)
            documents = []
        }
    }

    // MARK: - Selection

    /// Open a playbook from the list.
    ///
    /// Returns false when a draft is in the way and the user has to answer first;
    /// the question is parked in `pending`.
    @discardableResult
    func select(name: String) -> Bool {
        guard let document = documents.first(where: { $0.name == name }) else { return false }
        if loadedName == name, draft?.original == document { return true }
        if hasDraftToDiscard {
            if loadedName == name, hasUnsavedChanges { return true }
            pending = .discardDraft(target: name)
            return false
        }
        load(document)
        return true
    }

    func applyPaletteNavigation(_ section: RemotePaletteRequest.PlaybookSection, name: String?) -> Bool {
        guard !busy, !running, !dryRunning, pending == nil, runPlan == nil else { return false }
        if let name {
            if hasDraftToDiscard {
                guard loadedName == name else { return false }
            } else {
                guard select(name: name) else { return false }
            }
            if !visibleDocuments.contains(where: { $0.name == name }) {
                searchText = ""
                tagFilter = nil
            }
        } else if section == .edit, draft == nil {
            guard createNew() else { return false }
        }
        paletteFocus = PlaybookPaletteFocus(section: section)
        return true
    }

    private func load(_ document: PlaybookDocument) {
        draft = PlaybookDraft(document: document, preservingFields: true)
        yamlSourceDocument = nil
        loadedName = document.name
        editorMode = .form
        yamlError = nil
        yamlErrorLine = nil
        paramValues = [:]
        invalidatePreview(clearResult: true)
        runResult = nil
        runError = nil
        runUncertain = false
        notice = nil
        refreshYAMLFromDraft()
    }

    /// Start a new, unsaved playbook.
    @discardableResult
    func createNew() -> Bool {
        if hasDraftToDiscard {
            pending = .discardDraft(target: L("新建剧本"))
            return false
        }
        startNew()
        return true
    }

    private func startNew() {
        var fresh = PlaybookDraft()
        fresh.name = ""
        fresh.stepDrafts = [PlaybookStepDraft()]
        draft = fresh
        yamlSourceDocument = nil
        loadedName = nil
        editorMode = .form
        yamlError = nil
        yamlErrorLine = nil
        paramValues = [:]
        invalidatePreview(clearResult: true)
        runResult = nil
        runError = nil
        runUncertain = false
        notice = nil
        refreshYAMLFromDraft()
    }

    /// Whether the YAML editor holds text that has not been applied to the
    /// form. This is a real draft state: it makes the window dirty, blocks
    /// preview/run and forces the close/switch protection to ask.
    var hasUnappliedYAMLChanges: Bool {
        editorMode == .yaml && draft != nil && !yamlText.utf8.elementsEqual(yamlBaseline.utf8)
    }

    /// Anything unsaved: a dirty form draft or unapplied YAML text.
    var hasUnsavedChanges: Bool { (draft?.isDirty ?? false) || hasUnappliedYAMLChanges }

    private var hasDraftToDiscard: Bool { hasUnsavedChanges || yamlSourceDocument != nil }

    var yamlEditorShowsOlderSource: Bool { editorMode == .yaml && yamlSourceDiverged }

    var hasYAMLSource: Bool { yamlSourceDocument != nil }

    var currentName: String { draft?.name ?? loadedName ?? "" }

    /// Whether the draft's name differs from the name it was loaded under.
    var isRename: Bool {
        guard let loadedName else { return false }
        return draft?.name != loadedName
    }

    // MARK: - Draft mutation

    func setName(_ value: String) {
        guard draft != nil else { return }
        draft?.name = value
        draftChanged()
    }

    func setDetail(_ value: String) {
        draft?.detail = value
        draftChanged()
    }

    func setTags(_ value: String) {
        draft?.tagsText = value
        draftChanged()
    }

    func setRiskOverride(_ value: PlaybookRiskOverride?) {
        draft?.riskOverride = value
        if value != nil { draft?.unrecognisedRiskOverride = nil }
        draftChanged()
    }

    func setStepCommand(id: UUID, value: String) {
        guard var draft else { return }
        var steps = draft.steps
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[index].command = value
        draft.stepDrafts = steps
        self.draft = draft
        draftChanged()
    }

    func setStepDetail(id: UUID, value: String) {
        guard var draft else { return }
        var steps = draft.steps
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
        if !value.isEmpty { draft.promoteToAdvanced() }
        var promoted = draft.steps
        guard let target = promoted.firstIndex(where: { $0.id == id }) else { return }
        promoted[target].detail = value
        draft.stepDrafts = promoted
        self.draft = draft
        draftChanged()
    }

    var supportsRuntimeVariables: Bool { service?.supportsPlaybookRuntimeVariables == true }

    func setCaptureStdout(id: UUID, value: String) {
        guard supportsRuntimeVariables, var draft else { return }
        if !value.isEmpty { draft.promoteToAdvanced() }
        var steps = draft.steps
        guard let target = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[target].extra["capture_stdout_as"] = value.isEmpty ? nil : .string(value)
        draft.stepDrafts = steps
        self.draft = draft
        draftChanged()
    }

    func addStep() {
        guard let draft else { return }
        var next = draft
        next.addStep()
        self.draft = next
        draftChanged()
    }

    func removeStep(id: UUID) {
        guard let draft else { return }
        var next = draft
        next.removeStep(id: id)
        self.draft = next
        draftChanged()
    }

    func moveSteps(from source: IndexSet, to destination: Int) {
        guard let draft else { return }
        var next = draft
        next.moveSteps(from: source, to: destination)
        self.draft = next
        draftChanged()
    }

    /// Turn the plain list into parameterised steps. Nothing is lost: every
    /// command keeps its text and its position.
    func enableParameters() {
        guard let draft, !draft.isParameterised else { return }
        var next = draft
        next.promoteToAdvanced()
        self.draft = next
        draftChanged()
    }

    func addParam(stepID: UUID) {
        guard var draft else { return }
        draft.promoteToAdvanced()
        var steps = draft.steps
        guard let index = steps.firstIndex(where: { $0.id == stepID }) else { return }
        steps[index].params.append(PlaybookParamDraft())
        draft.stepDrafts = steps
        self.draft = draft
        draftChanged()
    }

    func removeParam(stepID: UUID, paramID: UUID) {
        guard var draft else { return }
        var steps = draft.steps
        guard let index = steps.firstIndex(where: { $0.id == stepID }) else { return }
        steps[index].params.removeAll { $0.id == paramID }
        draft.stepDrafts = steps
        self.draft = draft
        draftChanged()
    }

    func updateParam(stepID: UUID, paramID: UUID, _ change: (inout PlaybookParamDraft) -> Void) {
        guard var draft else { return }
        var steps = draft.steps
        guard let index = steps.firstIndex(where: { $0.id == stepID }),
              let paramIndex = steps[index].params.firstIndex(where: { $0.id == paramID })
        else { return }
        change(&steps[index].params[paramIndex])
        draft.stepDrafts = steps
        self.draft = draft
        draftChanged()
    }

    private func draftChanged() {
        // Any edit invalidates the preview: it was made from different text.
        invalidatePreview(clearResult: false)
        if editorMode == .form { refreshYAMLFromDraft() }
    }

    // MARK: - YAML mode

    func setEditorMode(_ mode: PlaybookEditorMode) {
        guard !busy, editorMode != mode else { return }
        switch mode {
        case .yaml:
            refreshYAMLFromDraft()
            editorMode = .yaml
        case .form:
            if hasUnappliedYAMLChanges {
                applyYAML(switchingToForm: true)
            } else {
                editorMode = .form
            }
        }
    }

    /// Re-render the YAML text from the draft and make that the clean baseline.
    private func refreshYAMLFromDraft() {
        guard yamlSourceDocument == nil, !hasUnappliedYAMLChanges else { return }
        guard let draft else {
            yamlText = ""
            yamlBaseline = ""
            return
        }
        do {
            let rendered = try PlaybookYAML.render(draft)
            yamlText = rendered
            yamlBaseline = rendered
            yamlError = nil
            yamlErrorLine = nil
        } catch {
            yamlText = ""
            yamlBaseline = ""
            yamlError = error.localizedDescription
            yamlErrorLine = nil
        }
    }

    func setYAMLText(_ text: String) {
        guard !busy, editorMode == .yaml, !yamlText.utf8.elementsEqual(text.utf8) else { return }
        yamlText = text
        // The old error described the previous text; it no longer applies.
        yamlError = nil
        yamlErrorLine = nil
        // Typing in the YAML editor must not rewrite the draft behind the user's
        // back; the parse happens when they apply, switch to the form or save.
        // But the edit is real: the preview and any pending run plan were made
        // from a different definition, and the run button must stop offering
        // the old one.
        invalidatePreview(clearResult: false)
    }

    /// Parse the YAML text into the draft.
    ///
    /// On failure the text and the draft are both left alone: an unparseable
    /// document must never become a saved playbook.
    @discardableResult
    func applyYAML(switchingToForm: Bool = false) -> Bool {
        guard !busy else { return false }
        if !hasUnappliedYAMLChanges {
            if switchingToForm { editorMode = .form }
            return true
        }
        if yamlSourceDiverged {
            pending = .replaceFormFromYAML
            return false
        }
        return applyYAMLText(switchingToForm: switchingToForm)
    }

    private func applyYAMLText(switchingToForm: Bool) -> Bool {
        do {
            let parsed = try PlaybookYAML.parse(yamlText)
            if let refusal = parsed.document.formRefusal {
                throw PlaybookYAML.Failure.shape(reason: refusal)
            }
            let previousDocument = draft?.document
            var next = PlaybookDraft(document: parsed.document, preservingFields: true)
            // A parse must not lose the identity of what is open: the name it was
            // loaded under is what decides "rename" vs "overwrite". A brand-new
            // playbook keeps `original == nil` so applying YAML does not turn it
            // into a clean "already saved" draft.
            next.original = draft?.original
            let changed = previousDocument != next.document
            draft = next
            yamlError = nil
            yamlErrorLine = nil
            // The text now agrees with the draft, even if it differs in
            // formatting from the canonical render.
            yamlBaseline = parsed.text
            yamlSourceDocument = next.document
            if changed {
                invalidatePreview(clearResult: false)
            }
            if switchingToForm {
                editorMode = .form
            }
            return true
        } catch {
            yamlError = error.localizedDescription
            yamlErrorLine = (error as? PlaybookYAML.Failure)?.line
            return false
        }
    }

    /// Discard unapplied YAML text and render the form's draft again.
    ///
    /// Asks first when there is unapplied text; cancelling keeps the text.
    func requestRegenerateYAML() {
        guard draft != nil else { return }
        if hasUnappliedYAMLChanges || yamlSourceDocument != nil {
            pending = .regenerateYAML
            return
        }
        regenerateYAMLFromDraft()
    }

    private func regenerateYAMLFromDraft() {
        yamlSourceDocument = nil
        yamlText = yamlBaseline
        refreshYAMLFromDraft()
    }

    // MARK: - Preview invalidation

    /// The fingerprint of the current preview inputs.
    private var currentFingerprint: String {
        [
            loadedName ?? "",
            draft?.document.raw.fingerprint ?? "",
            paramValues.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}"),
        ].joined(separator: "\u{2}")
    }

    /// Whether the stored preview still describes the current draft.
    var previewIsCurrent: Bool {
        guard !hasUnappliedYAMLChanges, !yamlEditorShowsOlderSource, !dryRunUnverified else { return false }
        return dryRun != nil && dryRunFingerprint == currentFingerprint
    }

    /// Whether this daemon can verify a preview against the loaded definition.
    var previewGuardAvailable: Bool {
        service?.supportsPlaybookDryRunGuard == true
    }

    /// The explicit degraded-mode notice for daemons without
    /// `playbooks.dry_run_expected`. Nil when the capability is present.
    var previewGuardUnavailableReason: String? {
        guard service?.supportsPlaybookDryRunGuard == false else { return nil }
        return L("当前 daemon 缺少 playbooks.dry_run_expected 能力：预演不会校验返回命令对应的剧本定义，只能显式降级查看，且不得据此运行。请升级 daemon 后重新预演并确认。")
    }

    private func invalidatePreview(clearResult: Bool) {
        dryRunFingerprint = nil
        if clearResult {
            dryRun = nil
            dryRunError = nil
            dryRunUnverified = false
        }
        // A run confirmation is bound to the same inputs, so it dies with them.
        runPlan = nil
        if case .run = pending { pending = nil }
        // A preview request made from the previous inputs is stale now; its
        // eventual response must neither apply nor keep the spinner alive.
        cancelActiveDryRun()
    }

    private func cancelActiveDryRun() {
        activeDryRunRequest = nil
        dryRunning = false
    }

    private func finishDryRun(_ id: Int) {
        guard activeDryRunRequest == id else { return }
        activeDryRunRequest = nil
        dryRunning = false
    }

    // MARK: - Parameters

    /// Every parameter the playbook defines, deduplicated by name, in first-use
    /// order. The daemon takes one flat map for the whole playbook, so two steps
    /// declaring the same name share one value.
    var paramDefinitions: [PlaybookParamDefinition] {
        guard let draft else { return [] }
        var seen = Set<String>()
        var result: [PlaybookParamDefinition] = []
        for step in draft.steps {
            for param in step.params where !param.name.trimmingCharacters(in: .whitespaces).isEmpty {
                guard seen.insert(param.name).inserted else { continue }
                result.append(PlaybookParamDefinition(
                    name: param.name,
                    detail: param.detail,
                    defaultValue: param.hasDefault ? param.defaultValue : nil,
                    required: param.required))
            }
        }
        return result
    }

    /// Placeholders used by the draft's commands that no step declares.
    var undeclaredPlaceholders: [String] {
        guard let draft else { return [] }
        let declared = Set(paramDefinitions.map(\.name))
        var found: [String] = []
        for step in draft.steps {
            for name in step.placeholders where !declared.contains(name) && !found.contains(name) {
                found.append(name)
            }
        }
        return found
    }

    func setParamValue(_ name: String, _ value: String) {
        paramValues[name] = value
        invalidatePreview(clearResult: false)
    }

    /// The map to send. A parameter with a default and no typed value is omitted
    /// so the daemon applies the default itself — sending the default here would
    /// make the client's copy of it authoritative.
    var effectiveParams: [String: String] {
        var map: [String: String] = [:]
        for definition in paramDefinitions {
            if let value = paramValues[definition.name], !value.isEmpty {
                map[definition.name] = value
            }
        }
        return map
    }

    // MARK: - Dry run

    /// Whether the playbook must be saved before a preview means anything.
    var previewNeedsSave: Bool {
        guard let draft else { return true }
        if loadedName == nil { return true }
        if hasUnappliedYAMLChanges || yamlEditorShowsOlderSource { return true }
        return draft.isDirty
    }

    func runDryRun() async {
        guard let service, let revision, let draft else {
            cancelActiveDryRun()
            dryRunUnverified = false
            return
        }
        guard let name = loadedName else {
            cancelActiveDryRun()
            dryRunError = L("这个剧本还没有保存。预演只能针对 daemon 上已保存的定义，请先保存。")
            dryRun = nil
            dryRunUnverified = false
            return
        }
        if yamlEditorShowsOlderSource {
            cancelActiveDryRun()
            dryRunError = L("请先返回表单，或明确应用 YAML 原文后再预演。")
            return
        }
        if hasUnappliedYAMLChanges {
            cancelActiveDryRun()
            dryRunError = L("YAML 中有尚未应用的修改。预演只针对已保存的定义，请先应用到表单并保存再预演。")
            dryRun = nil
            dryRunUnverified = false
            return
        }
        guard !draft.isDirty else {
            cancelActiveDryRun()
            dryRunError = L("草稿有未保存的修改。预演用的是 daemon 上的版本，请先保存再预演。")
            dryRun = nil
            dryRunUnverified = false
            return
        }
        let expected = generation
        let fingerprint = currentFingerprint
        let params = effectiveParams
        // Freeze the exact document the user is looking at. With the capability
        // present the daemon verifies this snapshot (409 on any difference);
        // without it the preview is an explicitly degraded, unverified read.
        let guarded = service.supportsPlaybookDryRunGuard
        let expectedDocument: PlaybookDocument? = guarded ? draft.document : nil
        // A new request takes ownership of the wait state. An older request
        // that answers later carries an older id and is ignored completely —
        // it cannot overwrite this result or clear `dryRunning`.
        dryRunSequence += 1
        let requestID = dryRunSequence
        activeDryRunRequest = requestID
        dryRunning = true
        dryRunError = nil
        do {
            let result = try await service.dryRun(playbook: name, params: params,
                                                  expected: expectedDocument)
            guard activeDryRunRequest == requestID,
                  expected == generation, self.revision == revision,
                  fingerprint == currentFingerprint
            else { return }
            dryRun = result
            if guarded {
                dryRunFingerprint = fingerprint
                dryRunUnverified = false
                dryRunError = nil
            } else {
                // Only a daemon that actually verified `expected_playbook` may
                // make the preview current. The legacy result is kept so the
                // window can show it, but always marked unverified and barred
                // from running.
                dryRunFingerprint = nil
                dryRunUnverified = true
                let message = previewGuardUnavailableReason
                    ?? L("当前 daemon 缺少 playbooks.dry_run_expected 能力，预演未校验定义，不得据此运行。")
                dryRunError = message
                notice = message
                noticeIsError = true
            }
            finishDryRun(requestID)
        } catch {
            guard activeDryRunRequest == requestID else { return }
            guard expected == generation, self.revision == revision,
                  fingerprint == currentFingerprint
            else {
                finishDryRun(requestID)
                return
            }
            let conflict = (error as? DaemonError)?.status == 409
            // A refused preview invalidates any older preview and any run plan
            // built on it, releases the wait state, and never touches the
            // user's draft.
            invalidatePreview(clearResult: true)
            if conflict {
                let message = L("剧本「\(name)」的定义已变化，daemon 拒绝了本次预演，未执行任何命令，也未将结果显示为有效。请刷新列表并重新载入该剧本，再重新预演并确认。\(Self.describe(error))")
                dryRunError = message
                notice = message
                noticeIsError = true
                // Refresh the visible list to what the daemon now stores, but
                // never replace the draft the user is looking at.
                if let fresh = try? await service.listPlaybooks(),
                   expected == generation, self.revision == revision {
                    documents = fresh
                }
            } else {
                dryRunError = Self.describe(error)
            }
        }
    }

    // MARK: - Save

    /// Whether a save can proceed right now.
    var canSave: Bool {
        guard canWrite, !busy, let draft else { return false }
        if editorMode == .yaml && yamlSourceDiverged { return false }
        return hasUnappliedYAMLChanges || draft.validationError == nil
    }

    var saveBlockedReason: String? {
        if !canWrite {
            return L("当前 daemon 没有 playbooks.write 能力，无法保存。列表、预演与运行仍可用。")
        }
        if editorMode == .yaml && yamlSourceDiverged {
            return L("请先返回表单，或明确应用 YAML 原文后再保存。")
        }
        return hasUnappliedYAMLChanges ? nil : draft?.validationError
    }

    /// Start a save. Parks a question when one is needed; nothing is written
    /// until the user answers.
    func requestSave() {
        guard draft != nil, !busy else { return }
        // The capability gate comes first: without `playbooks.write` there is
        // nothing to confirm, and asking "overwrite?" would imply a write this
        // client cannot make.
        guard canWrite else {
            notice = L("当前 daemon 没有 playbooks.write 能力，无法保存。列表、预演与运行仍可用。")
            noticeIsError = true
            return
        }
        if editorMode == .yaml {
            guard !yamlSourceDiverged else { return }
            // A save from the YAML view must parse first: saving text that does
            // not parse would write the *previous* draft under the new name.
            guard applyYAML() else { return }
        }
        guard let current = self.draft else { return }
        if let error = current.validationError {
            notice = error
            noticeIsError = true
            return
        }
        // Saving under a different name than the one loaded.
        if let loadedName, current.name != loadedName {
            // The old playbook is never deleted by a save-as. But if the target
            // name is already taken, overwriting that target needs its own
            // explicit consent — "the old one is kept" does not authorize it.
            if let existing = documents.first(where: { $0.name == current.name }) {
                pendingTargetFingerprint = existing.raw.fingerprint
                pending = .saveAsOverwrite(from: loadedName, to: current.name,
                                           targetDescription: existing.detail)
            } else {
                pendingTargetFingerprint = nil
                pending = .renameKeepsOriginal(from: loadedName, to: current.name)
            }
            return
        }
        // A brand-new draft using a name that already exists.
        if loadedName == nil, let existing = documents.first(where: { $0.name == current.name }) {
            pendingTargetFingerprint = existing.raw.fingerprint
            pending = .overwrite(name: current.name)
            return
        }
        // Saving the playbook that is open under its own name is just a save:
        // the daemon replaces that same document (its conflict check still runs
        // inside `performSave`).
        Task { await performSave() }
    }

    /// What the user agreed to overwrite when they answered a prompt.
    private struct OverwriteConfirmation {
        let name: String
        /// The target version the prompt described. A different version means
        /// the target moved while the dialog was up and must be asked about again.
        let targetFingerprint: String?
    }

    /// Continue a save the user confirmed. The overwrite and rename questions
    /// both land here.
    func confirmSave() async {
        let prompt = pending
        let targetFingerprint = pendingTargetFingerprint
        pending = nil
        pendingTargetFingerprint = nil
        let confirmation: OverwriteConfirmation?
        switch prompt {
        case .overwrite(let name):
            confirmation = OverwriteConfirmation(name: name, targetFingerprint: targetFingerprint)
        case .saveAsOverwrite(_, let to, _):
            confirmation = OverwriteConfirmation(name: to, targetFingerprint: targetFingerprint)
        default:
            // `renameKeepsOriginal` only says the source is kept. If the target
            // appeared in the meantime, `performSave` asks for overwrite consent.
            confirmation = nil
        }
        await performSave(overwriteConfirmation: confirmation)
    }

    private func performSave(overwriteConfirmation: OverwriteConfirmation? = nil) async {
        guard !busy, !hasUnappliedYAMLChanges, let service, let revision, let draft else { return }
        guard canWrite else {
            notice = L("当前 daemon 没有 playbooks.write 能力，无法保存。")
            noticeIsError = true
            return
        }
        let document = draft.document
        if let error = draft.validationError {
            notice = error
            noticeIsError = true
            return
        }
        let expected = generation
        let previousName = loadedName
        let savesAsDifferentName = previousName != document.name
        busy = true
        notice = nil
        do {
            // Re-read before writing: an external edit between load and save is
            // the case where a blind overwrite destroys someone else's work.
            let stored = try await service.listPlaybooks()
            guard expected == generation, self.revision == revision else { return }
            // Keep the visible list on the same snapshot the decision below is
            // made from, so a subsequent prompt describes the current target.
            documents = stored
            // The loaded copy is the baseline for a same-name save. If the
            // daemon's copy differs, somebody else changed the playbook and this
            // save would silently replace their edit — so the user is asked, and
            // cancelling writes nothing. Saving under a different name does not
            // touch the source, so the source's later edits are not a conflict.
            if !savesAsDifferentName, let original = draft.original, let name = loadedName,
               let current = stored.first(where: { $0.name == name }),
               current != original {
                busy = false
                pendingTargetFingerprint = current.raw.fingerprint
                pending = .conflict(name: name, storedDescription: current.detail.isEmpty
                                    ? L("（无描述）") : current.detail)
                return
            }
            // A save under another name (or a new draft) that lands on an
            // existing document is an overwrite of *that* document. It proceeds
            // only when the user confirmed this exact target version.
            if savesAsDifferentName,
               let target = stored.first(where: { $0.name == document.name }) {
                let confirmed = overwriteConfirmation
                if confirmed?.name != document.name
                    || confirmed?.targetFingerprint != target.raw.fingerprint {
                    busy = false
                    pendingTargetFingerprint = target.raw.fingerprint
                    if let previousName {
                        pending = .saveAsOverwrite(from: previousName, to: document.name,
                                                   targetDescription: target.detail)
                    } else {
                        pending = .overwrite(name: document.name)
                    }
                    return
                }
            }
            let destination = stored.first { $0.name == document.name }
            let saved = try await service.savePlaybook(document, expected: destination)
            guard expected == generation, self.revision == revision else { return }
            // The daemon's answer is what is shown, and the list is re-read so
            // every other row is current too.
            let rows = await readback(afterSaving: saved, from: service)
            guard expected == generation, self.revision == revision else { return }
            documents = rows
            let normalized = rows.first { $0.name == saved.name } ?? saved
            self.draft = PlaybookDraft(document: normalized, preservingFields: true)
            workRecovery?.clear(.playbook)
            self.loadedName = normalized.name
            busy = false
            if let previousName, previousName != normalized.name {
                notice = L("已保存为「\(normalized.name)」；原剧本「\(previousName)」保留。列表已按 daemon 返回的结果更新。")
            } else {
                notice = L("已保存「\(normalized.name)」。列表已按 daemon 返回的结果更新。")
            }
            noticeIsError = false
            refreshYAMLFromDraft()
            invalidatePreview(clearResult: true)
        } catch {
            guard expected == generation else { return }
            busy = false
            pendingTargetFingerprint = nil
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                // The write may have landed. Reconcile by reading; never resend.
                notice = L("保存的回复丢失，结果待确认。正在重新读取列表核对。\(described)")
                noticeIsError = true
                await reconcileAfterLostReply()
            } else {
                notice = described
                noticeIsError = true
            }
        }
    }

    private func readback(afterSaving saved: PlaybookDocument, from service: any PlaybookService) async -> [PlaybookDocument] {
        if let rows = try? await service.listPlaybooks() { return rows }
        // A successful write response includes the stored definition. Keep it
        // visible if the subsequent list request fails.
        var rows = documents
        if let index = rows.firstIndex(where: { $0.name == saved.name }) {
            rows[index] = saved
        } else {
            rows.append(saved)
        }
        return rows
    }

    private func reconcileAfterLostReply() async {
        guard let service else { return }
        let expected = generation
        do {
            let rows = try await service.listPlaybooks()
            guard expected == generation else { return }
            documents = rows
            if let name = draft?.name, let stored = rows.first(where: { $0.name == name }),
               stored == draft?.document {
                notice = L("核对结果：daemon 上「\(name)」的内容与草稿一致，保存实际已生效。")
                noticeIsError = false
                self.draft = PlaybookDraft(document: stored, preservingFields: true)
                workRecovery?.clear(.playbook)
                loadedName = stored.name
                refreshYAMLFromDraft()
                invalidatePreview(clearResult: true)
            } else {
                notice = L("核对结果：daemon 上的内容与草稿不一致或不存在，保存可能没有生效。草稿保留，请核对后再决定。")
                noticeIsError = true
            }
        } catch {
            notice = L("无法读取列表核对保存结果：\(Self.describe(error))。草稿保留，请手动刷新。")
            noticeIsError = true
        }
    }

    // MARK: - Delete

    func requestDelete(name: String) {
        guard canWrite else {
            notice = L("当前 daemon 没有 playbooks.write 能力，无法删除。")
            noticeIsError = true
            return
        }
        pendingTargetFingerprint = nil
        pending = .delete(name: name)
    }

    func confirmDelete() async {
        guard case .delete(let name) = pending else { return }
        pending = nil
        guard let service, let revision else { return }
        let expected = generation
        busy = true
        do {
            let result = try await service.deletePlaybook(named: name)
            guard expected == generation, self.revision == revision else { return }
            let rows = (try? await service.listPlaybooks()) ?? documents.filter { $0.name != name }
            guard expected == generation else { return }
            documents = rows
            busy = false
            if result.deleted {
                notice = L("已删除「\(name)」。")
                noticeIsError = false
                if loadedName == name {
                    draft = nil
                    loadedName = nil
                    yamlText = ""
                    invalidatePreview(clearResult: true)
                }
            } else {
                // HTTP 200 with deleted=false: nothing was removed.
                notice = L("daemon 返回 deleted=false：没有删除任何剧本。「\(name)」可能已被其他客户端删除，列表已刷新。")
                noticeIsError = false
                if loadedName == name, !rows.contains(where: { $0.name == name }) {
                    notice = L("「\(name)」已不在 daemon 列表中（其他客户端已删除）。草稿保留，保存会重新创建它。")
                    draft = PlaybookDraft(document: PlaybookDraft().document)
                }
            }
        } catch {
            guard expected == generation else { return }
            busy = false
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                notice = L("删除的回复丢失，结果待确认。正在重新读取列表核对。\(described)")
                noticeIsError = true
                await reconcileDelete(name: name)
            } else {
                notice = described
                noticeIsError = true
            }
        }
    }

    private func reconcileDelete(name: String) async {
        guard let service else { return }
        let expected = generation
        do {
            let rows = try await service.listPlaybooks()
            guard expected == generation else { return }
            documents = rows
            if rows.contains(where: { $0.name == name }) {
                notice = L("核对结果：「\(name)」仍在列表中，删除没有生效。")
                noticeIsError = true
            } else {
                notice = L("核对结果：「\(name)」已不在列表中，删除已生效。")
                noticeIsError = false
                if loadedName == name { draft = nil; loadedName = nil }
            }
        } catch {
            notice = L("无法读取列表核对删除结果：\(Self.describe(error))。请手动刷新。")
            noticeIsError = true
        }
    }

    // MARK: - Run

    /// Whether the draft is in a state that can be run.
    var runBlockedReason: String? {
        guard let draft else { return L("没有打开的剧本。") }
        if hasUnappliedYAMLChanges {
            if let yamlError {
                return L("YAML 有语法错误，尚未应用（\(yamlError)）。请修正并应用或保存后重新预演，再运行。")
            }
            return L("YAML 中有尚未应用到表单的修改。请先应用或保存，再重新预演和运行。")
        }
        if draft.isDirty { return L("草稿有未保存的修改。运行的是 daemon 上已保存的版本，请先保存。") }
        if loadedName == nil { return L("这个剧本还没有保存，无法运行。") }
        guard let service else { return L("本地服务不可用，无法运行。") }
        // Order matters for the compatibility contract: a legacy daemon misses
        // both capabilities and reports the run guard first; a middle daemon
        // that has only `playbooks.run_expected` falls through to the dry-run
        // guard and is refused for lacking preview verification.
        guard service.supportsPlaybookRunGuard else {
            return L("当前 daemon 缺少 playbooks.run_expected 能力，无法在运行时校验实际执行的剧本与预演一致，已禁止运行。请升级 daemon 后重新载入并预演。")
        }
        guard service.supportsPlaybookDryRunGuard else {
            return L("当前 daemon 缺少 playbooks.dry_run_expected 能力：预演未与当前剧本定义校验，仅支持运行校验不能保证预演与执行一致，已禁止运行。请升级 daemon 后重新载入、预演并确认。")
        }
        if dryRunUnverified {
            return L("预演结果未校验剧本定义（缺少 playbooks.dry_run_expected），不得据此运行。请升级 daemon 后重新预演并确认。")
        }
        guard let runHost, !runHost.isEmpty else { return L("请选择一个 SSH 主机作为运行目标。") }
        if service.needsBoundPlaybookRoute && service.playbookRoute(for: runHost) == nil {
            return L("主机连接配置已变化，请重新选择目标。")
        }
        if previewIsCurrent == false { return L("请先预演，确认参数解析结果后再运行。") }
        if dryRun?.steps.contains(where: { !$0.unresolvedPlaceholders.isEmpty }) == true {
            return L("预演结果里还有未替换的占位符，运行会原样执行它们。请补全参数后重新预演。")
        }
        return nil
    }

    /// Freeze the plan and ask for confirmation. Nothing is sent yet.
    func requestRun() {
        guard let draft, let name = loadedName else { return }
        if let reason = runBlockedReason {
            notice = reason
            noticeIsError = true
            return
        }
        guard let runHost, !runHost.isEmpty, let dryRun else { return }
        let plan = PlaybookRunPlan(
            name: name,
            host: runHost,
            params: effectiveParams,
            force: runForce,
            reason: runReason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : runReason,
            changeID: runChangeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : runChangeID,
            revision: revision,
            documentFingerprint: draft.document.raw.fingerprint,
            previewFingerprint: dryRunFingerprint ?? currentFingerprint,
            stepCount: dryRun.steps.count,
            expectedDocument: draft.document,
            expectedRoute: service?.playbookRoute(for: runHost))
        runPlan = plan
        pending = .run(plan)
    }

    /// Send the one and only run request for the confirmed plan.
    func confirmRun() async {
        guard case .run(let plan) = pending else { return }
        pending = nil
        await performRun(plan)
    }

    private func performRun(_ plan: PlaybookRunPlan) async {
        guard let service, let revision else { return }
        guard plan.revision == revision else {
            notice = L("daemon 实例已变化，这次运行的确认已失效。请重新选择目标并预演。")
            noticeIsError = true
            runPlan = nil
            return
        }
        guard !running else { return }
        guard service.supportsPlaybookRunGuard else {
            let message = L("当前 daemon 缺少 playbooks.run_expected 能力，无法校验实际执行的剧本与预演是同一份定义。本次运行没有发送，请升级 daemon 后重新预演并确认。")
            runError = message
            notice = message
            noticeIsError = true
            runPlan = nil
            return
        }
        guard service.supportsPlaybookDryRunGuard else {
            let message = L("当前 daemon 缺少 playbooks.dry_run_expected 能力，无法确认预演展示的是当前剧本定义；仅有运行校验不足以保证预演与执行一致。本次运行没有发送，请升级 daemon 后重新载入、预演并确认。")
            runError = message
            notice = message
            noticeIsError = true
            runPlan = nil
            return
        }
        // The local draft and preview must still be exactly what the plan was
        // frozen from. A change here wins over any plan the dialog still holds.
        guard isPlanStillCurrent(plan) else {
            failStalePlan(L("剧本定义或预演在确认后已经变化，本次运行没有发送。请重新载入、预演并确认。"))
            return
        }
        let expected = generation
        running = true
        runError = nil
        runResult = nil
        runUncertain = false

        // Re-read the daemon's copy before sending. This catches an external
        // edit or delete between preview and confirmation with a clear message;
        // it narrows the race window but does not close it — the daemon's
        // `expected_playbook` check closes it atomically with execution.
        let rows: [PlaybookDocument]
        do {
            rows = try await service.listPlaybooks()
        } catch {
            guard expected == generation, self.revision == revision else { return }
            running = false
            runPlan = nil
            let message = L("运行前无法读取 daemon 上的剧本定义进行核对：\(Self.describe(error))。本次运行没有发送，请刷新后重试。")
            runError = message
            notice = message
            noticeIsError = true
            return
        }
        guard expected == generation, self.revision == revision else { return }
        documents = rows
        // A parameter or draft edit can happen while the read is in flight.
        guard isPlanStillCurrent(plan) else {
            running = false
            failStalePlan(L("剧本定义或预演在确认后已经变化，本次运行没有发送。请重新载入、预演并确认。"))
            return
        }
        guard let stored = rows.first(where: { $0.name == plan.name }) else {
            running = false
            failStalePlan(L("剧本「\(plan.name)」已不在 daemon 上（可能被其他客户端删除），本次运行没有发送。请重新载入并预演。"))
            return
        }
        guard stored.raw.fingerprint == plan.documentFingerprint else {
            running = false
            failStalePlan(L("剧本「\(plan.name)」在预演后已被其他客户端修改，本次运行没有发送。请重新载入、预演并确认。"))
            return
        }
        let request = PlaybookRunRequest(
            playbook: plan.name,
            host: plan.host,
            force: plan.force,
            params: plan.params.isEmpty ? nil : plan.params,
            reason: plan.reason,
            changeId: plan.changeID,
            source: "native",
            expectedPlaybook: plan.expectedDocument.raw,
            expectedRoute: plan.expectedRoute)
        do {
            let result = try await service.runPlaybook(request, stepCount: plan.stepCount)
            guard expected == generation, self.revision == revision else { return }
            running = false
            runResult = result
            runPlan = nil
        } catch {
            guard expected == generation, self.revision == revision else { return }
            running = false
            runPlan = nil
            if let daemonError = error as? DaemonError, daemonError.status == 409,
               daemonError.kind == .response,
               daemonError.message.localizedCaseInsensitiveContains("playbook") && daemonError.message.localizedCaseInsensitiveContains("changed") {
                // The definition changed between the re-read above and the
                // daemon's own check. The daemon refused before authorization
                // or execution; never resend.
                let fresh = try? await service.listPlaybooks()
                guard expected == generation, self.revision == revision else { return }
                if let fresh { documents = fresh }
                failStalePlan(L("剧本「\(plan.name)」的定义在预演后已变化，daemon 拒绝了本次运行，未执行任何命令。请重新载入、预演并确认。\(Self.describe(error))"))
                return
            }
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                // The request may have run. Report the unknown, and never resend.
                runUncertain = true
                runError = L("运行请求的回复丢失，结果未知。剧本可能已经在 \(plan.host) 上执行。请核对审计后再决定；本窗口不会自动重发。\(described)")
            } else {
                runError = described
            }
        }
    }

    /// Whether the open draft and its preview still match the frozen plan.
    private func isPlanStillCurrent(_ plan: PlaybookRunPlan) -> Bool {
        guard let draft, loadedName == plan.name else { return false }
        if draft.isDirty || hasUnappliedYAMLChanges { return false }
        guard draft.document.raw.fingerprint == plan.documentFingerprint else { return false }
        guard dryRun != nil, previewIsCurrent, dryRunFingerprint == plan.previewFingerprint else {
            return false
        }
        return true
    }

    /// Drop a run plan whose definition no longer matches and tell the user to
    /// reload, preview and confirm again. Nothing is sent.
    private func failStalePlan(_ message: String) {
        invalidatePreview(clearResult: true)
        runPlan = nil
        runError = message
        notice = message
        noticeIsError = true
    }

    // MARK: - Prompts

    /// Answer "yes" for the parked question.
    func confirmPending() async {
        guard let prompt = pending else { return }
        switch prompt {
        case .discardDraft(let target):
            pending = nil
            if target == L("新建剧本") {
                startNew()
            } else if let document = documents.first(where: { $0.name == target }) {
                load(document)
            }
        case .closeWithDraft:
            pending = nil
            discardDraft()
        case .overwrite, .renameKeepsOriginal, .saveAsOverwrite:
            await confirmSave()
        case .regenerateYAML:
            pending = nil
            regenerateYAMLFromDraft()
        case .replaceFormFromYAML:
            pending = nil
            if hasUnappliedYAMLChanges { _ = applyYAMLText(switchingToForm: true) }
        case .delete:
            await confirmDelete()
        case .conflict(let name, _):
            pending = nil
            let target = documents.first { $0.name == name }
            let fingerprint = pendingTargetFingerprint
            pendingTargetFingerprint = nil
            guard let target, target.raw.fingerprint == fingerprint else {
                requestSave()
                return
            }
            await forceSaveAfterConflict(expected: target)
        case .run:
            await confirmRun()
        }
    }

    /// Answer "no": every prompt's cancel path writes nothing.
    func cancelPending() {
        pending = nil
        pendingTargetFingerprint = nil
    }

    /// The user accepted an overwrite of a playbook another client changed.
    private func forceSaveAfterConflict(expected target: PlaybookDocument) async {
        guard canWrite, !busy, !hasUnappliedYAMLChanges, let draft, let service, let revision else { return }
        let document = draft.document
        guard document.name == target.name else { return }
        let expected = generation
        busy = true
        do {
            let saved = try await service.savePlaybook(document, expected: target)
            guard expected == generation, self.revision == revision else { return }
            let rows = await readback(afterSaving: saved, from: service)
            guard expected == generation else { return }
            documents = rows
            let normalized = rows.first { $0.name == saved.name } ?? saved
            self.draft = PlaybookDraft(document: normalized, preservingFields: true)
            workRecovery?.clear(.playbook)
            loadedName = normalized.name
            busy = false
            pendingTargetFingerprint = nil
            notice = L("已按你的确认覆盖「\(normalized.name)」。")
            noticeIsError = false
            refreshYAMLFromDraft()
            invalidatePreview(clearResult: true)
        } catch {
            guard expected == generation else { return }
            busy = false
            notice = Self.describe(error)
            noticeIsError = true
        }
    }

    /// Throw the draft away. Used by the close prompt after the user agrees.
    func discardDraft() {
        workRecovery?.clear(.playbook)
        draft = nil
        loadedName = nil
        yamlText = ""
        yamlBaseline = ""
        yamlSourceDocument = nil
        yamlError = nil
        yamlErrorLine = nil
        pendingTargetFingerprint = nil
        invalidatePreview(clearResult: true)
        runResult = nil
        runError = nil
        runUncertain = false
    }

    /// What closing the window must do.
    ///
    /// Returns true when the window may close now. A dirty draft parks a question
    /// instead, so closing cannot silently throw work away.
    func requestClose() -> Bool {
        if hasDraftToDiscard {
            pending = .closeWithDraft(name: currentName.isEmpty ? L("（未命名剧本）") : currentName)
            return false
        }
        return true
    }

    func dismissNotice() {
        notice = nil
        noticeIsError = false
    }

    // MARK: - Helpers

    static func describe(_ error: any Error) -> String {
        guard let daemonError = error as? DaemonError else {
            return error.localizedDescription
        }
        if daemonError.status == 403 {
            // 403 on `/playbooks` is "not the admin token"; 403 on `/playbooks/run`
            // is "the approver refused". Telling a user their token is
            // insufficient when their colleague rejected the run would send them
            // to fix the wrong thing.
            let message = daemonError.message.lowercased()
            let refused = ["approver", "approval", "rejected", "denied", L("拒绝"), L("审批")]
                .contains { message.contains($0) }
            if refused {
                return L("审批未通过，整批零执行：\(daemonError.message)")
            }
            return L("当前令牌没有管理权限（需要不受限的管理员令牌）：\(daemonError.message)")
        }
        if daemonError.status == 404 {
            return L("daemon 不支持这个操作：\(daemonError.message)")
        }
        return daemonError.localizedDescription
    }
}

enum PlaybookEditorMode: String, CaseIterable, Identifiable, Sendable {
    case form, yaml
    var id: String { rawValue }
    var title: String {
        switch self {
        case .form: L("表单")
        case .yaml: "YAML"
        }
    }
}

/// One parameter definition, flattened across steps.
struct PlaybookParamDefinition: Identifiable, Equatable, Sendable {
    let name: String
    let detail: String
    let defaultValue: String?
    let required: Bool

    var id: String { name }
}

/// The frozen plan a run is confirmed against.
///
/// Every field is copied at confirmation time. Re-deriving any of them at send
/// time is how a confirmed target turns into a different one.
struct PlaybookRunPlan: Equatable, Identifiable, Sendable {
    let id = UUID()
    let name: String
    let host: String
    let params: [String: String]
    let force: Bool
    let reason: String?
    let changeID: String?
    let revision: UUID?
    let documentFingerprint: String
    /// Fingerprint of the preview inputs (name, document, parameters) the
    /// confirmation was made against.
    let previewFingerprint: String
    let stepCount: Int
    /// The exact definition the preview and confirmation described. Sent to
    /// the daemon as `expected_playbook` so it executes this snapshot or
    /// refuses with 409 — never a newer definition read by name.
    let expectedDocument: PlaybookDocument
    var expectedRoute: RemoteEditorRoutePayload? = nil

    var confirmationText: String {
        var lines = [L("剧本：\(name)"), L("目标主机：\(host)（SSH）"), L("步骤数：\(stepCount)")]
        if let profile = expectedRoute?.profiles.first {
            lines.append(L("地址") + " " + profile.host + (profile.port.map { ":\($0)" } ?? ""))
        }
        if params.isEmpty {
            lines.append(L("参数：无"))
        } else {
            let rendered = params.sorted { $0.key < $1.key }
                .map { "\($0.key) = \($0.value)" }
                .joined(separator: "\n")
            lines.append(L("参数：\n\(rendered)"))
        }
        lines.append(force ? L("force 已开启，服务端仍可能要求确认。") : L("force：关闭"))
        if let reason, !reason.isEmpty { lines.append(L("原因：\(reason)")) }
        if let changeID, !changeID.isEmpty { lines.append(L("变更编号：\(changeID)")) }
        lines.append("")
        lines.append(L("确认后只会发送一次运行请求。审批若被拒绝，daemon 会在实际执行前整批拦下，任何一步都不会运行。"))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Fingerprints

extension PlaybookDocument {
    /// A reproducible identifier for the returned definition.
    var contentVersion: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(raw)).map(RemoteTextEncoding.sha256Hex)
    }
}

extension JSONValue {
    /// A stable text form, for "is this the same document" questions.
    ///
    /// Not a hash: the value is only compared within one process, and a canonical
    /// string is easier to debug than a digest.
    var fingerprint: String {
        switch self {
        case .null: return "n"
        case .bool(let value): return "b:\(value)"
        case .int(let value): return "i:\(value)"
        case .double(let value): return "d:\(value)"
        case .string(let value): return "s:\(value.count):\(value)"
        case .array(let items): return "a[\(items.map(\.fingerprint).joined(separator: ","))]"
        case .object(let object):
            let pairs = JSONValue.sortedKeys(object).map { "\($0)=\(object[$0]!.fingerprint)" }
            return "o{\(pairs.joined(separator: ","))}"
        }
    }
}


struct PlaybookPaletteFocus: Equatable {
    let id = UUID()
    let section: RemotePaletteRequest.PlaybookSection
}
