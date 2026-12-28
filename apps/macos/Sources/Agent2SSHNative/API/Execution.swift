import Foundation

// MARK: - Requests

struct ExecutionRequest: Encodable, Equatable, Sendable {
    var host: String
    var command: String
    var force: Bool = false
    var timeoutSecs: Int? = nil
    var stdin: String? = nil
    var maxOutputBytes: Int? = nil
    var reason: String? = nil
    var changeId: String? = nil
    var sideEffect: String? = nil
    /// The daemon treats this as the caller label shown on approval cards and
    /// audit rows. "desktop" is refused for remote HTTP callers; "native" is
    /// the honest label for this app.
    var source: String? = "native"
    var requestId: String? = nil
    var expectedRoute: RemoteEditorRoutePayload? = nil
    var containerTarget: ContainerCaptureTarget? = nil
}

struct ExecutionStrategy: Encodable, Equatable, Sendable {
    var concurrency: Int? = nil
    var maxFailures: Int? = nil
    var batchSize: Int? = nil
    var pauseBetweenBatchesSecs: Int? = nil

    var isEmpty: Bool {
        concurrency == nil && maxFailures == nil && batchSize == nil && pauseBetweenBatchesSecs == nil
    }
}

struct ExecMultiRequest: Encodable, Equatable, Sendable {
    var hosts: [String]
    var command: String
    var force: Bool = false
    var timeoutSecs: Int? = nil
    var tags: [String]? = nil
    var strategy: ExecutionStrategy? = nil
    var reason: String? = nil
    var changeId: String? = nil
    var source: String? = "native"
    var requestId: String? = nil
    var strictPreflight: Bool? = nil
    var grouped: Bool? = nil
    var expectedRoutes: [RemoteEditorRoutePayload]? = nil
    // No stdin / maxOutputBytes / sideEffect: /exec-multi does not read them.
}

struct PingRequest: Encodable, Equatable, Sendable {
    var hosts: [String]
    var timeoutSecs: Int? = nil
    var expectedRoutes: [RemoteEditorRoutePayload]? = nil
}

struct ExecPreviewRequest: Encodable, Equatable, Sendable {
    var host: String? = nil
    var hosts: [String]? = nil
    var command: String
    var timeoutSecs: Int? = nil
    var tags: [String]? = nil
}

struct RiskCheckRequest: Encodable, Equatable, Sendable {
    var command: String
    var host: String? = nil
}

// MARK: - Responses

struct ExecResult: Decodable, Equatable, Sendable {
    let host: String
    let command: String
    let exitCode: Int?
    let stdout: String
    let stderr: String
    let durationMs: Int
    let riskLevel: String
    let truncated: Bool
    let droppedBytes: Int
    let sideEffect: String?
    let riskUnclassified: Bool?

    init(host: String, command: String, exitCode: Int?, stdout: String, stderr: String,
         durationMs: Int, riskLevel: String = "low", truncated: Bool = false,
         droppedBytes: Int = 0, sideEffect: String? = nil, riskUnclassified: Bool? = nil) {
        self.host = host
        self.command = command
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMs = durationMs
        self.riskLevel = riskLevel
        self.truncated = truncated
        self.droppedBytes = droppedBytes
        self.sideEffect = sideEffect
        self.riskUnclassified = riskUnclassified
    }

    private enum CodingKeys: String, CodingKey {
        case host, command, exitCode, stdout, stderr, durationMs, riskLevel
        case truncated, droppedBytes, sideEffect, riskUnclassified
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        command = try values.decodeIfPresent(String.self, forKey: .command) ?? ""
        exitCode = try values.decodeIfPresent(Int.self, forKey: .exitCode)
        stdout = try values.decodeIfPresent(String.self, forKey: .stdout) ?? ""
        stderr = try values.decodeIfPresent(String.self, forKey: .stderr) ?? ""
        durationMs = try values.decodeIfPresent(Int.self, forKey: .durationMs) ?? 0
        riskLevel = try values.decodeIfPresent(String.self, forKey: .riskLevel) ?? ""
        truncated = try values.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        droppedBytes = try values.decodeIfPresent(Int.self, forKey: .droppedBytes) ?? 0
        sideEffect = try values.decodeIfPresent(String.self, forKey: .sideEffect)
        riskUnclassified = try values.decodeIfPresent(Bool.self, forKey: .riskUnclassified)
    }

    /// Only an explicit zero exit is success. A missing exit code is not 0.
    var exitedZero: Bool { exitCode == 0 }
    var isTruncated: Bool { truncated || droppedBytes > 0 }
}

struct ExecFailureEvidence: Decodable, Equatable, Sendable {
    var dispatched: Bool?
    var outcomeUnknown: Bool?
    var processStopped: Bool?
    var outputComplete: Bool?
    var stdout: String?
    var stderr: String?
    var truncated: Bool?
    var droppedBytes: Int?
}

struct ExecMultiResult: Decodable, Equatable, Sendable {
    let host: String
    let result: ExecResult?
    let error: String?
    var errorDetails: ExecFailureEvidence? = nil

    init(host: String, result: ExecResult?, error: String?, errorDetails: ExecFailureEvidence? = nil) {
        self.host = host
        self.result = result
        self.error = error
        self.errorDetails = errorDetails
    }

    private enum CodingKeys: String, CodingKey { case host, result, error, errorDetails }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        result = try values.decodeIfPresent(ExecResult.self, forKey: .result)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        errorDetails = try values.decodeIfPresent(ExecFailureEvidence.self, forKey: .errorDetails)
    }

    var isFailure: Bool {
        error != nil || result == nil || result?.exitCode != 0
    }
}

struct ExecMultiBatchResult: Decodable, Equatable, Sendable {
    let results: [ExecMultiResult]
    let totalHosts: Int
    let successful: Int
    let failed: Int
    let skipped: Int
    let stoppedEarly: Bool
    let batchesExecuted: Int
    let totalDurationMs: Int

    init(results: [ExecMultiResult], totalHosts: Int, successful: Int, failed: Int,
         skipped: Int = 0, stoppedEarly: Bool = false, batchesExecuted: Int = 1,
         totalDurationMs: Int = 0) {
        self.results = results
        self.totalHosts = totalHosts
        self.successful = successful
        self.failed = failed
        self.skipped = skipped
        self.stoppedEarly = stoppedEarly
        self.batchesExecuted = batchesExecuted
        self.totalDurationMs = totalDurationMs
    }

    private struct Group: Decodable {
        let stdout: String
        let stderr: String
        let members: [ExecMultiResult]
    }

    private enum CodingKeys: String, CodingKey {
        case groups
        case results, totalHosts, successful, failed, skipped
        case stoppedEarly, batchesExecuted, totalDurationMs
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let ungrouped = try values.decodeIfPresent([ExecMultiResult].self, forKey: .results) ?? []
        let groups = try values.decodeIfPresent([Group].self, forKey: .groups) ?? []
        results = ungrouped + groups.flatMap { group in
            group.members.map { member in
                guard let value = member.result else { return member }
                return ExecMultiResult(host: member.host,
                    result: ExecResult(host: value.host, command: value.command,
                        exitCode: value.exitCode, stdout: group.stdout, stderr: group.stderr,
                        durationMs: value.durationMs, riskLevel: value.riskLevel,
                        truncated: value.truncated, droppedBytes: value.droppedBytes,
                        sideEffect: value.sideEffect, riskUnclassified: value.riskUnclassified),
                    error: member.error, errorDetails: member.errorDetails)
            }
        }
        totalHosts = try values.decodeIfPresent(Int.self, forKey: .totalHosts) ?? 0
        successful = try values.decodeIfPresent(Int.self, forKey: .successful) ?? 0
        failed = try values.decodeIfPresent(Int.self, forKey: .failed) ?? 0
        skipped = try values.decodeIfPresent(Int.self, forKey: .skipped) ?? 0
        stoppedEarly = try values.decodeIfPresent(Bool.self, forKey: .stoppedEarly) ?? false
        batchesExecuted = try values.decodeIfPresent(Int.self, forKey: .batchesExecuted) ?? 0
        totalDurationMs = try values.decodeIfPresent(Int.self, forKey: .totalDurationMs) ?? 0
    }
}

struct PingResult: Decodable, Equatable, Sendable {
    let host: String
    let reachable: Bool
    let latencyMs: Int?
    let error: String?

    // Local correlation for the shared /ping request, never decoded from a host response.
    var traceId: String? = nil

    init(host: String, reachable: Bool, latencyMs: Int?, error: String?, traceId: String? = nil) {
        self.traceId = traceId
        self.host = host
        self.reachable = reachable
        self.latencyMs = latencyMs
        self.error = error
    }

    private enum CodingKeys: String, CodingKey { case host, reachable, latencyMs, error }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        reachable = try values.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        latencyMs = try values.decodeIfPresent(Int.self, forKey: .latencyMs)
        error = try values.decodeIfPresent(String.self, forKey: .error)
    }
}

struct ExecPreviewTarget: Decodable, Equatable, Sendable {
    let host: String
    let hostAddress: String?
    let command: String?
    let riskLevel: String
    let needsForce: Bool
    let blocked: Bool
    let jumpHost: String?
    let timeoutSecs: Int?

    init(host: String, hostAddress: String? = nil, command: String? = nil,
         riskLevel: String, needsForce: Bool = false, blocked: Bool = false,
         jumpHost: String? = nil, timeoutSecs: Int? = nil) {
        self.host = host
        self.hostAddress = hostAddress
        self.command = command
        self.riskLevel = riskLevel
        self.needsForce = needsForce
        self.blocked = blocked
        self.jumpHost = jumpHost
        self.timeoutSecs = timeoutSecs
    }

    private enum CodingKeys: String, CodingKey {
        case host, hostAddress, command, riskLevel, needsForce, blocked, jumpHost, timeoutSecs
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        hostAddress = try values.decodeIfPresent(String.self, forKey: .hostAddress)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        riskLevel = try values.decodeIfPresent(String.self, forKey: .riskLevel) ?? "low"
        needsForce = try values.decodeIfPresent(Bool.self, forKey: .needsForce) ?? false
        blocked = try values.decodeIfPresent(Bool.self, forKey: .blocked) ?? false
        jumpHost = try values.decodeIfPresent(String.self, forKey: .jumpHost)
        timeoutSecs = try values.decodeIfPresent(Int.self, forKey: .timeoutSecs)
    }
}

struct ExecPreview: Decodable, Equatable, Sendable {
    let targets: [ExecPreviewTarget]
    let overallRisk: String
    let requiresApproval: Bool
    let warnings: [String]

    init(targets: [ExecPreviewTarget], overallRisk: String, requiresApproval: Bool,
         warnings: [String] = []) {
        self.targets = targets
        self.overallRisk = overallRisk
        self.requiresApproval = requiresApproval
        self.warnings = warnings
    }

    private enum CodingKeys: String, CodingKey { case targets, overallRisk, requiresApproval, warnings }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        targets = try values.decodeIfPresent([ExecPreviewTarget].self, forKey: .targets) ?? []
        overallRisk = try values.decodeIfPresent(String.self, forKey: .overallRisk) ?? "low"
        requiresApproval = try values.decodeIfPresent(Bool.self, forKey: .requiresApproval) ?? false
        warnings = try values.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

struct RiskCheckResult: Decodable, Equatable, Sendable {
    let riskLevel: String
    let matchedRule: String?

    init(riskLevel: String, matchedRule: String? = nil) {
        self.riskLevel = riskLevel
        self.matchedRule = matchedRule
    }

    private enum CodingKeys: String, CodingKey { case riskLevel, matchedRule }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        riskLevel = try values.decodeIfPresent(String.self, forKey: .riskLevel) ?? "low"
        matchedRule = try values.decodeIfPresent(String.self, forKey: .matchedRule)
    }
}

struct HostPolicySummary: Decodable, Equatable, Sendable {
    let host: String
    let aiAllowed: Bool?
    let riskOverride: String?
    let low: String?
    let medium: String?
    let high: String?
    let policies: [String]
    let blockedPatterns: [String]

    init(host: String, aiAllowed: Bool? = nil, riskOverride: String? = nil,
         low: String? = nil, medium: String? = nil, high: String? = nil,
         policies: [String] = [], blockedPatterns: [String] = []) {
        self.host = host
        self.aiAllowed = aiAllowed
        self.riskOverride = riskOverride
        self.low = low
        self.medium = medium
        self.high = high
        self.policies = policies
        self.blockedPatterns = blockedPatterns
    }

    private enum CodingKeys: String, CodingKey {
        case host, aiAllowed, riskOverride, low, medium, high, policies, blockedPatterns
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        host = try values.decodeIfPresent(String.self, forKey: .host) ?? ""
        aiAllowed = try values.decodeIfPresent(Bool.self, forKey: .aiAllowed)
        riskOverride = try values.decodeIfPresent(String.self, forKey: .riskOverride)
        low = try values.decodeIfPresent(String.self, forKey: .low)
        medium = try values.decodeIfPresent(String.self, forKey: .medium)
        high = try values.decodeIfPresent(String.self, forKey: .high)
        policies = try values.decodeIfPresent([String].self, forKey: .policies) ?? []
        blockedPatterns = try values.decodeIfPresent([String].self, forKey: .blockedPatterns) ?? []
    }

    /// Whether a host policy can gate a command at this risk. `conditional`
    /// depends on the command, so it is "can require", not a promise.
    func canRequireApproval(forRisk risk: String) -> Bool {
        let mode: String? = switch risk {
        case "low": low
        case "medium": medium
        case "high": high
        default: nil
        }
        return mode == "required" || mode == "conditional"
    }

    static func approvalModeLabel(_ value: String?) -> String {
        switch value {
        case "required": L("需要审批")
        case "conditional": L("按命令审批")
        case "auto": L("自动放行")
        default: L("未知")
        }
    }
}

@MainActor
protocol ExecutionService: AnyObject {
    func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult
    func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult
    func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult]
    func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview
    func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult
    func hostPolicy(_ host: String) async throws -> HostPolicySummary
    /// `GET /local-environments` (PM16). A daemon without
    /// `local-environments.list` reports a catalog with no rows and a reason, so
    /// the workbench keeps its plain `local` target and says named environments
    /// are unavailable rather than pretending the list is empty.
    func localEnvironments() async throws -> LocalEnvironmentCatalog
}
