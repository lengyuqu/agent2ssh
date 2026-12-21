import Foundation
import Testing
@testable import Agent2SSHNative

/// PM16: local execution environments.
///
/// The failure this card exists to prevent is one specific mistake: taking the
/// daemon's `id`, which is **already** the complete target (`local:probe`), and
/// prefixing it again. `local:local:probe` names nothing, and the daemon refuses
/// it — but only after the user has confirmed a run against a target the UI
/// claimed was valid. The second mistake is its mirror image: flattening a named
/// environment into `local`, which runs the command in a different shell, a
/// different directory and possibly with a different prelude.
@Suite struct PM16LocalEnvironmentTests {
    private func environment(_ json: String) throws -> LocalEnvironment {
        try Daemon.decode(LocalEnvironment.self, from: Data(json.utf8))
    }

    private func catalog(_ json: String) throws -> LocalEnvironmentCatalog {
        let response = try Daemon.decode(LocalEnvironmentsResponse.self, from: Data(json.utf8))
        return LocalEnvironmentCatalog(rows: response.environments)
    }

    // MARK: - Decoding

    /// The daemon's own ids are used verbatim: `local`, `local:zsh`, `local:probe`.
    @Test func theDaemonsIDsAreUsedVerbatim() throws {
        let response = try Daemon.decode(LocalEnvironmentsResponse.self, from: Data("""
        {"environments":[
          {"id":"local","base":"default","description":"macOS default shell (zsh)",
           "env_count":0,"source":"builtin","valid":true,"problem":null},
          {"id":"local:zsh","base":"zsh","description":"Zsh","env_count":0,
           "source":"builtin","valid":true,"problem":null},
          {"id":"local:probe","base":"sh","description":"探针环境","env_count":2,
           "source":"user","valid":true,"problem":null}]}
        """.utf8))
        #expect(response.environments.map(\.id) == ["local", "local:zsh", "local:probe"])
        let custom = try #require(response.environments.last)
        #expect(custom.isDefault == false)
        #expect(custom.isBuiltin == false)
        #expect(custom.envCount == 2)
        // The submitted target is the id, unchanged.
        #expect(custom.id == "local:probe")
    }

    /// An invalid definition is a disabled row with its reason — not a target.
    @Test func anInvalidEnvironmentIsNotSelectable() throws {
        let row = try environment("""
        {"id":"local:broken","base":"bash","description":"","env_count":0,
         "source":"user","valid":false,"problem":"base shell 'nope' is not available on this OS"}
        """)
        #expect(row.isSelectable == false)
        #expect(row.disabledReason?.contains("nope") == true)
        let catalog = LocalEnvironmentCatalog(rows: [row])
        #expect(catalog.selectable.isEmpty)
        #expect(catalog.disabled.count == 1)
        #expect(catalog.refusal(for: "local:broken")?.contains("无效") == true)
    }

    /// A whole-file parse failure shows up as a diagnostic row whose id is the
    /// file name. It must never be selectable.
    @Test func theFileDiagnosticRowIsNeverATarget() throws {
        let row = try environment("""
        {"id":"environments.toml","base":"","description":"environments.toml",
         "env_count":0,"source":"user","valid":false,
         "problem":"environments.toml could not be loaded, so no custom environments are available: bad TOML"}
        """)
        #expect(row.isDiagnostic)
        #expect(row.isSelectable == false)
        let catalog = LocalEnvironmentCatalog(rows: [row])
        #expect(catalog.refusal(for: "environments.toml")?.contains("诊断") == true)
    }

    /// Variables are a count only. The row carries no names and no values, and
    /// the detail line says "N 个环境变量" rather than listing them.
    @Test func variablesAreOnlyACount() throws {
        let row = try environment("""
        {"id":"local:probe","base":"sh","description":"探针","env_count":3,
         "source":"user","valid":true,"problem":null}
        """)
        #expect(row.detailLine.contains("3 个环境变量"))
        #expect(row.detailLine.contains("=") == false, "不得展示变量名或值")
    }

    // MARK: - Grouping

    /// The picker groups by what the rows are, keeping the daemon's order.
    @Test func theCatalogGroupsRowsInTheDaemonsOrder() throws {
        let catalog = try catalog("""
        {"environments":[
          {"id":"local","base":"default","description":"default","env_count":0,"source":"builtin","valid":true},
          {"id":"local:zsh","base":"zsh","description":"Zsh","env_count":0,"source":"builtin","valid":true},
          {"id":"local:sh","base":"sh","description":"sh","env_count":0,"source":"builtin","valid":true},
          {"id":"local:probe","base":"sh","description":"探针","env_count":1,"source":"user","valid":true},
          {"id":"local:bad","base":"nope","description":"","env_count":0,"source":"user","valid":false,"problem":"bad base"}]}
        """)
        let sections = catalog.sections
        #expect(sections.map(\.title) == ["默认本机", "内置 Shell", "自定义环境", "不可用"])
        #expect(sections[0].rows.map(\.id) == ["local"])
        #expect(sections[1].rows.map(\.id) == ["local:zsh", "local:sh"])
        #expect(sections[2].rows.map(\.id) == ["local:probe"])
        #expect(sections[3].rows.map(\.id) == ["local:bad"])
    }

    /// A daemon without the list route still offers the default target, and says
    /// why named environments are missing.
    @Test func anOldDaemonKeepsTheDefaultAndSaysWhy() {
        let catalog = LocalEnvironmentCatalog(
            rows: [], failure: "当前 daemon 没有 local-environments.list 能力，只能使用默认本机（local）。")
        #expect(catalog.selectable.isEmpty)
        #expect(catalog.failure?.contains("local-environments.list") == true)
        #expect(catalog.isUsable(id: "local") == false, "没有列表时不能凭空声称环境可用")
        #expect(catalog.refusal(for: "local:probe")?.contains("列表未能读取") == true)
    }

    // MARK: - Audit mapping

    private func host(_ name: String) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "fixture", port: 22)
    }

    private func catalogWithProbe() -> LocalEnvironmentCatalog {
        LocalEnvironmentCatalog(rows: [
            LocalEnvironment(id: "local", base: "default", description: "d", envCount: 0,
                             source: "builtin", valid: true),
            LocalEnvironment(id: "local:probe", base: "sh", description: "探针", envCount: 1,
                             source: "user", valid: true),
            LocalEnvironment(id: "local:bad", base: "nope", description: "", envCount: 0,
                             source: "user", valid: false, problem: "base 不存在"),
        ])
    }

    /// A named environment the catalog confirms maps to a typed target with the
    /// full id — not to `local`, and not to a host.
    @Test func aConfirmedNamedEnvironmentMapsPrecisely() {
        let mapping = AuditTargetMapping.of(host: "local:probe", hosts: [host("poc")],
                                           environments: catalogWithProbe())
        #expect(mapping == .namedEnvironment("local:probe"))
        #expect(mapping.target == .namedEnvironment("local:probe"))
        #expect(mapping.refusal == nil)
    }

    /// Without the catalog the environment cannot be confirmed, so the user is
    /// asked to choose — the honest answer, not a guess.
    @Test func anUnloadedCatalogRefusesTheNamedEnvironment() {
        let mapping = AuditTargetMapping.of(host: "local:probe", hosts: [host("poc")],
                                           environments: .unavailable)
        #expect(mapping.target == nil)
        guard case .unavailableEnvironment(let id, let why) = mapping else {
            Issue.record("应当拒绝，实际 \(mapping)")
            return
        }
        #expect(id == "local:probe")
        #expect(why.contains("未执行任何命令"))
        #expect(mapping.refusal?.contains("local:probe") == true)
    }

    /// A deleted environment refuses; it is never silently turned into `local`.
    @Test func aDeletedEnvironmentRefusesInsteadOfBecomingLocal() {
        let mapping = AuditTargetMapping.of(host: "local:gone", hosts: [host("poc")],
                                           environments: catalogWithProbe())
        #expect(mapping.target == nil)
        #expect(mapping.target != .local, "绝不能塌成 local")
        #expect(mapping.refusal?.contains("local:gone") == true)
    }

    /// An invalid definition refuses with the daemon's own reason.
    @Test func anInvalidDefinitionRefusesWithItsReason() {
        let mapping = AuditTargetMapping.of(host: "local:bad", hosts: [host("poc")],
                                           environments: catalogWithProbe())
        #expect(mapping.target == nil)
        #expect(mapping.refusal?.contains("base 不存在") == true)
    }

    /// `local` and an SSH host keep their meanings.
    @Test func localAndSSHHostsAreUnchanged() {
        #expect(AuditTargetMapping.of(host: "local", hosts: [host("poc")],
                                     environments: catalogWithProbe()) == .local)
        #expect(AuditTargetMapping.of(host: "poc", hosts: [host("poc")],
                                     environments: catalogWithProbe()) == .target("poc"))
        #expect(AuditTargetMapping.of(host: "Local", hosts: [],
                                     environments: catalogWithProbe()) == .missingHost("Local"))
    }

    // MARK: - Targets

    /// The submitted host field is the id itself, never re-prefixed.
    @Test func theSubmittedHostFieldIsTheIDItself() {
        #expect(SingleTarget.local.hostField == "local")
        #expect(SingleTarget.namedEnvironment("local:probe").hostField == "local:probe")
        #expect(SingleTarget.namedEnvironment("local:probe").hostField != "local:local:probe")
        #expect(SingleTarget.host("poc").hostField == "poc")
    }

    /// A named environment is a local target — it runs on the daemon's machine —
    /// but it is not the same target as `local`.
    @Test func aNamedEnvironmentIsLocalButNotLocal() {
        #expect(SingleTarget.namedEnvironment("local:probe").isLocal)
        #expect(SingleTarget.local.isLocal)
        #expect(SingleTarget.host("poc").isLocal == false)
        #expect(SingleTarget.namedEnvironment("local:probe") != SingleTarget.local)
    }
}

/// PM16: the workbench's enforcement, through the real `ExecutionModel`.
@Suite @MainActor struct PM16ExecutionModelTests {
    @MainActor
    private final class Service: ExecutionService {
        var singleRequests: [ExecutionRequest] = []
        var riskRequests: [RiskCheckRequest] = []
        var previewRequests: [ExecPreviewRequest] = []
        var catalog = LocalEnvironmentCatalog(rows: [
            LocalEnvironment(id: "local", base: "default", description: "d", envCount: 0,
                             source: "builtin", valid: true),
            LocalEnvironment(id: "local:probe", base: "sh", description: "探针", envCount: 1,
                             source: "user", valid: true),
        ])
        var catalogError: (any Error)?

        func executeSingle(_ request: ExecutionRequest, timeout: TimeInterval) async throws -> ExecResult {
            singleRequests.append(request)
            return ExecResult(host: request.host, command: request.command, exitCode: 0,
                              stdout: "ok\n", stderr: "", durationMs: 1)
        }
        func executeBatch(_ request: ExecMultiRequest, timeout: TimeInterval) async throws -> ExecMultiBatchResult {
            ExecMultiBatchResult(results: [], totalHosts: 0, successful: 0, failed: 0)
        }
        func pingHosts(_ request: PingRequest, timeout: TimeInterval) async throws -> [PingResult] { [] }
        func previewExecution(_ request: ExecPreviewRequest) async throws -> ExecPreview {
            previewRequests.append(request)
            return ExecPreview(targets: [], overallRisk: "low", requiresApproval: false)
        }
        func checkRisk(_ request: RiskCheckRequest) async throws -> RiskCheckResult {
            riskRequests.append(request)
            return RiskCheckResult(riskLevel: "low")
        }
        func hostPolicy(_ host: String) async throws -> HostPolicySummary {
            HostPolicySummary(host: host)
        }
        func localEnvironments() async throws -> LocalEnvironmentCatalog {
            if let catalogError { throw catalogError }
            return catalog
        }
    }

    private func model(_ service: Service) async -> ExecutionModel {
        // A one-millisecond debounce: these tests are about *which* request is
        // sent, and the production 300 ms window would only add sleep. The
        // assertions still wait on the real condition — a fixed sleep is what
        // makes a test pass on an idle machine and fail under load.
        let model = ExecutionModel(service: service, hosts: [
            Agent2SSHNative.Host(name: "poc", host: "127.0.0.1", user: "f", port: 22),
        ], previewDebounce: .milliseconds(1))
        await model.loadLocalEnvironments()
        return model
    }

    /// Wait for a real condition, bounded. Never a bare sleep: the preview is a
    /// debounced task, so "the request has not arrived yet" and "the request will
    /// never arrive" look identical for the first few milliseconds.
    private func waitUntil(_ label: String,
                           _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("等待超时：\(label)")
    }

    /// A named environment runs through `/local-exec` with the id it was given.
    @Test func aNamedEnvironmentSubmitsItsOwnID() async throws {
        let service = Service()
        let model = await model(service)
        model.setSingleTarget(.namedEnvironment("local:probe"))
        model.setSingleCommand("echo hello")
        #expect(model.singleValidationError == nil)
        let request = try model.makeSingleRequest()
        #expect(request.host == "local:probe")
        #expect(request.host != "local:local:probe")
    }

    /// The risk preview for a local target never calls the SSH-only route, and
    /// passes the environment id so the daemon applies that host's policy.
    @Test func aNamedEnvironmentIsClassifiedLocallyWithItsID() async throws {
        let service = Service()
        let model = await model(service)
        model.setSingleTarget(.namedEnvironment("local:probe"))
        model.setSingleCommand("echo hello")
        try await waitUntil("本机环境的风险分类") { !service.riskRequests.isEmpty }
        #expect(service.previewRequests.isEmpty, "本机环境不得走 SSH 专用的 /exec/preview")
        let risk = try #require(service.riskRequests.last)
        #expect(risk.host == "local:probe")
        #expect(model.singleRisk.localTarget)
    }

    /// `local` sends no host to `/risk/check`, exactly as before.
    @Test func theDefaultLocalTargetSendsNoHostToRiskCheck() async throws {
        let service = Service()
        let model = await model(service)
        model.setSingleTarget(.local)
        model.setSingleCommand("echo hello")
        try await waitUntil("默认本机的风险分类") { !service.riskRequests.isEmpty }
        #expect(service.riskRequests.last?.host == nil)
    }

    /// An environment that disappeared is refused, not replaced.
    @Test func aVanishedEnvironmentBlocksTheRunWithoutMovingTheTarget() async {
        let service = Service()
        let model = await model(service)
        model.setSingleTarget(.namedEnvironment("local:probe"))
        model.setSingleCommand("echo hello")
        #expect(model.singleValidationError == nil)

        // The definition was deleted; a refresh no longer lists it.
        service.catalog = LocalEnvironmentCatalog(rows: [
            LocalEnvironment(id: "local", base: "default", description: "d", envCount: 0,
                             source: "builtin", valid: true),
        ])
        await model.loadLocalEnvironments()

        #expect(model.singleTarget == .namedEnvironment("local:probe"),
                "目标必须留在原处，不能回退到 local 或 SSH 主机")
        #expect(model.singleValidationError?.contains("local:probe") == true)
        #expect(model.singleFormError?.contains("local:probe") == true)
    }

    /// A read failure keeps the previously known rows: a transient error is not
    /// a deletion.
    @Test func aReadFailureDoesNotEraseKnownEnvironments() async {
        let service = Service()
        let model = await model(service)
        #expect(model.localEnvironments.isUsable(id: "local:probe"))

        service.catalogError = DaemonError(message: "connection reset", status: nil)
        await model.loadLocalEnvironments()
        #expect(model.localEnvironments.isUsable(id: "local:probe"), "读取失败不等于环境消失")
        #expect(model.localEnvironmentsError != nil)
    }

    /// A 403 says so instead of looking like an empty list.
    @Test func anUnauthorizedReadExplainsItself() async {
        let service = Service()
        service.catalogError = DaemonError(message: "admin token required", status: 403)
        let model = await model(service)
        #expect(model.localEnvironmentsError?.contains("管理权限") == true)
        // The default target still works: it needs no definition.
        model.setSingleTarget(.local)
        model.setSingleCommand("echo hi")
        #expect(model.singleValidationError == nil)
    }
}
