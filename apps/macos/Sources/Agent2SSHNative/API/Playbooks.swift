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
    var runtimeVariables: [String] = []

    init(step: Int, commandTemplate: String, commandResolved: String, paramsUsed: [String]) {
        self.step = step
        self.commandTemplate = commandTemplate
        self.commandResolved = commandResolved
        self.paramsUsed = paramsUsed
    }

    private enum CodingKeys: String, CodingKey {
        case step, commandTemplate, commandResolved, paramsUsed, runtimeVariables
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        step = try values.decodeIfPresent(Int.self, forKey: .step) ?? 0
        commandTemplate = try values.decodeIfPresent(String.self, forKey: .commandTemplate) ?? ""
        commandResolved = try values.decodeIfPresent(String.self, forKey: .commandResolved) ?? ""
        paramsUsed = try values.decodeIfPresent([String].self, forKey: .paramsUsed) ?? []
        runtimeVariables = try values.decodeIfPresent([String].self, forKey: .runtimeVariables) ?? []
    }

    /// Placeholders the daemon left in the resolved command.
    ///
    /// `{{name}}` survives resolution when the parameter has no value, no
    /// default and is not required. The daemon will run the template literally in
    /// that case, so it has to be visible before the user confirms.
    var unresolvedPlaceholders: [String] {
        PlaybookDraft.placeholders(in: commandResolved).filter { value in
            !runtimeVariables.contains { value == "output:" + $0 }
        }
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
struct BackgroundPlaybookSummary: Decodable, Sendable, Identifiable {
    let runId: UUID
    let host: String
    let playbook: String
    let finished: Bool
    var id: UUID { runId }
}

struct BackgroundPlaybookList: Decodable, Sendable { let runs: [BackgroundPlaybookSummary] }

struct BackgroundPlaybookRun: Decodable, Sendable {
    struct Outcome: Decodable, Sendable {
        let result: PlaybookRunResult?
        let status: Int?
        let error: SharedOperationError?
    }
    let runId: UUID
    let finished: Bool
    let outcome: Outcome?
    var progress: [AuditEntry]? = nil
}

struct PlaybookRunRequest: Encodable, Equatable, Sendable {
    var playbook: String
    var host: String
    var force: Bool = false
    var params: [String: String]? = nil
    var reason: String? = nil
    var changeId: String? = nil
    /// The caller label shown on approval cards and audit rows.
    var source: String? = "native"
    /// The exact definition the preview and confirmation were made from.
    ///
    /// The daemon (capability `playbooks.run_expected`) compares this with the
    /// stored playbook before risk analysis, approval or execution, refuses a
    /// mismatch with 409, and otherwise executes this same snapshot. Without it
    /// the daemon would run whatever is stored at execution time — which is how
    /// an edit after the preview turned into commands nobody previewed.
    var expectedPlaybook: JSONValue? = nil
    var expectedRoute: RemoteEditorRoutePayload? = nil

    /// The request as an exact JSON tree, posted through `Daemon.postJSON`.
    ///
    /// `Daemon.mutate` encodes with `.convertToSnakeCase`, which would rewrite
    /// keys inside `expected_playbook` (including unknown fields the editor is
    /// required to preserve verbatim), so the run body is built by hand.
    var jsonBody: JSONValue {
        var object: [String: JSONValue] = [
            "playbook": .string(playbook),
            "host": .string(host),
            "force": .bool(force),
        ]
        if let params {
            object["params"] = .object(params.mapValues { .string($0) })
        }
        if let reason { object["reason"] = .string(reason) }
        if let changeId { object["change_id"] = .string(changeId) }
        if let source { object["source"] = .string(source) }
        if let expectedPlaybook { object["expected_playbook"] = expectedPlaybook }
        return .object(object)
    }
}

struct PlaybookDryRunRequest: Encodable, Equatable, Sendable {
    var params: [String: String]? = nil
    /// The exact definition the preview must resolve against.
    ///
    /// A preview sent by name alone is how the client once displayed B (what
    /// the daemon happened to store) and then linked that answer to local A.
    /// With this field the daemon compares it against the one snapshot it
    /// resolves from and refuses a mismatch with 409 before returning steps.
    var expectedPlaybook: JSONValue? = nil

    /// The exact JSON tree for `POST /playbooks/{name}/dry-run`.
    ///
    /// Built by hand and posted through `Daemon.postJSON`: `Daemon.mutate`
    /// encodes with `.convertToSnakeCase`, which would rewrite keys inside the
    /// expected document (unknown fields included).
    var jsonBody: JSONValue {
        var object: [String: JSONValue] = [:]
        if let params {
            object["params"] = .object(params.mapValues { .string($0) })
        }
        if let expectedPlaybook {
            object["expected_playbook"] = expectedPlaybook
        }
        return .object(object)
    }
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
    /// Whether the daemon verifies `expected_playbook` against the stored
    /// definition on `/playbooks/run` (`playbooks.run_expected`). A daemon
    /// without it cannot close the gap between preview and execution, so the
    /// client refuses to send a run instead of quietly weakening the
    /// confirmation.
    var supportsPlaybookRunGuard: Bool { get }
    /// Whether the daemon verifies `expected_playbook` on
    /// `/playbooks/{name}/dry-run` (`playbooks.dry_run_expected`). Independent
    /// of `supportsPlaybookRunGuard`: a daemon with only the run guard does
    /// not protect what a preview displays, so the two must not be conflated.
    var supportsPlaybookDryRunGuard: Bool { get }
    var supportsPlaybookRuntimeVariables: Bool { get }
    var needsBoundPlaybookRoute: Bool { get }
    func playbookRoute(for host: String) -> RemoteEditorRoutePayload?
    func listPlaybooks() async throws -> [PlaybookDocument]
    /// Saves and returns the daemon's normalised copy, so the caller shows what
    /// was stored rather than what was sent.
    func savePlaybook(_ document: PlaybookDocument) async throws -> PlaybookDocument
    func savePlaybook(_ document: PlaybookDocument, expected: PlaybookDocument?) async throws -> PlaybookDocument
    func deletePlaybook(named name: String) async throws -> PlaybookDeleteResult
    /// `expected` is the document the preview must resolve against, or nil
    /// only in the explicit degraded mode used against a daemon without
    /// `playbooks.dry_run_expected` (which can never be run afterwards).
    func dryRun(playbook name: String, params: [String: String],
                expected: PlaybookDocument?) async throws -> PlaybookDryRun
    /// `stepCount` only sizes the network timeout: a two-step run that waits on
    /// one approval card is minutes, and the shared 8-second default would report
    /// a timeout while the daemon is still working.
    func runPlaybook(_ request: PlaybookRunRequest, stepCount: Int) async throws -> PlaybookRunResult
}

extension PlaybookService {
    /// Test doubles model a current daemon unless they opt out.
    var supportsPlaybookRunGuard: Bool { true }
    var supportsPlaybookDryRunGuard: Bool { true }
    var supportsPlaybookRuntimeVariables: Bool { false }
    var needsBoundPlaybookRoute: Bool { false }
    func playbookRoute(for host: String) -> RemoteEditorRoutePayload? { nil }
    func savePlaybook(_ document: PlaybookDocument, expected: PlaybookDocument?) async throws -> PlaybookDocument {
        try await savePlaybook(document)
    }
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
