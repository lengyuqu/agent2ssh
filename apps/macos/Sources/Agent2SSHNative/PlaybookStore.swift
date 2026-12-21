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
    /// Form or YAML. Switching modes never drops what the other mode holds.
    var editorMode: PlaybookEditorMode = .form
    /// The YAML editor's text. Authoritative while `.yaml` is active.
    private(set) var yamlText = ""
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
        /// Renaming would leave the old playbook behind.
        case renameKeepsOriginal(from: String, to: String)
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
            case .conflict(let name, _): "conflict-\(name)"
            case .run(let plan): "run-\(plan.id.uuidString)"
            }
        }

        var title: String {
            switch self {
            case .discardDraft(let target): "放弃未保存的修改并切换到「\(target)」？"
            case .closeWithDraft(let name): "「\(name)」有未保存的修改"
            case .overwrite(let name): "覆盖已有剧本「\(name)」？"
            case .delete(let name): "删除剧本「\(name)」？"
            case .renameKeepsOriginal(let from, let to): "「\(from)」改名后如何处理原剧本？"
            case .conflict(let name, _): "「\(name)」已被其他客户端修改"
            case .run: "确认运行这个剧本？"
            }
        }

        var message: String {
            switch self {
            case .discardDraft:
                "当前编辑内容还没有保存。继续会丢弃这些修改，不会写入任何内容。"
            case .closeWithDraft(let name):
                "关闭窗口会丢弃对「\(name)」的未保存修改。不会写入任何内容。"
            case .overwrite(let name):
                "daemon 会用这次提交整体替换「\(name)」。同名保存是覆盖，不是合并；原剧本的其他字段会被这次编辑的内容取代。"
            case .delete(let name):
                "删除后无法从本窗口恢复。daemon 返回 deleted=true 才代表确实删除了一条记录。"
            case .renameKeepsOriginal(let from, let to):
                "保存为「\(to)」不会删除原来的「\(from)」。如果需要，请在新剧本保存成功后单独删除它。"
            case .conflict(let name, let stored):
                "daemon 上的「\(name)」已经不是你打开时的那一份了。\n当前服务端描述：\(stored)\n\n继续保存会用你的草稿覆盖它。取消则保留草稿，不会写入。"
            case .run(let plan):
                plan.confirmationText
            }
        }

        /// The answer that does nothing, for the destructive prompts.
        var cancelTitle: String { "取消" }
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

    /// The name the user has already agreed to overwrite, for the duration of
    /// one save. Cleared as soon as that save finishes.
    @ObservationIgnored private var confirmedOverwrite: String?

    // MARK: - Instance

    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var dryRunTask: Task<Void, Never>?

    func bind(_ service: (any PlaybookService)?, revision: UUID?, canWrite: Bool) {
        let changed = self.revision != revision
        self.service = service
        self.revision = revision
        self.canWrite = canWrite
        if changed {
            generation = UUID()
            listTask?.cancel()
            dryRunTask?.cancel()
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
        yamlError = nil
        yamlErrorLine = nil
        pending = nil
        busy = false
        paramValues = [:]
        dryRun = nil
        dryRunning = false
        dryRunError = nil
        dryRunFingerprint = nil
        runPlan = nil
        running = false
        runResult = nil
        runError = nil
        runUncertain = false
        notice = "daemon 实例已变化，之前打开的内容和确认都已失效。"
        noticeIsError = false
    }

    // MARK: - Reading

    func reload() async {
        guard let service, let revision else {
            listFailed = true
            listError = "本地服务不可用。"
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
            // A draft whose playbook disappeared from the server is not
            // re-created here: the list is the fact, and the draft says so.
            if let loadedName, !rows.contains(where: { $0.name == loadedName }),
               draft?.original != nil {
                notice = "「\(loadedName)」已不在 daemon 的列表中（可能被其他客户端删除）。草稿保留，保存会重新创建它。"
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
        if hasUnsavedChanges, loadedName != name {
            pending = .discardDraft(target: name)
            return false
        }
        load(document)
        return true
    }

    private func load(_ document: PlaybookDocument) {
        draft = PlaybookDraft(document: document)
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
        if hasUnsavedChanges {
            pending = .discardDraft(target: "新建剧本")
            return false
        }
        var fresh = PlaybookDraft()
        fresh.name = ""
        fresh.stepDrafts = [PlaybookStepDraft()]
        draft = fresh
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
        return true
    }

    var hasUnsavedChanges: Bool { draft?.isDirty ?? false }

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
        guard editorMode != mode else { return }
        switch mode {
        case .yaml:
            // Render from the draft, so the YAML view always starts as exactly
            // what the form holds.
            refreshYAMLFromDraft()
            editorMode = .yaml
        case .form:
            applyYAML(switchingToForm: true)
        }
    }

    private func refreshYAMLFromDraft() {
        guard let draft else { yamlText = ""; return }
        do {
            yamlText = try PlaybookYAML.render(draft)
        } catch {
            yamlText = ""
            yamlError = error.localizedDescription
        }
    }

    func setYAMLText(_ text: String) {
        yamlText = text
        // Typing in the YAML editor must not rewrite the draft behind the user's
        // back; the parse happens when they switch to the form or save.
    }

    /// Parse the YAML text into the draft.
    ///
    /// On failure the text and the draft are both left alone: an unparseable
    /// document must never become a saved playbook.
    @discardableResult
    func applyYAML(switchingToForm: Bool = false) -> Bool {
        do {
            let parsed = try PlaybookYAML.parse(yamlText)
            var next = PlaybookDraft(document: parsed.document)
            // A parse must not lose the identity of what is open: the name it was
            // loaded under is what decides "rename" vs "overwrite".
            next.original = draft?.original ?? parsed.document
            draft = next
            if loadedName == nil, !parsed.document.name.isEmpty {
                loadedName = nil
            }
            yamlError = nil
            yamlErrorLine = nil
            invalidatePreview(clearResult: false)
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
        dryRun != nil && dryRunFingerprint == currentFingerprint
    }

    private func invalidatePreview(clearResult: Bool) {
        dryRunFingerprint = nil
        if clearResult {
            dryRun = nil
            dryRunError = nil
        }
        // A run confirmation is bound to the same inputs, so it dies with them.
        runPlan = nil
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
        return draft.isDirty
    }

    func runDryRun() async {
        guard let service, let revision, let draft else { return }
        guard let name = loadedName else {
            dryRunError = "这个剧本还没有保存。预演只能针对 daemon 上已保存的定义，请先保存。"
            dryRun = nil
            return
        }
        guard !draft.isDirty else {
            dryRunError = "草稿有未保存的修改。预演用的是 daemon 上的版本，请先保存再预演。"
            dryRun = nil
            return
        }
        let expected = generation
        let fingerprint = currentFingerprint
        let params = effectiveParams
        dryRunning = true
        dryRunError = nil
        dryRunTask?.cancel()
        do {
            let result = try await service.dryRun(playbook: name, params: params)
            guard expected == generation, self.revision == revision,
                  fingerprint == currentFingerprint
            else { return }
            dryRun = result
            dryRunFingerprint = fingerprint
            dryRunning = false
        } catch {
            guard expected == generation, fingerprint == currentFingerprint else { return }
            dryRunning = false
            dryRun = nil
            dryRunError = Self.describe(error)
        }
    }

    // MARK: - Save

    /// Whether a save can proceed right now.
    var canSave: Bool {
        guard canWrite, !busy, let draft else { return false }
        return draft.validationError == nil
    }

    var saveBlockedReason: String? {
        if !canWrite {
            return "当前 daemon 没有 playbooks.write 能力，无法保存。列表、预演与运行仍可用。"
        }
        return draft?.validationError
    }

    /// Start a save. Parks a question when one is needed; nothing is written
    /// until the user answers.
    func requestSave() {
        guard draft != nil else { return }
        // The capability gate comes first: without `playbooks.write` there is
        // nothing to confirm, and asking "overwrite?" would imply a write this
        // client cannot make.
        guard canWrite else {
            notice = "当前 daemon 没有 playbooks.write 能力，无法保存。列表、预演与运行仍可用。"
            noticeIsError = true
            return
        }
        if editorMode == .yaml {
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
        // A rename is not an overwrite of the old name, and it does not delete it.
        if isRename, let loadedName {
            pending = .renameKeepsOriginal(from: loadedName, to: current.name)
            return
        }
        // Overwriting is about *somebody else's* document: the name is taken by a
        // playbook other than the one open here. Saving the playbook that is
        // already open under its own name is just a save — the daemon replaces
        // that same document, which is what the user asked for.
        if current.name != loadedName, documents.contains(where: { $0.name == current.name }) {
            pending = .overwrite(name: current.name)
            return
        }
        Task { await performSave() }
    }

    /// Continue a save the user confirmed. The overwrite and rename questions
    /// both land here.
    func confirmSave() async {
        let prompt = pending
        pending = nil
        // The user has already answered "overwrite this name". Without this the
        // re-read inside `performSave` would find the name taken and ask again,
        // forever — a confirmation loop instead of a save.
        if case .overwrite = prompt { confirmedOverwrite = draft?.name }
        await performSave()
        confirmedOverwrite = nil
    }

    private func performSave() async {
        guard let service, let revision, let draft else { return }
        guard canWrite else {
            notice = "当前 daemon 没有 playbooks.write 能力，无法保存。"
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
        busy = true
        notice = nil
        do {
            // Re-read before writing: an external edit between load and save is
            // the case where a blind overwrite destroys someone else's work.
            let stored = try await service.listPlaybooks()
            guard expected == generation, self.revision == revision else { return }
            // The loaded copy is the baseline. If the daemon's copy differs from
            // it, somebody else changed the playbook and this save would silently
            // replace their edit — so the user is asked, and cancelling writes
            // nothing.
            if let original = draft.original, let name = loadedName,
               let current = stored.first(where: { $0.name == name }),
               current != original {
                busy = false
                pending = .conflict(name: name, storedDescription: current.detail.isEmpty
                                    ? "（无描述）" : current.detail)
                return
            }
            if draft.original == nil, confirmedOverwrite != document.name,
               stored.contains(where: { $0.name == document.name }) {
                // The name was created by someone else while this draft was open.
                busy = false
                pending = .overwrite(name: document.name)
                return
            }
            let saved = try await service.savePlaybook(document)
            guard expected == generation, self.revision == revision else { return }
            // The daemon's answer is what is shown, and the list is re-read so
            // every other row is current too.
            let rows = (try? await service.listPlaybooks()) ?? stored.map { row in
                row.name == saved.name ? saved : row
            }
            guard expected == generation, self.revision == revision else { return }
            documents = rows
            let normalized = rows.first { $0.name == saved.name } ?? saved
            self.draft = PlaybookDraft(document: normalized)
            self.loadedName = normalized.name
            busy = false
            notice = "已保存「\(normalized.name)」。列表已按 daemon 返回的结果更新。"
            noticeIsError = false
            refreshYAMLFromDraft()
            invalidatePreview(clearResult: true)
        } catch {
            guard expected == generation else { return }
            busy = false
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                // The write may have landed. Reconcile by reading; never resend.
                notice = "保存的回复丢失，结果待确认。正在重新读取列表核对。\(described)"
                noticeIsError = true
                await reconcileAfterLostReply()
            } else {
                notice = described
                noticeIsError = true
            }
        }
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
                notice = "核对结果：daemon 上「\(name)」的内容与草稿一致，保存实际已生效。"
                noticeIsError = false
                self.draft = PlaybookDraft(document: stored)
                loadedName = stored.name
                refreshYAMLFromDraft()
                invalidatePreview(clearResult: true)
            } else {
                notice = "核对结果：daemon 上的内容与草稿不一致或不存在，保存可能没有生效。草稿保留，请核对后再决定。"
                noticeIsError = true
            }
        } catch {
            notice = "无法读取列表核对保存结果：\(Self.describe(error))。草稿保留，请手动刷新。"
            noticeIsError = true
        }
    }

    // MARK: - Delete

    func requestDelete(name: String) {
        guard canWrite else {
            notice = "当前 daemon 没有 playbooks.write 能力，无法删除。"
            noticeIsError = true
            return
        }
        pending = .delete(name: name)
    }

    /// The draft's own saved copy, as the daemon last returned it.
    ///
    /// Used by the conflict check: a *different* stored document is a conflict,
    /// the same one is not.
    private var storedCopyOfOpenPlaybook: PlaybookDocument? {
        guard let loadedName else { return nil }
        return documents.first { $0.name == loadedName }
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
                notice = "已删除「\(name)」。"
                noticeIsError = false
                if loadedName == name {
                    draft = nil
                    loadedName = nil
                    yamlText = ""
                    invalidatePreview(clearResult: true)
                }
            } else {
                // HTTP 200 with deleted=false: nothing was removed.
                notice = "daemon 返回 deleted=false：没有删除任何剧本。「\(name)」可能已被其他客户端删除，列表已刷新。"
                noticeIsError = false
                if loadedName == name, !rows.contains(where: { $0.name == name }) {
                    notice = "「\(name)」已不在 daemon 列表中（其他客户端已删除）。草稿保留，保存会重新创建它。"
                    draft = PlaybookDraft(document: PlaybookDraft().document)
                }
            }
        } catch {
            guard expected == generation else { return }
            busy = false
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                notice = "删除的回复丢失，结果待确认。正在重新读取列表核对。\(described)"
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
                notice = "核对结果：「\(name)」仍在列表中，删除没有生效。"
                noticeIsError = true
            } else {
                notice = "核对结果：「\(name)」已不在列表中，删除已生效。"
                noticeIsError = false
                if loadedName == name { draft = nil; loadedName = nil }
            }
        } catch {
            notice = "无法读取列表核对删除结果：\(Self.describe(error))。请手动刷新。"
            noticeIsError = true
        }
    }

    // MARK: - Run

    /// Whether the draft is in a state that can be run.
    var runBlockedReason: String? {
        guard let draft else { return "没有打开的剧本。" }
        if draft.isDirty { return "草稿有未保存的修改。运行的是 daemon 上已保存的版本，请先保存。" }
        if loadedName == nil { return "这个剧本还没有保存，无法运行。" }
        guard let runHost, !runHost.isEmpty else { return "请选择一个 SSH 主机作为运行目标。" }
        if previewIsCurrent == false { return "请先预演，确认参数解析结果后再运行。" }
        if dryRun?.steps.contains(where: { !$0.unresolvedPlaceholders.isEmpty }) == true {
            return "预演结果里还有未替换的占位符，运行会原样执行它们。请补全参数后重新预演。"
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
            stepCount: dryRun.steps.count)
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
            notice = "daemon 实例已变化，这次运行的确认已失效。请重新选择目标并预演。"
            noticeIsError = true
            runPlan = nil
            return
        }
        guard !running else { return }
        let expected = generation
        running = true
        runError = nil
        runResult = nil
        runUncertain = false
        let request = PlaybookRunRequest(
            playbook: plan.name,
            host: plan.host,
            force: plan.force,
            params: plan.params.isEmpty ? nil : plan.params,
            reason: plan.reason,
            changeId: plan.changeID,
            source: "native")
        do {
            let result = try await service.runPlaybook(request, stepCount: plan.stepCount)
            guard expected == generation, self.revision == revision else { return }
            running = false
            runResult = result
            runPlan = nil
        } catch {
            guard expected == generation else { return }
            running = false
            let described = Self.describe(error)
            if let daemonError = error as? DaemonError, daemonError.kind == .resultUnknown {
                // The request may have run. Report the unknown, and never resend.
                runUncertain = true
                runError = "运行请求的回复丢失，结果未知。剧本可能已经在 \(plan.host) 上执行。请核对审计后再决定；本窗口不会自动重发。\(described)"
            } else {
                runError = described
            }
            runPlan = nil
        }
    }

    // MARK: - Prompts

    /// Answer "yes" for the parked question.
    func confirmPending() async {
        guard let prompt = pending else { return }
        switch prompt {
        case .discardDraft(let target):
            pending = nil
            if target == "新建剧本" {
                _ = createNew()
            } else if let document = documents.first(where: { $0.name == target }) {
                load(document)
            }
        case .closeWithDraft:
            pending = nil
            discardDraft()
        case .overwrite, .renameKeepsOriginal:
            await confirmSave()
        case .delete:
            await confirmDelete()
        case .conflict:
            pending = nil
            await forceSaveAfterConflict()
        case .run:
            await confirmRun()
        }
    }

    /// Answer "no": every prompt's cancel path writes nothing.
    func cancelPending() {
        pending = nil
    }

    /// The user accepted an overwrite of a playbook another client changed.
    private func forceSaveAfterConflict() async {
        guard let draft, let service, let revision else { return }
        let document = draft.document
        let expected = generation
        busy = true
        do {
            let saved = try await service.savePlaybook(document)
            guard expected == generation, self.revision == revision else { return }
            let rows = (try? await service.listPlaybooks()) ?? documents
            guard expected == generation else { return }
            documents = rows
            let normalized = rows.first { $0.name == saved.name } ?? saved
            self.draft = PlaybookDraft(document: normalized)
            loadedName = normalized.name
            busy = false
            notice = "已按你的确认覆盖「\(normalized.name)」。"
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
        draft = nil
        loadedName = nil
        yamlText = ""
        yamlError = nil
        yamlErrorLine = nil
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
        if hasUnsavedChanges {
            pending = .closeWithDraft(name: currentName.isEmpty ? "（未命名剧本）" : currentName)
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
            let refused = ["approver", "approval", "rejected", "denied", "拒绝", "审批"]
                .contains { message.contains($0) }
            if refused {
                return "审批未通过，整批零执行：\(daemonError.message)"
            }
            return "当前令牌没有管理权限（需要不受限的管理员令牌）：\(daemonError.message)"
        }
        if daemonError.status == 404 {
            return "daemon 不支持这个操作：\(daemonError.message)"
        }
        return daemonError.localizedDescription
    }
}

enum PlaybookEditorMode: String, CaseIterable, Identifiable, Sendable {
    case form, yaml
    var id: String { rawValue }
    var title: String {
        switch self {
        case .form: "表单"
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
    let stepCount: Int

    var confirmationText: String {
        var lines = ["剧本：\(name)", "目标主机：\(host)（SSH）", "步骤数：\(stepCount)"]
        if params.isEmpty {
            lines.append("参数：无")
        } else {
            let rendered = params.sorted { $0.key < $1.key }
                .map { "\($0.key) = \($0.value)" }
                .joined(separator: "\n")
            lines.append("参数：\n\(rendered)")
        }
        lines.append(force ? "force：已开启（会跳过应有的人工审批）" : "force：关闭")
        if let reason, !reason.isEmpty { lines.append("原因：\(reason)") }
        if let changeID, !changeID.isEmpty { lines.append("变更编号：\(changeID)") }
        lines.append("")
        lines.append("确认后只会发送一次运行请求。审批若被拒绝，daemon 会在实际执行前整批拦下，任何一步都不会运行。")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Fingerprints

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
