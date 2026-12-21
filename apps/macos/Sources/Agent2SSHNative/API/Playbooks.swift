import Foundation

// MARK: - Responses

/// One step of a dry run, exactly as the daemon resolved it.
///
/// `step` is the daemon's own index and starts at **0**. The UI adds one; this
/// type never does, so a screen that shows "第 1 步" and a payload that says
/// `step: 0` cannot drift apart.
struct PlaybookDryRunStep: Decodable, Equatable, Sendable {
    let step: Int
    let commandTemplate: String
    let commandResolved: String
    let paramsUsed: [String]

    init(step: Int, commandTemplate: String, commandResolved: String, paramsUsed: [String]) {
        self.step = step
        self.commandTemplate = commandTemplate
        self.commandResolved = commandResolved
        self.paramsUsed = paramsUsed
    }

    private enum CodingKeys: String, CodingKey {
        case step, commandTemplate, commandResolved, paramsUsed
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        step = try values.decodeIfPresent(Int.self, forKey: .step) ?? 0
        commandTemplate = try values.decodeIfPresent(String.self, forKey: .commandTemplate) ?? ""
        commandResolved = try values.decodeIfPresent(String.self, forKey: .commandResolved) ?? ""
        paramsUsed = try values.decodeIfPresent([String].self, forKey: .paramsUsed) ?? []
    }

    /// Placeholders the daemon left in the resolved command.
    ///
    /// `{{name}}` survives resolution when the parameter has no value, no
    /// default and is not required. The daemon will run the template literally in
    /// that case, so it has to be visible before the user confirms.
    var unresolvedPlaceholders: [String] {
        PlaybookDraft.placeholders(in: commandResolved)
    }

    /// Placeholders the template had that the daemon did not resolve.
    var droppedPlaceholders: [String] {
        let all = PlaybookDraft.placeholders(in: commandTemplate)
        return all.filter { !paramsUsed.contains($0) && unresolvedPlaceholders.contains($0) }
    }
}

struct PlaybookDryRun: Decodable, Equatable, Sendable {
    let playbook: String
    let steps: [PlaybookDryRunStep]

    init(playbook: String, steps: [PlaybookDryRunStep]) {
        self.playbook = playbook
        self.steps = steps
    }

    private enum CodingKeys: String, CodingKey { case playbook, steps }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        playbook = try values.decodeIfPresent(String.self, forKey: .playbook) ?? ""
        steps = try values.decodeIfPresent([PlaybookDryRunStep].self, forKey: .steps) ?? []
    }
}

/// One step's outcome in a real run.
///
/// `result` and `error` are exclusive in practice but both optional in the
/// contract, and the third state — "this step never ran" — is represented by the
/// step simply not being in the array. That distinction is the whole point: a
/// step that stopped the run must not be shown as a success, and a step after it
/// must not be shown at all.
struct PlaybookStepResult: Decodable, Equatable, Sendable {
    let step: Int
    let command: String
    let result: ExecResult?
    let error: String?

    init(step: Int, command: String, result: ExecResult?, error: String?) {
        self.step = step
        self.command = command
        self.result = result
        self.error = error
    }

    private enum CodingKeys: String, CodingKey { case step, command, result, error }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        step = try values.decodeIfPresent(Int.self, forKey: .step) ?? 0
        command = try values.decodeIfPresent(String.self, forKey: .command) ?? ""
        result = try values.decodeIfPresent(ExecResult.self, forKey: .result)
        error = try values.decodeIfPresent(String.self, forKey: .error)
    }
}

struct PlaybookRunResult: Decodable, Equatable, Sendable {
    let playbook: String
    let host: String
    let stepsCompleted: [PlaybookStepResult]
    /// The daemon's own verdict. **HTTP 200 does not imply this is true** — a
    /// non-zero exit or a step error arrives with a 200 and `success: false`.
    let success: Bool
    let totalDurationMs: Int

    init(playbook: String, host: String, stepsCompleted: [PlaybookStepResult],
         success: Bool, totalDurationMs: Int) {
        self.playbook = playbook
        self.host = host
        self.stepsCompleted = stepsCompleted
        self.success = success
        self.totalDurationMs = totalDurationMs
    }

    private enum CodingKeys: String, CodingKey {
        case playbook, host, stepsCompleted, success, totalDurationMs
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        playbook = try values.decodeIfPresent(String.self, forKey: .playbook) ?? ""
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        stepsCompleted = try values.decodeIfPresent([PlaybookStepResult].self, forKey: .stepsCompleted) ?? []
        success = try values.decodeIfPresent(Bool.self, forKey: .success) ?? false
        totalDurationMs = try values.decodeIfPresent(Int.self, forKey: .totalDurationMs) ?? 0
    }
}

/// The answer to `DELETE /playbooks/{name}`.
///
/// `deleted: false` with HTTP 200 is a real answer: the name did not exist (or
/// another client removed it first). Treating the 200 as "removed" would report
/// a deletion that never happened.
struct PlaybookDeleteResult: Decodable, Equatable, Sendable {
    let deleted: Bool

    init(deleted: Bool) { self.deleted = deleted }

    private enum CodingKeys: String, CodingKey { case deleted }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deleted = try values.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
    }
}

// MARK: - Requests

/// `POST /playbooks/run`.
///
/// Every field here is part of the frozen plan the user confirms: the playbook
/// name, the one SSH host, the resolved parameters, `force`, and the audit
/// labels. Nothing is re-derived at send time.
struct PlaybookRunRequest: Encodable, Equatable, Sendable {
    var playbook: String
    var host: String
    var force: Bool = false
    var params: [String: String]? = nil
    var reason: String? = nil
    var changeId: String? = nil
    /// The caller label shown on approval cards and audit rows.
    var source: String? = "native"
}

struct PlaybookDryRunRequest: Encodable, Equatable, Sendable {
    var params: [String: String]? = nil
}

// MARK: - Request timeout

enum PlaybookTimeouts {
    /// A playbook is several commands, and each of them may wait on an approval
    /// card. The daemon's own `/exec` waits as long as the card lives, so this
    /// cannot be the shared 8-second default: a two-step run with one approval is
    /// minutes, not seconds.
    static func run(stepCount: Int) -> TimeInterval {
        let perStep: TimeInterval = 15 * 60
        return max(30 * 60, perStep * TimeInterval(max(1, stepCount)))
    }

    static let dryRun: TimeInterval = 30
    static let read: TimeInterval = 15
    static let write: TimeInterval = 20
    static let delete: TimeInterval = 20
}

// MARK: - Service

/// The playbook routes, as one protocol so the window can be driven by a test
/// double and by the real daemon through the same code path.
@MainActor
protocol PlaybookService: AnyObject {
    func listPlaybooks() async throws -> [PlaybookDocument]
    /// Saves and returns the daemon's normalised copy, so the caller shows what
    /// was stored rather than what was sent.
    func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument
    func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult
    func dryRun(playbook name: String, params: [String: String]) async throws -> PlaybookDryRun
    /// `stepCount` only sizes the network timeout: a two-step run that waits on
    /// one approval card is minutes, and the shared 8-second default would report
    /// a timeout while the daemon is still working.
    func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult
}

// MARK: - Path helpers

enum PlaybookPath {
    /// The path segment for a playbook name.
    ///
    /// Same encoder as every other path segment in this client: names may contain
    /// spaces, slashes and Chinese characters, and a raw `/` would split the path
    /// into two segments and hit a different route.
    static func segment(_ name: String) -> String {
        DaemonSettings.pathSegment(name)
    }

    static func dryRun(_ name: String) -> String {
        "/playbooks/\(segment(name))/dry-run"
    }

    static func delete(_ name: String) -> String {
        "/playbooks/\(segment(name))"
    }
}
