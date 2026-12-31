import Darwin
import Foundation

struct Connection: Decodable, Sendable {
    let host: String
    let connected: Bool
    let healthy: Bool
    let reconnecting: Bool
    let lastError: String?
    var state: String? = nil
    var activeChannels: Int? = nil
    var reusedChannels: Int? = nil
    var attempt: Attempt? = nil
    // A pooled SSH transport is distinct from an explicitly retained host.
    // Keep connected/healthy unchanged for topology, sidebar and edit guards.
    var autoReuse: AutoReuse? = nil

    struct AutoReuse: Decodable, Sendable {
        let state: String
        let activeChannels: Int
        let reusedChannels: UInt64
        let idleRemainingSecs: UInt64?
    }

    struct Attempt: Decodable, Sendable {
        let phase: String
        let hop: Int
        let hopHost: String
        let address: String
        let totalMs: UInt64
        let error: String?
        let finished: Bool
        let phases: [Phase]
    }

    struct Phase: Decodable, Sendable {
        let host: String
        let address: String
        let hop: Int
        let phase: String
        let durationMs: UInt64
        let error: String?
    }
}

struct DaemonError: LocalizedError {
    enum Kind { case diagnostic, response, resultUnknown }

    let message: String
    var status: Int? = nil
    var traceId: String? = nil
    var kind: Kind = .diagnostic
    var sftpRetryAfterSecs: Int? = nil
    var code: String? = nil
    var hostSuggestions: [String]? = nil
    var executionFailure: ExecFailureEvidence? = nil
    var transferPreviousStatus: DirectoryTransferReceipt.Status? = nil

    var errorDescription: String? {
        let detail = [status.map { "HTTP \($0)" }, message, traceId.map { L("追踪 ID \($0)") }]
            .compactMap { $0 }.joined(separator: " · ")
        let suggestions = hostSuggestions.flatMap { names in
            names.isEmpty ? nil : L("相近主机：\(names.joined(separator: ", "))")
        }
        let combined = [detail, suggestions].compactMap { $0 }.joined(separator: " · ")
        return kind == .resultUnknown ? L("结果待确认。请刷新核对。\(combined)") : combined
    }

    /// A policy refusal, not an I/O failure: the daemon rejected the source
    /// before it touched the filesystem because the host is reserved for human
    /// operators. Retrying cannot change it, so the UI must offer an
    /// explanation instead of a retry button.
    var isPolicyRefusal: Bool {
        guard status == 400 || status == 403 else { return false }
        let text = message.lowercased()
        return text.contains("restricted to human operators")
            || text.contains("仅人工")
            || text.contains("human operators")
    }

    /// The one line a person can act on. Raw HTTP detail and trace ids are
    /// diagnostics, not something to put in front of a user twice.
    var policyExplanation: String? {
        guard isPolicyRefusal else { return nil }
        return L("该主机仅允许人工操作，文件面板不会代为读写。请在终端中直接处理，或为主机调整允许来源。")
    }
}

struct DaemonSettings: Sendable {
    let directory: URL
    let address: String
    let baseURL: URL
    let cli: URL

    init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let fileManager = FileManager.default
        let override = environment["AGENT2SSH_CONFIG_DIR"]
        let path = override.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        } ?? fileManager.homeDirectoryForCurrentUser.appending(path: ".agent2ssh").path
        directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let raw = environment["AGENT2SSH_DAEMON_ADDR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        address = raw.flatMap { $0.isEmpty ? nil : $0 } ?? "127.0.0.1:7722"
        guard let parts = URLComponents(string: "http://\(address)"),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty, let port = parts.port, (1...65535).contains(port),
              let hostname = parts.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              let localHost = Self.loopback(hostname),
              let url = URL(string: "http://\(localHost):\(port)")
        else { throw DaemonError(message: "AGENT2SSH_DAEMON_ADDR must name a local daemon and port.") }
        baseURL = url
        if let helper = environment["AGENT2SSH_NATIVE_CLI"], !helper.isEmpty {
            cli = URL(fileURLWithPath: helper).standardizedFileURL
        } else {
            cli = Bundle.main.bundleURL.appending(path: "Contents/Helpers/agent2ssh")
        }
    }

    private static func loopback(_ hostname: String) -> String? {
        if hostname.lowercased() == "localhost" { return "localhost" }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, hostname, &ipv4) == 1 {
            if ipv4.s_addr == 0 { return "127.0.0.1" }
            return UInt32(bigEndian: ipv4.s_addr) >> 24 == 127 ? hostname : nil
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, hostname, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }), bytes[15] <= 1 { return "[::1]" }
        }
        return nil
    }

    static var sshDirectory: URL {
        let home = ProcessInfo.processInfo.environment["HOME"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appending(path: ".ssh", directoryHint: .isDirectory)
    }

    static func pathSegment(_ alias: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return alias.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

struct Health: Decodable, Sendable {
    let ok: Bool
    let version: String
    let pid: Int
    let configDir: String
    let capabilities: [String]?
    var revision: UUID?
    var instanceId: String? = nil
    var privilegeMethods: [String]? = nil

    func supports(_ capability: String) -> Bool { capabilities?.contains(capability) == true }
    var supportsCredentials: Bool { supports("secrets.unlock") }
}

private struct StatusReport: Decodable {
    struct Record: Decodable {
        let state: String
        let pid: Int?
    }
    struct Observation: Decodable { let state: String }
    struct Endpoint: Decodable {
        let state: String
        let pid: Int?
        let samePid: Bool?
        let configDirMatches: Bool?
    }
    let configDir: String
    let pidLock: String
    let record: Record
    let observation: Observation?
    let health: Endpoint
    let nextStep: String

    var canStart: Bool {
        record.state == "missing" && health.state == "inactive" && pidLock == "free"
    }

    func matches(_ endpoint: Health) -> Bool {
        record.state == "pid" && record.pid == endpoint.pid && observation?.state == "live"
            && health.samePid == true && health.pid == endpoint.pid && health.configDirMatches == true
    }
}

final class LocalSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

actor Daemon {
    private static let minimumMinorForMajorZero = 6

    /// SemVer compatibility check: major version 0 requires `minor >= 6`;
    /// feature gating uses `/health` capabilities. Other major versions are rejected.
    static func isCompatibleVersion(_ version: String) -> Bool {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let core = trimmed.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? ""
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]), major >= 0,
              let minor = Int(parts[1]), minor >= 0,
              let patch = Int(parts[2]), patch >= 0,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return false
        }
        return major == 0 && minor >= minimumMinorForMajorZero
    }
    private let settings: DaemonSettings
    nonisolated let remoteWorkflow: RemoteWorkflowRoute?
    private let http = Daemon.session(requestTimeout: 8)
    private let events = Daemon.session(requestTimeout: 60)
    private var discovery: Task<Health, any Error>?
    private var lastCredentials: (health: Health, token: String)?
    private var credentials: (health: Health, token: String)?

    init(settings: DaemonSettings) {
        self.settings = settings
        self.remoteWorkflow = nil
    }

    private init(settings: DaemonSettings, route: RemoteWorkflowRoute, health: Health, localToken: String) {
        self.settings = settings
        self.remoteWorkflow = route
        let binding = (health: health, token: localToken)
        self.credentials = binding
        self.lastCredentials = binding
    }

    func bindRemoteWorkflow(alias: String, registry: String, revision: UUID) async throws
        -> (Daemon, RemoteWorkflowBinding) {
        guard remoteWorkflow == nil else { throw Self.bindingChanged }
        let response = try await post(RemoteWorkflowBinding.self, "/remote-workflow/bind",
                                      body: RemoteWorkflowSelection(alias: alias, registry: registry),
                                      revision: revision, timeout: 16)
        try requireRevision(revision)
        guard let token = credentials?.token, let instance = response.health.instanceId,
              let id = UUID(uuidString: instance), response.health.ok,
              Self.isCompatibleVersion(response.health.version) else { throw Self.bindingChanged }
        var binding = response
        binding.health.revision = UUID()
        let route = RemoteWorkflowRoute(alias: alias, registry: registry, instance: id)
        return (Daemon(settings: settings, route: route, health: binding.health, localToken: token), binding)
    }

    static func session(requestTimeout: TimeInterval, resourceTimeout: TimeInterval = 7 * 24 * 3600) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: LocalSessionDelegate(), delegateQueue: nil)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }

    func prepare(allowStart: Bool = false) async throws -> Health {
        guard remoteWorkflow == nil else { throw Self.bindingChanged }
        if let discovery { return try await discovery.value }
        let task = Task {
            defer { discovery = nil }
            do {
                var (health, token) = try await find(allowStart: allowStart)
                try Task.checkCancellation()
                if let old = lastCredentials, old.health.pid == health.pid,
                   old.health.configDir == health.configDir, old.health.instanceId == health.instanceId,
                   old.token == token {
                    health.revision = old.health.revision
                } else {
                    health.revision = UUID()
                }
                let binding = (health, token)
                credentials = binding
                lastCredentials = binding
                return health
            } catch {
                credentials = nil
                throw error
            }
        }
        discovery = task
        return try await task.value
    }

    private func find(allowStart: Bool) async throws -> (Health, String) {
        do {
            return try await validatedCredentials()
        } catch let error as URLError where error.code == .cannotConnectToHost {
            // The listener may have appeared since the request was made.
        }
        let report = try await status()
        if report.health.state == "reporting" { return try await validatedCredentials() }
        guard allowStart, report.canStart || report.pidLock == "held" else {
            throw DaemonError(message: report.nextStep)
        }
        // The CLI decides whether stale identity artifacts or a competing
        // writer prevent starting. Its stdout is only used as a diagnostic.
        var startFailure: (any Error)?
        if report.canStart {
            do {
                try await runCLI(["daemon", "start"])
            } catch {
                startFailure = error
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        var delay = 100
        var lastError: (any Error)?
        repeat {
            do {
                return try await validatedCredentials()
            } catch {
                lastError = error
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(delay * 2, 1_000)
            }
        } while ContinuousClock.now < deadline
        throw startFailure ?? lastError ?? DaemonError(message: "Daemon startup timed out.")
    }

    private func validatedCredentials() async throws -> (Health, String) {
        var request = request("/health")
        request.timeoutInterval = 1
        let (data, response) = try await http.data(for: request)
        try Self.check(response, data: data)
        let health = try Self.decode(Health.self, from: data)
        let report = try await status()
        let profile = Self.canonicalPath(settings.directory.path)
        guard health.ok, Self.canonicalPath(health.configDir) == profile,
              Self.canonicalPath(report.configDir) == profile, report.matches(health)
        else { throw DaemonError(message: "Daemon endpoint, PID record or profile disagree. \(report.nextStep)") }
        guard Self.isCompatibleVersion(health.version) else {
            throw DaemonError(message: "Daemon \(health.version) is running. This build supports 0.x (>= 0.\(Self.minimumMinorForMajorZero).0).")
        }
        let tokenURL = settings.directory.appending(path: "daemon.token")
        guard let token = try? String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !token.isEmpty, !token.contains(where: { $0.isNewline })
        else { throw DaemonError(message: "The daemon profile has no usable daemon.token.") }
        return (health, token)
    }

    private static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func status() async throws -> StatusReport {
        let output = try await runCLI(["daemon", "status", "--json"])
        return try Self.decode(StatusReport.self, from: output)
    }

    @discardableResult
    private func runCLI(_ arguments: [String], confirmedConfig: String? = nil) async throws -> Data {
        guard remoteWorkflow == nil else { throw Self.bindingChanged }
        let settings = settings
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.runCLI(arguments, settings: settings, confirmedConfig: confirmedConfig)
                })
            }
        }
    }

    private static func runCLI(_ arguments: [String], settings: DaemonSettings,
                               confirmedConfig: String?) throws -> Data {
        guard FileManager.default.isExecutableFile(atPath: settings.cli.path) else {
            throw DaemonError(message: "The Agent2SSH CLI helper is missing. Build the app bundle or set AGENT2SSH_NATIVE_CLI.")
        }
        let process = Process()
        process.executableURL = settings.cli
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["AGENT2SSH_CONFIG_DIR"] = confirmedConfig ?? settings.directory.path
        environment["AGENT2SSH_DAEMON_ADDR"] = settings.address
        process.environment = environment
        let output = Pipe()
        // Keep stderr out of the JSON stream. A temporary file does not
        // block the child if a diagnostic exceeds the capacity of a pipe.
        var template = Array((NSTemporaryDirectory() + "agent2ssh-cli.XXXXXX").utf8CString)
        let fd = mkstemp(&template)
        guard fd != -1 else { throw DaemonError(message: "Could not capture CLI diagnostics.") }
        let errors = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        unlink(&template)
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        // Foundation's synchronous wait needs to stay on the launch thread.
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            try errors.seek(toOffset: 0)
            let errorBytes = try errors.read(upToCount: 2_000) ?? Data()
            let diagnostic = String(decoding: errorBytes, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw DaemonError(message: diagnostic.isEmpty ? "The daemon CLI failed." : diagnostic)
        }
        return bytes
    }

    /// Read the listener's current identity before preparing an actionable review.
    /// The existing authenticated binding is retained, and the profile is checked
    /// against both the connected daemon and the app's local configuration.
    func verifyReviewBinding(revision: UUID) async throws -> Health {
        try requireRevision(revision)
        guard let existing = credentials?.health else { throw Self.bindingChanged }
        if let remoteWorkflow {
            let current = try await get(Health.self, "/health", revision: revision, timeout: 8)
            guard current.ok, current.pid == existing.pid,
                  current.instanceId.flatMap(UUID.init(uuidString:)) == remoteWorkflow.instance else {
                throw Self.bindingChanged
            }
            return current
        }
        var request = request("/health")
        request.timeoutInterval = 3
        let (data, response) = try await http.data(for: request)
        try requireRevision(revision)
        try Self.check(response, data: data)
        let current = try Self.decode(Health.self, from: data)
        let profile = Self.canonicalPath(settings.directory.path)
        guard current.ok, current.pid == existing.pid, current.instanceId == existing.instanceId,
              Self.canonicalPath(current.configDir) == profile,
              Self.canonicalPath(existing.configDir) == profile else { throw Self.bindingChanged }
        return current
    }

    private func requireHostPrivilegeBinding(_ scope: PrivilegeDesktopScope) throws -> UUID {
        try requireRevision(scope.revision)
        guard remoteWorkflow == nil, let health = credentials?.health,
              health.supports(PrivilegeCapability.hosts), health.instanceId == scope.daemonInstanceID,
              let instance = UUID(uuidString: scope.daemonInstanceID) else { throw Self.bindingChanged }
        return instance
    }

    func verifyHostPrivilegeBinding(_ scope: PrivilegeDesktopScope) async throws {
        _ = try requireHostPrivilegeBinding(scope)
        let current = try await verifyReviewBinding(revision: scope.revision)
        guard Self.isCompatibleVersion(current.version), current.supports(PrivilegeCapability.hosts) else {
            throw Self.bindingChanged
        }
        _ = try requireHostPrivilegeBinding(scope)
    }

    /// Every host context route belongs to the current loopback service.
    /// Mutations have one dispatch and use the wire error envelope so a
    /// precondition conflict differs from an uncertain write.
    func hostContext<Response: Decodable & Sendable, Body: Encodable & Sendable>(
        _ route: HostContextRoute, _ body: Body, scope: HostContextScope
    ) async throws -> Response {
        try requireRevision(scope.revision)
        guard remoteWorkflow == nil, let health = credentials?.health,
              health.instanceId == scope.instance, route.supported(scope) else {
            throw HostContextIssue(code: "unsupported")
        }
        if route.changesState || route.management {
            _ = try await verifyReviewBinding(revision: scope.revision)
        }
        try Task.checkCancellation()
        var request = try authenticated(route.rawValue)
        // This is the local desktop's bound admin route. A V2-imported
        // connection can remain human-only and still have usable context here.
        request.setValue(scope.instance, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        request.httpBody = try encoder.encode(body)
        let uncertain = HostContextIssue(code: route.changesState || route == .receipt
                                         ? "result_unknown" : "data_unavailable")
        let result: (Data, URLResponse)
        do {
            result = try await http.data(for: request)
            try requireRevision(scope.revision)
        } catch {
            throw uncertain
        }
        let (data, response) = result
        guard let reply = response as? HTTPURLResponse else { throw uncertain }
        guard (200..<300).contains(reply.statusCode) else {
            if let issue = HostContextIssue.parse(data) { throw issue }
            if [401, 403].contains(reply.statusCode) { throw HostContextIssue(code: "forbidden") }
            let legacyCode = (try? JSONDecoder().decode(HostPrivilegeErrorCode.self, from: data))?.code
            if legacyCode == "remote_instance_changed" { throw HostContextIssue(code: "binding_conflict") }
            throw uncertain
        }
        guard let value = try? Self.decode(Response.self, from: data) else { throw uncertain }
        return value
    }

    private struct HostPrivilegeErrorCode: Decodable {
        let code: String?
    }

    private static func changedHostPrivilegeInstance(_ data: Data) -> Bool {
        (try? JSONDecoder().decode(HostPrivilegeErrorCode.self, from: data))?.code == "remote_instance_changed"
    }

    private func hostPrivilegeRequest(_ path: String, in scope: PrivilegeDesktopScope) throws -> URLRequest {
        _ = try requireHostPrivilegeBinding(scope)
        var request = try authenticated(path)
        request.setValue(scope.daemonInstanceID, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
        return request
    }

    func hostPrivilegeState(_ host: String, in scope: PrivilegeDesktopScope) async throws -> HostPrivilegeState? {
        var request = try hostPrivilegeRequest("/desktop/host-privileges/state", in: scope)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(HostPrivilegeReadBody(host: host))
        let (data, response) = try await http.data(for: request)
        _ = try requireHostPrivilegeBinding(scope)
        guard let reply = response as? HTTPURLResponse else { throw HostPrivilegeWriteIssue.rejected }
        if reply.statusCode == 404 { return nil }
        if reply.statusCode == 409, Self.changedHostPrivilegeInstance(data) { throw HostPrivilegeWriteIssue.bindingChanged }
        guard (200..<300).contains(reply.statusCode),
              let state = try? JSONDecoder().decode(HostPrivilegeState.self, from: data),
              state.host == host, !state.revision.isEmpty else { throw HostPrivilegeWriteIssue.rejected }
        return state
    }

    func observeHostPrivilegeWrite(_ names: [String], in scope: PrivilegeDesktopScope) async throws
        -> [HostPrivilegeObservation] {
        try await verifyHostPrivilegeBinding(scope)
        let request = try hostPrivilegeRequest("/hosts", in: scope)
        let (data, response) = try await http.data(for: request)
        guard let reply = response as? HTTPURLResponse, (200..<300).contains(reply.statusCode) else {
            throw HostPrivilegeWriteIssue.rejected
        }
        let hosts = try Self.decode([Host].self, from: data)
        var result: [HostPrivilegeObservation] = []
        for name in names {
            try Task.checkCancellation()
            let state = try await hostPrivilegeState(name, in: scope)
            result.append(.init(host: name, profilePresent: hosts.contains { $0.name == name },
                                suPassword: state?.suPassword))
        }
        try await verifyHostPrivilegeBinding(scope)
        return result
    }

    func writeHostPrivilege(_ write: HostWrite, plan: HostPrivilegeWritePlan, replacement: HostPrivilegeReplacement?,
                            in scope: PrivilegeDesktopScope) async throws(HostPrivilegeWriteIssue) {
        let instance: UUID
        let token: String
        let body: Data
        do {
            instance = try requireHostPrivilegeBinding(scope)
            guard let boundToken = credentials?.token else { throw Self.bindingChanged }
            token = boundToken
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            body = try encoder.encode(HostPrivilegeWriteBody(write, plan: plan, replacement: replacement))
            try Task.checkCancellation()
        } catch {
            throw .rejected
        }
        let baseURL = settings.baseURL
        let trace = UUID().uuidString
        let reply: SingleShotHTTP.Response
        do {
            // A PUT can be transparently retried by an HTTP session. This
            // request has one connection and cannot be replayed after a lost reply.
            reply = try await Task.detached(priority: .userInitiated) {
                try SingleShotHTTP.putJSON(baseURL: baseURL, path: "/desktop/host-privileges", token: token,
                                           traceId: trace, workflowInstance: instance, body: body)
            }.value
            try Task.checkCancellation()
            _ = try requireHostPrivilegeBinding(scope)
        } catch {
            throw .outcomeUnknown
        }
        switch reply.status {
        case 409 where Self.changedHostPrivilegeInstance(reply.body): throw .bindingChanged
        case 404, 409: throw .conflict
        case 400, 401, 403, 405, 422, 429: throw .rejected
        case 200..<300:
            guard let saved = try? Self.decode(Host.self, from: reply.body), saved.name == write.host.profile.name else {
                throw .outcomeUnknown
            }
        default: throw .outcomeUnknown
        }
    }

    func maintainAudit(_ plan: AuditMaintenancePlan) async throws -> AuditMaintenanceReply {
        if remoteWorkflow != nil {
            guard plan.remoteService == remoteWorkflow?.alias else { throw Self.bindingChanged }
            let reply = try await post(AuditMaintenanceReply.self, "/audit/maintenance",
                                       body: RemoteAuditMaintenanceRequest(action: plan.action,
                                                                           expectedConfigDir: plan.configDirectory),
                                       revision: plan.revision, timeout: 60)
            guard reply.ok else { throw DaemonError(message: L("daemon 未确认操作。"), kind: .resultUnknown) }
            return reply
        }
        let health = try await verifyReviewBinding(revision: plan.revision)
        guard AuditMaintenancePlan.canonicalDirectory(health.configDir) == plan.configDirectory,
              AuditMaintenancePlan.canonicalDirectory(settings.directory.path) == plan.configDirectory else {
            throw Self.bindingChanged
        }
        guard FileManager.default.isExecutableFile(atPath: settings.cli.path) else {
            throw DaemonError(message: L("随包 CLI 不可用。"), kind: .diagnostic)
        }
        try Task.checkCancellation()
        do {
            let output = try await runCLI(
                plan.arguments, confirmedConfig: plan.configDirectory)
            let reply = try Self.decode(AuditMaintenanceReply.self, from: output)
            guard reply.ok else {
                throw DaemonError(message: L("随包 CLI 未确认审计操作。"))
            }
            return reply
        } catch {
            // The helper may have changed files before returning a diagnostic.
            throw Self.uncertainMutation(error, trace: nil)
        }
    }

    func submitApproval(_ id: String, approve: Bool, revision: UUID,
                        expectedInstance: String?, rewrite: ApprovalRewriteBody? = nil) async throws -> Acknowledgment {
        if rewrite != nil, (!approve || expectedInstance == nil) {
            throw Self.bindingChanged
        }
        return try await mutateInternal(
            Acknowledgment.self,
            "/approvals/\(DaemonSettings.pathSegment(id))/\(approve ? "approve" : "reject")",
            method: "POST", body: rewrite, query: [], revision: revision, timeout: 8,
            preserveHTTPError: false, approvalInstance: expectedInstance)
    }

    private func request(_ path: String, token: String? = nil) -> URLRequest {
        // Each non-literal segment is encoded before assembly.
        let url = URL(string: settings.baseURL.absoluteString + (remoteWorkflow?.prefix ?? "") + path)!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func authenticated(_ path: String) throws -> URLRequest {
        guard let credentials else { throw DaemonError(message: "Waiting for the daemon.") }
        return request(path, token: credentials.token)
    }

    static func check(_ response: URLResponse, data: Data = Data(), traceId: String? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw DaemonError(message: "The daemon did not return an HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            struct ErrorResponse: Decodable {
                let error: String
                let traceId: String?
                let sftpRetryAfterSecs: Int?
                let code: String?
                struct Details: Decodable {
                    let hostSuggestions: Suggestions?
                    let previousStatus: DirectoryTransferReceipt.Status?
                }
                struct Suggestions: Decodable {
                    let candidates: [String]
                }
            }
            struct ErrorDetails: Decodable { let details: ErrorResponse.Details? }
            struct ExecutionDetails: Decodable {
                let details: ExecFailureEvidence?
                let timedOut: Bool?
                let partialStdout: String?
                let partialStderr: String?
                let processStopped: Bool?
            }
            let json = try? decode(ErrorResponse.self, from: data)
            let details = try? decode(ErrorDetails.self, from: data)
            let execution = try? decode(ExecutionDetails.self, from: data)
            var evidence = execution?.details
            if execution?.timedOut == true {
                if evidence == nil { evidence = ExecFailureEvidence() }
                evidence?.stdout = execution?.partialStdout
                evidence?.stderr = execution?.partialStderr
                if let stopped = execution?.processStopped {
                    evidence?.processStopped = stopped
                    evidence?.outcomeUnknown = !stopped
                }
                evidence?.outputComplete = false
            }
            // Arbitrary error details from other routes do not describe an execution.
            if evidence?.dispatched == nil && evidence?.outcomeUnknown == nil && execution?.timedOut != true {
                evidence = nil
            }
            let plain = String(data: data.prefix(1_000), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = json?.error ?? plain.flatMap { $0.isEmpty ? nil : $0 }
                ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw DaemonError(message: reason, status: http.statusCode,
                              traceId: http.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id") ?? json?.traceId ?? traceId,
                              kind: .response, sftpRetryAfterSecs: http.statusCode == 429 ? json?.sftpRetryAfterSecs : nil,
                              code: json?.code, hostSuggestions: details?.details?.hostSuggestions?.candidates,
                              executionFailure: evidence, transferPreviousStatus: details?.details?.previousStatus)
        }
    }

    func get<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, query: [URLQueryItem] = [], revision: UUID? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> T {
        let expected = revision ?? credentials?.health.revision
        do {
            return try await read(type, path, query: query, revision: expected, timeout: timeout)
        } catch let error as DaemonError where error.status == 401 && remoteWorkflow == nil {
            let health = try await prepare()
            if expected != health.revision { throw Self.bindingChanged }
            return try await read(type, path, query: query, revision: expected, timeout: timeout)
        }
    }

    private static var bindingChanged: DaemonError { DaemonError(message: L("daemon 实例已变化，请刷新。")) }

    /// A consuming GET that must be sent at most once.
    ///
    /// `GET /sessions/{id}/read` consumes the session's shared output buffer.
    /// `URLSession` retries idempotent GETs when a connection drops before the
    /// reply, which would silently read a second time. This path uses a single
    /// loopback request and reports a lost reply as an unknown outcome; no 401
    /// retry and no transport retry are performed here. The caller (the session
    /// store) handles the result and never re-reads automatically.
    func getConsuming<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, revision: UUID? = nil
    ) async throws -> T {
        let expected = revision ?? credentials?.health.revision
        try requireRevision(expected)
        guard let token = credentials?.token else {
            throw DaemonError(message: "Waiting for the daemon.")
        }
        let baseURL = settings.baseURL
        let endpoint = (remoteWorkflow?.prefix ?? "") + path
        let trace = UUID().uuidString
        try Task.checkCancellation()
        let raw = try await Task.detached(priority: .userInitiated) {
            try SingleShotHTTP.get(baseURL: baseURL, path: endpoint, token: token, traceId: trace)
        }.value
        try requireRevision(expected)
        guard let url = URL(string: baseURL.absoluteString + endpoint),
              let response = HTTPURLResponse(url: url, statusCode: raw.status,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: raw.headers) else {
            throw DaemonError(message: L("读取回复格式无效，结果未知。"), kind: .resultUnknown)
        }
        do {
            try Self.check(response, data: raw.body, traceId: trace)
            return try Self.decode(type, from: raw.body)
        } catch let error as DaemonError where (400..<500).contains(error.status ?? 0) {
            throw error
        } catch {
            throw Self.uncertainMutation(error, trace: trace)
        }
    }

    private func requireRevision(_ revision: UUID?) throws {
        guard let revision, revision == credentials?.health.revision else { throw Self.bindingChanged }
    }

    private func read<T: Decodable>(
        _ type: T.Type, _ path: String, query: [URLQueryItem], revision: UUID?,
        timeout: TimeInterval? = nil, localWorkflowInstance: String? = nil
    ) async throws -> T {
        try requireRevision(revision)
        var request = try authenticated(path)
        if let localWorkflowInstance {
            request.setValue(localWorkflowInstance, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
        }
        if let timeout { request.timeoutInterval = timeout }
        if !query.isEmpty {
            var url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            url.queryItems = query
            // axum's form decoder interprets raw + in a query as a space.
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            request.url = url.url
        }
        let (data, response) = try await http.data(for: request)
        try requireRevision(revision)
        try Self.check(response, data: data, traceId: request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id"))
        return try Self.decode(type, from: data)
    }

    /// A GET whose body is kept verbatim instead of being decoded.
    ///
    /// Used by surfaces that hand the daemon's exact bytes to the user as a
    /// file (team-config export). The instance binding and 401 retry match
    /// `get`, so a stale instance can never be mistaken for the current one.
    func getRaw(_ path: String, revision: UUID? = nil, timeout: TimeInterval = 30) async throws -> Data {
        let expected = revision ?? credentials?.health.revision
        do {
            return try await readRaw(path, revision: expected, timeout: timeout)
        } catch let error as DaemonError where error.status == 401 && remoteWorkflow == nil {
            let health = try await prepare()
            if expected != health.revision { throw Self.bindingChanged }
            return try await readRaw(path, revision: expected, timeout: timeout)
        }
    }

    private func readRaw(_ path: String, revision: UUID?, timeout: TimeInterval) async throws -> Data {
        try requireRevision(revision)
        var request = try authenticated(path)
        request.timeoutInterval = timeout
        let (data, response) = try await http.data(for: request)
        try requireRevision(revision)
        try Self.check(response, data: data, traceId: request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id"))
        return data
    }

    /// A POST whose body is sent byte-for-byte as already-validated JSON.
    ///
    static func uncertainMutation(_ error: any Error, trace: String?) -> DaemonError {
        if var server = error as? DaemonError {
            server.kind = .resultUnknown
            server.traceId = server.traceId ?? trace
            return server
        }
        return DaemonError(message: error.localizedDescription, traceId: trace, kind: .resultUnknown)
    }

    /// Team-config import must send exactly the bytes that were previewed;
    /// re-encoding a decoded tree could reorder or normalise fields. A 4xx is
    /// the daemon's refusal; anything else is a lost reply and reported as
    /// `resultUnknown` exactly like `mutate`.
    func postRaw<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, body: Data, revision: UUID? = nil,
        timeout: TimeInterval = 60, preserveHTTPError: Bool = false
    ) async throws -> T {
        let expected = revision ?? credentials?.health.revision
        try requireRevision(expected)
        var request = try authenticated(path)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("close", forHTTPHeaderField: "Connection")
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trace = request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
        try Task.checkCancellation()
        do {
            let (data, response) = try await http.data(for: request)
            try requireRevision(expected)
            try Self.check(response, data: data, traceId: trace)
            if type == EmptyResponse.self, data.isEmpty, let empty = EmptyResponse() as? T { return empty }
            return try Self.decode(type, from: data)
        } catch let error as DaemonError where error.kind == .response
            && (preserveHTTPError || (400..<500).contains(error.status ?? 0)) {
            throw error
        } catch {
            throw Self.uncertainMutation(error, trace: trace)
        }
    }

    func post<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, body: (any Encodable & Sendable)? = nil,
        revision: UUID? = nil, timeout: TimeInterval = 8,
        bindLocalInstance: Bool = false, traceId: UUID? = nil
    ) async throws -> T {
        let instance: String?
        if bindLocalInstance, remoteWorkflow == nil, credentials?.health.supports("remote.workflow") == true {
            guard let current = credentials?.health.instanceId, UUID(uuidString: current) != nil else {
                throw Self.bindingChanged
            }
            instance = current
        } else {
            instance = nil
        }
        return try await mutateInternal(type, path, method: "POST", body: body, query: [],
                                        revision: revision, timeout: timeout, preserveHTTPError: false,
                                        localWorkflowInstance: instance, traceId: traceId)
    }

    /// A POST whose body is already the exact JSON tree to send.
    ///
    /// `mutate` encodes with `.convertToSnakeCase`, which is right for typed
    /// models and wrong for a document that came *from* the daemon: a key another
    /// client wrote as `myField` would go back as `my_field`. The playbook editor
    /// keeps unknown fields verbatim, so its writes take this path — plain keys,
    /// byte-for-byte what the tree holds.
    func postJSON<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, body: JSONValue,
        revision: UUID? = nil, timeout: TimeInterval = 15,
        preserveHTTPError: Bool = false
    ) async throws -> T {
        let expected = revision ?? credentials?.health.revision
        try requireRevision(expected)
        var request = try authenticated(path)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("close", forHTTPHeaderField: "Connection")
        let encoder = JSONEncoder()
        request.httpBody = try encoder.encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let trace = request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
        try Task.checkCancellation()
        do {
            let (data, response) = try await http.data(for: request)
            try requireRevision(expected)
            try Self.check(response, data: data, traceId: trace)
            return try Self.decode(type, from: data)
        } catch let error as DaemonError where error.kind == .response
            && (preserveHTTPError || (400..<500).contains(error.status ?? 0)) {
            throw error
        } catch {
            // The write may have reached the daemon. Only a read can tell.
            throw Self.uncertainMutation(error, trace: trace)
        }
    }

    /// A POST that also carries a query string. `/forwards` reads its jump host
    /// from `?via=` only — the body's own `via` is ignored — so this route needs
    /// both a JSON body and query parameters on the same request.
    func post<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, body: (any Encodable & Sendable)?,
        query: [URLQueryItem], revision: UUID? = nil, timeout: TimeInterval = 8
    ) async throws -> T {
        try await mutate(type, path, method: "POST", body: body, query: query,
                         revision: revision, timeout: timeout)
    }

    func mutate<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, method: String, body: (any Encodable & Sendable)? = nil,
        query: [URLQueryItem] = [], revision: UUID? = nil, timeout: TimeInterval = 8,
        approvalInstance: String? = nil
    ) async throws -> T {
        try await mutateInternal(type, path, method: method, body: body, query: query,
                                 revision: revision, timeout: timeout, preserveHTTPError: false,
                                 approvalInstance: approvalInstance)
    }

    /// A write where every HTTP error response from the daemon (including
    /// 5xx) is a definitive answer that must be surfaced as-is.
    ///
    /// P3 management routes document their 500/502 failures with a JSON error
    /// and a defined outcome (for example "test failed", "previous config
    /// restored", "backup invalid"). Treating them as a lost reply would hide
    /// the reason and claim the result is unknown. Only transport failures
    /// remain `resultUnknown`.
    func mutateDefinitive<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, method: String, body: (any Encodable & Sendable)? = nil,
        query: [URLQueryItem] = [], revision: UUID? = nil, timeout: TimeInterval = 8,
        approvalInstance: String? = nil
    ) async throws -> T {
        try await mutateInternal(type, path, method: method, body: body, query: query,
                                 revision: revision, timeout: timeout, preserveHTTPError: true,
                                 approvalInstance: approvalInstance)
    }

    private func webDavDatasetInstance(revision: UUID) throws -> String? {
        try requireRevision(revision)
        guard let health = credentials?.health, health.supports(DaemonWebDavDatasetAPI.capability),
              let instance = health.instanceId, let id = UUID(uuidString: instance)
        else { throw Self.bindingChanged }
        if let remoteWorkflow {
            guard id == remoteWorkflow.instance else { throw Self.bindingChanged }
            // The broker authenticates the peer and supplies the peer instance header.
            return nil
        }
        return instance
    }

    func webDavDatasetRead<T: Decodable & Sendable>(
        _ type: T.Type, _ resource: String, revision: UUID, timeout: TimeInterval
    ) async throws -> T {
        let instance = try webDavDatasetInstance(revision: revision)
        let path = "/webdav/v2/" + resource
        do {
            return try await read(type, path, query: [], revision: revision, timeout: timeout,
                                  localWorkflowInstance: instance)
        } catch let error as DaemonError where error.status == 401 && remoteWorkflow == nil {
            let health = try await prepare()
            guard health.revision == revision else { throw Self.bindingChanged }
            return try await read(type, path, query: [], revision: revision, timeout: timeout,
                                  localWorkflowInstance: instance)
        }
    }

    func webDavDatasetSend<T: Decodable & Sendable>(
        _ type: T.Type, _ resource: String, method: String, body: any Encodable & Sendable,
        revision: UUID, timeout: TimeInterval
    ) async throws -> T {
        let instance = try webDavDatasetInstance(revision: revision)
        return try await mutateInternal(type, "/webdav/v2/" + resource, method: method, body: body,
                                        query: [], revision: revision, timeout: timeout,
                                        preserveHTTPError: true, localWorkflowInstance: instance)
    }

    private func mutateInternal<T: Decodable & Sendable>(
        _ type: T.Type, _ path: String, method: String, body: (any Encodable & Sendable)? = nil,
        query: [URLQueryItem] = [], revision: UUID? = nil, timeout: TimeInterval = 8,
        preserveHTTPError: Bool, approvalInstance: String? = nil,
        localWorkflowInstance: String? = nil, traceId: UUID? = nil
    ) async throws -> T {
        let expected = revision ?? credentials?.health.revision
        try requireRevision(expected)
        var request = try authenticated(path)
        if let traceId { request.setValue(traceId.uuidString, forHTTPHeaderField: "X-Agent2SSH-Trace-Id") }
        if !query.isEmpty {
            var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            components.queryItems = query
            // axum's form decoder reads a raw `+` in a query as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
            request.url = components.url
        }
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.setValue("close", forHTTPHeaderField: "Connection")
        if let approvalInstance {
            request.setValue(approvalInstance, forHTTPHeaderField: "X-Agent2SSH-Approval-Instance")
        }
        if let localWorkflowInstance {
            request.setValue(localWorkflowInstance, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
            // The same instance-bound middleware verifies attachment ownership
            // for both the local browser and requests forwarded through a broker.
            if path.hasPrefix("/sftp/terminal/"), path.hasSuffix("/advanced") {
                guard let requestBody = body as? SftpAdvancedRequest,
                      let host = requestBody.expectedRoute?.profiles.first?.name, !host.isEmpty else {
                    throw Self.bindingChanged
                }
                request.setValue("host=" + DaemonSettings.pathSegment(host), forHTTPHeaderField: "X-Agent2SSH-Workflow-Host")
            }
        }
        if let body {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.httpBody = try encoder.encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let trace = request.value(forHTTPHeaderField: "X-Agent2SSH-Trace-Id")
        try Task.checkCancellation()
        do {
            let (data, response) = try await http.data(for: request)
            try requireRevision(expected)
            try Self.check(response, data: data, traceId: trace)
            if type == EmptyResponse.self, data.isEmpty, let empty = EmptyResponse() as? T { return empty }
            return try Self.decode(type, from: data)
        } catch let error as DaemonError where error.kind == .response
            && (preserveHTTPError || (400..<500).contains(error.status ?? 0)) {
            throw error
        } catch {
            // The write may have reached the daemon. A read can reconcile it.
            throw Self.uncertainMutation(error, trace: trace)
        }
    }

    func eventBytes() async throws -> URLSession.AsyncBytes {
        var request = try authenticated("/events/stream")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await events.bytes(for: request)
        try Self.check(response)
        return bytes
    }

    func fileAttachmentRequest(host: String, revision: UUID, route: RemoteEditorRoutePayload) throws -> URLRequest {
        try requireRevision(revision)
        guard route.profiles.first?.name == host else { throw Self.bindingChanged }
        let prefix = remoteWorkflow == nil ? "/remote-service" : ""
        var request = try authenticated("\(prefix)/sftp-attachment?host=\(DaemonSettings.pathSegment(host))")
        if remoteWorkflow == nil {
            guard let instance = credentials?.health.instanceId, UUID(uuidString: instance) != nil,
                  credentials?.health.supports("sftp.browser.attach") == true else { throw Self.bindingChanged }
            request.setValue(instance, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
        }
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        request.setValue(try encoder.encode(route).base64EncodedString(), forHTTPHeaderField: "X-Agent2SSH-Terminal-Route")
        var components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        components.scheme = "ws"
        request.url = components.url
        return request
    }

    func localTerminalRequest(revision: UUID?, environmentID: String = "local", startDirectory: String? = nil) throws -> URLRequest {
        try requireRevision(revision)
        guard remoteWorkflow == nil, let health = credentials?.health else { throw Self.bindingChanged }
        return try Self.localTerminalHandshake(try authenticated(""), health: health, revision: revision,
                                               environmentID: environmentID, startDirectory: startDirectory)
    }

    static func localTerminalHandshake(_ authenticated: URLRequest, health: Health, revision: UUID?,
                                       environmentID: String = "local", startDirectory: String? = nil) throws -> URLRequest {
        guard let revision, health.revision == revision, health.supports("terminal.local"),
              let instance = health.instanceId, UUID(uuidString: instance) != nil,
              LocalEnvironment.isTerminalID(environmentID),
              environmentID == "local" || health.supports("terminal.local.environments"),
              authenticated.value(forHTTPHeaderField: "Authorization") != nil,
              authenticated.value(forHTTPHeaderField: "X-Agent2SSH-Terminal-Route") == nil,
              authenticated.value(forHTTPHeaderField: "X-Agent2SSH-Container-Target") == nil,
              (authenticated.value(forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance") ?? instance) == instance,
              let url = authenticated.url, url.path.isEmpty || url.path == "/",
              url.query == nil, url.fragment == nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw Self.bindingChanged
        }
        var request = authenticated
        request.setValue(instance, forHTTPHeaderField: "X-Agent2SSH-Workflow-Instance")
        components.scheme = "ws"
        if let startDirectory {
            guard health.supports("terminal.local.start_directory"),
                  startDirectory.hasPrefix("/"), !startDirectory.utf8.contains(0) else { throw Self.bindingChanged }
            request.setValue(Data(startDirectory.utf8).base64EncodedString(),
                             forHTTPHeaderField: "X-Agent2SSH-Local-Directory")
        }
        request.setValue("ctrl-c", forHTTPHeaderField: "X-Agent2SSH-Cancel-Line")
        components.path = "/local-terminal"
        components.percentEncodedQuery = "host=\(DaemonSettings.pathSegment(environmentID))"
        request.url = components.url
        return request
    }

    func terminalRequest(host: String, revision: UUID? = nil,
                         restoredRoute: RemoteEditorRoutePayload? = nil, container: ContainerCaptureTarget? = nil) throws -> URLRequest {
        try requireRevision(revision ?? credentials?.health.revision)
        let encodedHost = DaemonSettings.pathSegment(host)
        var request = try authenticated("/terminal?host=\(encodedHost)")
        request.setValue("ctrl-c", forHTTPHeaderField: "X-Agent2SSH-Cancel-Line")
        if let container {
            guard remoteWorkflow != nil, restoredRoute == nil, host == container.host else { throw Self.bindingChanged }
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.setValue(try encoder.encode(container).base64EncodedString(),
                             forHTTPHeaderField: "X-Agent2SSH-Container-Target")
        }
        if let restoredRoute {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.setValue(try encoder.encode(restoredRoute).base64EncodedString(),
                             forHTTPHeaderField: "X-Agent2SSH-Terminal-Route")
        }
        var url = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        url.scheme = "ws"
        request.url = url.url
        return request
    }

    func cancel() {
        discovery?.cancel()
        credentials = nil
        http.invalidateAndCancel()
        events.invalidateAndCancel()
    }
}
