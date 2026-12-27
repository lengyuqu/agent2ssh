import Foundation

/// A playbook as the daemon stores it, kept as a JSON tree rather than a fixed
/// struct.
///
/// Why a tree: `POST /playbooks` replaces the whole document, so anything this
/// build cannot name is still something the *next* save would erase. A field a
/// newer daemon adds, a key another client wrote, a per-step annotation — all of
/// them have to survive an edit made here. Typed properties would drop them
/// silently, which is the failure mode this type exists to prevent.
///
/// The typed accessors below never coerce: a `steps` entry that is not a string
/// makes the document unrepresentable in the form editor, and that is reported
/// as a refusal instead of being flattened into text.
struct PlaybookDocument: Codable, Equatable, Sendable {
    /// The document as received, with any edit applied in place.
    private(set) var raw: JSONValue

    init(raw: JSONValue) {
        self.raw = raw
    }

    static func empty() -> PlaybookDocument {
        PlaybookDocument(raw: .object([:]))
    }

    // MARK: - Fields

    var name: String { raw["name"]?.stringValue ?? "" }
    var detail: String { raw["description"]?.stringValue ?? "" }
    var tags: [String] { (raw["tags"]?.arrayValue ?? []).compactMap(\.stringValue) }

    /// `risk_override` exactly as stored. Nil means the key is absent or null —
    /// both are "no override", and re-emitting one as the other would be a
    /// rewrite of a document nobody asked to change.
    var riskOverride: String? { raw["risk_override"]?.stringValue }

    var plainSteps: [String] { (raw["steps"]?.arrayValue ?? []).compactMap(\.stringValue) }

    /// Whether `steps` held anything that is not a string. Such a document
    /// cannot be edited as a form without discarding data.
    var hasNonStringStep: Bool {
        (raw["steps"]?.arrayValue ?? []).contains { $0.stringValue == nil }
    }

    var advancedSteps: [JSONValue]? { raw["advanced_steps"]?.arrayValue }

    var hasAdvancedSteps: Bool {
        advancedSteps.map { !$0.isEmpty } ?? false
    }

    /// The steps the daemon will actually run: `advanced_steps` wins when it has
    /// content, otherwise `steps`. `steps: []` beside a populated
    /// `advanced_steps` is a valid playbook, not an empty one.
    var effectiveStepCount: Int {
        hasAdvancedSteps ? (advancedSteps?.count ?? 0) : plainSteps.count
    }

    /// Top-level keys this build understands.
    static let knownKeys: Set<String> = [
        "name", "description", "steps", "tags", "risk_override", "advanced_steps",
    ]

    var unknownKeys: [String] {
        (raw.objectValue.map { Array($0.keys) } ?? []).filter { !Self.knownKeys.contains($0) }
    }

    /// The older typed write endpoint cannot add, edit or remove extension fields.
    var hasExtensionFields: Bool {
        if !unknownKeys.isEmpty { return true }
        return (advancedSteps ?? []).contains { step in
            let typedStepKeys = PlaybookStepDraft.knownKeys.union(["capture_stdout_as"])
            let fields = step.objectValue ?? [:]
            if !Set(fields.keys).isSubset(of: typedStepKeys) { return true }
            return (fields["params"]?.arrayValue ?? []).contains { param in
                let keys = (param.objectValue ?? [:]).keys
                return !Set(keys).isSubset(of: PlaybookParamDraft.knownKeys)
            }
        }
    }

    /// A one-line summary for the list, so an untouched document is described
    /// without being parsed into a form.
    var summary: String {
        let count = effectiveStepCount
        var parts = [L("\(count) 步")]
        if hasAdvancedSteps { parts.append(L("参数化")) }
        if let riskOverride { parts.append(L("风险覆盖 \(riskOverride)")) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Reasons a document cannot be edited as a form

    /// Why the form editor must not open this document, or nil when it can.
    ///
    /// The rule is "do not degrade silently": a shape the editor would have to
    /// rewrite is refused with the reason, and the YAML view stays available so
    /// the user can still see (and, with a supported shape, edit) it.
    var formRefusal: String? {
        guard raw.objectValue != nil else {
            return L("这个剧本不是 JSON 对象，无法用表单编辑。")
        }
        if raw["name"] != nil, raw["name"]?.stringValue == nil {
            return L("字段 name 不是文本，表单编辑会改写它。")
        }
        if raw["description"] != nil, raw["description"]?.stringValue == nil {
            return L("字段 description 不是文本，表单编辑会改写它。")
        }
        if let steps = raw["steps"], steps.arrayValue == nil {
            return L("字段 steps 必须是列表。")
        }
        if let tags = raw["tags"], tags.arrayValue == nil {
            return L("字段 tags 必须是列表。")
        }
        if let advanced = raw["advanced_steps"], advanced != .null, advanced.arrayValue == nil {
            return L("字段 advanced_steps 必须是列表。")
        }
        if hasNonStringStep {
            return L("字段 steps 含非文本项，表单编辑会丢失这些项。")
        }
        if let tags = raw["tags"]?.arrayValue, tags.contains(where: { $0.stringValue == nil }) {
            return L("字段 tags 含非文本项，表单编辑会丢失这些项。")
        }
        if let advanced = advancedSteps {
            for (index, step) in advanced.enumerated() {
                guard step.objectValue != nil else {
                    return L("advanced_steps 第 \(index + 1) 项不是对象，表单编辑会改写它。")
                }
                guard step["command"]?.stringValue != nil else {
                    return L("advanced_steps 第 \(index + 1) 项缺少文本 command。")
                }
                if let params = step["params"], params.arrayValue == nil {
                    return L("字段 params 必须是列表。")
                }
                if let params = step["params"]?.arrayValue {
                    for (paramIndex, param) in params.enumerated() {
                        guard param.objectValue != nil,
                              param["name"]?.stringValue != nil
                        else {
                            return L("advanced_steps 第 \(index + 1) 项的参数 \(paramIndex + 1) 缺少文本 name。")
                        }
                    }
                }
            }
        }
        return nil
    }
}

// MARK: - Risk override

/// The four values `risk_override` accepts. The daemon serialises them
/// lowercase, and an unknown value is not invented here: it is kept verbatim in
/// the document and shown as unrecognised.
enum PlaybookRiskOverride: String, Codable, CaseIterable, Identifiable, Sendable {
    case low, medium, high, blocked

    var id: String { rawValue }

    var title: String {
        switch self {
        case .low: L("低（low）")
        case .medium: L("中（medium）")
        case .high: L("高（high）")
        case .blocked: L("阻断（blocked）")
        }
    }
}

// MARK: - Editable draft

/// One parameter definition of a parameterised step.
struct PlaybookParamDraft: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String = ""
    var detail: String = ""
    var defaultValue: String = ""
    /// A default is "set" only when the user typed one; an empty string is a
    /// legitimate default and must not be confused with "no default".
    var hasDefault: Bool = false
    var required: Bool = false
    /// Keys this build does not understand, kept per parameter.
    var extra: [String: JSONValue] = [:]
    /// The daemon writes `"default": null` for a parameter with no default, and
    /// `"description": null` for one with no description. Those keys exist and
    /// must keep existing: dropping them would make a freshly opened playbook
    /// compare unequal to itself, and every "is this dirty" question would answer
    /// yes — which is how a preview gets refused for a document nobody edited.
    private var hadDefaultKey = false
    private var hadDescriptionKey = false
    private var hadRequiredKey = false

    init() {}

    init(raw: JSONValue) {
        let object = raw.objectValue ?? [:]
        name = object["name"]?.stringValue ?? ""
        hadDescriptionKey = object["description"] != nil
        detail = object["description"]?.stringValue ?? ""
        hadDefaultKey = object["default"] != nil
        if let value = object["default"]?.stringValue {
            defaultValue = value
            hasDefault = true
        }
        hadRequiredKey = object["required"] != nil
        required = object["required"]?.boolValue ?? false
        extra = object.filter { !Self.knownKeys.contains($0.key) }
    }

    static let knownKeys: Set<String> = ["name", "description", "default", "required"]

    var json: JSONValue {
        var object = extra
        object["name"] = .string(name)
        if !detail.isEmpty {
            object["description"] = .string(detail)
        } else if hadDescriptionKey {
            object["description"] = .null
        }
        if hasDefault {
            object["default"] = .string(defaultValue)
        } else if hadDefaultKey {
            object["default"] = .null
        }
        if required {
            object["required"] = .bool(true)
        } else if hadRequiredKey {
            object["required"] = .bool(false)
        }
        return .object(object)
    }
}

/// One step of a parameterised playbook.
struct PlaybookStepDraft: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var command: String = ""
    var detail: String = ""
    var params: [PlaybookParamDraft] = []
    var extra: [String: JSONValue] = [:]
    /// Same reason as the parameter's: an existing `description: null` must stay.
    private var hadDescriptionKey = false
    private var hadParamsKey = false

    init() {}

    init(raw: JSONValue) {
        let object = raw.objectValue ?? [:]
        command = object["command"]?.stringValue ?? ""
        hadDescriptionKey = object["description"] != nil
        detail = object["description"]?.stringValue ?? ""
        hadParamsKey = object["params"] != nil
        params = (object["params"]?.arrayValue ?? []).map(PlaybookParamDraft.init(raw:))
        extra = object.filter { !Self.knownKeys.contains($0.key) }
    }

    static let knownKeys: Set<String> = ["command", "description", "params"]

    var json: JSONValue {
        var object = extra
        object["command"] = .string(command)
        if !detail.isEmpty {
            object["description"] = .string(detail)
        } else if hadDescriptionKey {
            object["description"] = .null
        }
        if !params.isEmpty {
            object["params"] = .array(params.map(\.json))
        } else if hadParamsKey {
            object["params"] = .array([])
        }
        return .object(object)
    }

    /// `{{name}}` placeholders this step's command uses.
    var placeholders: [String] {
        PlaybookDraft.placeholders(in: command)
    }

    /// Whether this step is parameterised at all.
    var isParameterised: Bool { !params.isEmpty || !detail.isEmpty }
}

/// The editor's working copy of a playbook.
///
/// It keeps *both* step representations because the daemon treats them
/// differently: `advanced_steps` wins when present, `steps` is the plain list.
/// Collapsing them would turn a valid `steps: []` + `advanced_steps: […]`
/// playbook into "no steps", which is the misreading the acceptance run called
/// out.
struct PlaybookDraft: Codable, Equatable, Sendable {
    /// What was loaded, for conflict detection and for "did the user change
    /// anything". Nil means a new playbook.
    var original: PlaybookDocument?
    var name: String = ""
    var detail: String = ""
    var tagsText: String = ""
    var riskOverride: PlaybookRiskOverride?
    /// A `risk_override` value this build does not recognise, kept so saving
    /// does not silently drop it.
    var unrecognisedRiskOverride: String?

    /// The steps, as the form edits them.
    ///
    /// One storage for both representations, because a computed list would hand
    /// out **fresh identities on every read** — and an edit keyed by identity
    /// would then never find its step. That was a real defect: typing into a
    /// plain playbook's command field changed nothing, and the save then failed
    /// validation for an "empty step".
    var stepDrafts: [PlaybookStepDraft] = []
    /// Whether the playbook is stored as `advanced_steps`. Kept separate from
    /// `stepDrafts` because `steps: []` beside a populated `advanced_steps` is a
    /// valid playbook, and the two must not be conflated.
    private(set) var isParameterised = false

    /// Top-level fields this build does not understand.
    var extra: [String: JSONValue] = [:]
    /// True when the loaded document carried `advanced_steps` (even an empty
    /// list or an explicit null), so the key's presence is preserved across a
    /// save. The daemon writes `"advanced_steps": null` and
    /// `"risk_override": null` on playbooks that do not use them, and dropping
    /// those keys would make a freshly opened document compare unequal to
    /// itself — which reads as "the user changed something" and blocks the
    /// preview of a playbook nobody touched.
    private(set) var hadAdvancedKey = false
    private var hadRiskOverrideKey = false
    /// A YAML document keeps its exact fields while unedited in the form.
    private var formSource: PlaybookDocument?
    private var formBaseline: PlaybookDocument?

    init() {}

    init(document: PlaybookDocument, preservingFields: Bool = false) {
        original = document
        name = document.name
        detail = document.detail
        tagsText = document.tags.joined(separator: ", ")
        hadRiskOverrideKey = document.raw["risk_override"] != nil
        if let value = document.riskOverride {
            if let known = PlaybookRiskOverride(rawValue: value) {
                riskOverride = known
            } else {
                unrecognisedRiskOverride = value
            }
        }
        if document.raw["advanced_steps"] != nil {
            hadAdvancedKey = true
        }
        if let advanced = document.advancedSteps {
            isParameterised = true
            stepDrafts = advanced.map(PlaybookStepDraft.init(raw:))
        } else {
            stepDrafts = document.plainSteps.map { command in
                var step = PlaybookStepDraft()
                step.command = command
                return step
            }
        }
        extra = (document.raw.objectValue ?? [:]).filter { !PlaybookDocument.knownKeys.contains($0.key) }
        if preservingFields {
            formSource = document
            formBaseline = formDocument
        }
    }

    // MARK: Step access

    /// The step list the form edits. Stable identities, so an edit can name one.
    var steps: [PlaybookStepDraft] {
        get { stepDrafts }
        set { stepDrafts = newValue }
    }

    /// Turn the plain list into parameterised steps, preserving every command,
    /// its position and its identity. Called when the user adds a parameter or a
    /// description to a plain step.
    mutating func promoteToAdvanced() {
        guard !isParameterised else { return }
        isParameterised = true
    }

    mutating func moveSteps(from source: IndexSet, to destination: Int) {
        stepDrafts.move(fromOffsets: source, toOffset: destination)
    }

    mutating func removeStep(id: UUID) {
        stepDrafts.removeAll { $0.id == id }
    }

    mutating func addStep() {
        stepDrafts.append(PlaybookStepDraft())
    }

    // MARK: Tags

    /// Tags are typed as one comma-separated field. Both ASCII and the full-width
    /// comma split, because a Chinese input method produces the latter.
    var tags: [String] {
        tagsText
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: Serialisation

    /// The document this draft would save.
    ///
    /// Optional keys are written only when they carry something. Adding
    /// `"tags": []` to a playbook that had no `tags` key would make an untouched
    /// draft look dirty, and every "did the user change anything" question would
    /// answer yes. A key that was present and is now empty is still written, so
    /// clearing tags is a real edit.
    var document: PlaybookDocument {
        let current = formDocument
        guard let formSource, let formBaseline, var fields = current.raw.objectValue else { return current }
        // Preserve the values the user did not edit. The daemon requires these
        // three fields, so leave their form defaults in place when YAML omitted them.
        let required = ["name", "description", "steps"]
        for key in PlaybookDocument.knownKeys where current.raw[key] == formBaseline.raw[key] {
            if let original = formSource.raw[key] {
                fields[key] = original
            } else if !required.contains(key) {
                fields.removeValue(forKey: key)
            }
        }
        return PlaybookDocument(raw: .object(fields))
    }

    private var formDocument: PlaybookDocument {
        let baseline = formSource ?? original
        var object = extra
        object["name"] = .string(name)
        object["description"] = .string(detail)
        if !tags.isEmpty || baseline?.raw["tags"] != nil {
            object["tags"] = .strings(tags)
        } else {
            object.removeValue(forKey: "tags")
        }
        if let riskOverride {
            object["risk_override"] = .string(riskOverride.rawValue)
        } else if let unrecognisedRiskOverride {
            object["risk_override"] = .string(unrecognisedRiskOverride)
        } else if hadRiskOverrideKey || baseline?.raw["risk_override"] != nil {
            object["risk_override"] = .null
        } else {
            object.removeValue(forKey: "risk_override")
        }
        if isParameterised {
            object["advanced_steps"] = .array(stepDrafts.map(\.json))
            // `steps` stays as loaded. The daemon ignores it beside
            // `advanced_steps`, and dropping it would rewrite a document the user
            // did not ask to change.
            object["steps"] = baseline?.raw["steps"] ?? .array([])
        } else {
            object["steps"] = .strings(stepDrafts.map(\.command))
            // A plain playbook the daemon returned carried an explicit null, so
            // the key is restored as null rather than removed. A brand-new
            // playbook has no such key and gets none: the daemon adds it on save.
            if hadAdvancedKey {
                object["advanced_steps"] = .null
            } else {
                object.removeValue(forKey: "advanced_steps")
            }
        }
        return PlaybookDocument(raw: .object(object))
    }

    /// Whether saving this draft would actually change the stored playbook.
    var isDirty: Bool {
        guard let original else {
            // A new playbook is dirty as soon as it has anything worth saving.
            return !name.trimmingCharacters(in: .whitespaces).isEmpty || !steps.isEmpty
        }
        return document != original
    }

    /// Client-side validation, matching the daemon's own rules so the obvious
    /// mistakes are caught before a request is sent. The daemon still decides:
    /// its 400 is what the UI reports.
    var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("剧本名称不能为空。")
        }
        if name != name.trimmingCharacters(in: .whitespaces) {
            return L("剧本名称首尾不能有空白（daemon 会修剪，保存后名称会变）。")
        }
        let usable = steps.filter { !$0.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if usable.isEmpty {
            return L("至少需要一个步骤（daemon 会拒绝没有步骤的剧本）。")
        }
        for (index, step) in steps.enumerated() where step.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("第 \(index + 1) 步是空的。")
        }
        var seen = Set<String>()
        for (index, step) in steps.enumerated() {
            for param in step.params where !param.name.trimmingCharacters(in: .whitespaces).isEmpty {
                let key = "\(index):\(param.name)"
                if !seen.insert(key).inserted {
                    return L("第 \(index + 1) 步的参数名「\(param.name)」重复。")
                }
            }
            for param in step.params where param.name.contains(where: \.isWhitespace) {
                return L("第 \(index + 1) 步的参数名「\(param.name)」含空白，模板无法匹配。")
            }
        }
        return nil
    }

    /// Placeholders in a command template, in first-appearance order.
    static func placeholders(in template: String) -> [String] {
        var found: [String] = []
        var rest = Substring(template)
        while let start = rest.range(of: "{{") {
            let after = rest[start.upperBound...]
            guard let end = after.range(of: "}}") else { break }
            let name = after[..<end.lowerBound].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty, !found.contains(name) { found.append(name) }
            rest = after[end.upperBound...]
        }
        return found
    }
}
