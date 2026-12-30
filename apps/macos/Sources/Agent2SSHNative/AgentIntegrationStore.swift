import Foundation
import Observation

/// Result of one integration mutation attempt.
///
/// `rejected` means nothing was sent (stale instance, stale target, already
/// consumed confirmation or a busy section); `unknown` means the request was
/// sent but its reply was lost, so the caller must re-read instead of retrying.
enum IntegrationOutcome: Equatable, Sendable {
    case completed
    case rejected(String)
    case failed(String)
    case unknown(String)
}

/// Settings → Agent 集成: MCP clients, the CLI on `PATH`, and Agent Skills.
///
/// One store for the three sections because they share a lifetime (a daemon
/// instance) and a page, but **three independent states**: a failed MCP read must
/// not blank the CLI panel, and a missing `cli.path` capability must not hide a
/// working MCP list. Every write is bound to the revision it started on, and every
/// write is followed by a re-read — the daemon's answer is what the UI shows, never
/// the button that was pressed.
@MainActor @Observable
final class AgentIntegrationStore {
    private(set) var guided: GuidedSetup?
    private(set) var guidedBusy = false
    private(set) var guidedError: String?
    var supportsGuided: Bool { capabilities.contains("integrations.guided") }

    func refreshGuided() async {
        guard supportsGuided, !guidedBusy, let (daemon, revision) = service() else { return }
        let started = generation
        guidedBusy = true
        defer { if started == generation { guidedBusy = false } }
        do {
            let language = Localization.shared.currentLanguage() == .en ? "en" : "zh"
            let setup = try await daemon.get(GuidedSetup.self, "/integrations/guided",
                query: [URLQueryItem(name: "lang", value: language)], revision: revision)
            guard started == generation else { return }
            guided = setup
            guidedError = nil
        } catch {
            guard started == generation else { return }
            guided = nil
            guidedError = error.localizedDescription
        }
    }

    func forgetReport(_ row: GuidedSetup.Report, instance: UUID) async {
        guard instance == instanceToken, supportsGuided, !guidedBusy,
              guided?.reports.contains(row) == true, let (daemon, revision) = service() else { return }
        guidedBusy = true
        do {
            _ = try await daemon.mutate(Bool.self, "/integrations/guided/\(row.receipt.uuidString)",
                                        method: "DELETE", revision: revision)
        } catch {
            guard instance == instanceToken else { return }
            guidedBusy = false
            guided = nil
            guidedError = L("请刷新回报以核对结果。") + " " + error.localizedDescription
            return
        }
        guard instance == instanceToken else { return }
        guidedBusy = false
        await refreshGuided()
    }

    // MARK: - MCP
    private(set) var mcpClients: [McpClient] = []
    private(set) var mcpAvailability = IntegrationAvailability.offline
    private(set) var mcpLoading = false
    /// The client id whose write is in flight. One at a time, and the id is frozen
    /// so a slow reply cannot be attributed to whatever the user clicked next.
    private(set) var mcpBusy: String?
    /// The action in flight, for the row to say "配置中" vs "重绑中".
    private(set) var mcpBusyAction: McpAction?
    /// A write whose reply was lost. The row offers a re-read, never a retry.
    private(set) var mcpUncertain: [String: String] = [:]
    private(set) var mcpError: String?

    // MARK: - CLI PATH
    private(set) var cliPath: CliPathState?
    private(set) var cliAvailability = IntegrationAvailability.offline
    private(set) var cliLoading = false
    private(set) var cliBusy = false
    private(set) var cliUncertain = false
    private(set) var cliError: String?

    // MARK: - Skills
    private(set) var skills: [SkillHarness] = []
    private(set) var skillsAvailability = IntegrationAvailability.offline
    private(set) var skillsLoading = false
    private(set) var skillsBusy: String?
    private(set) var skillsBusyAction: SkillAction?
    private(set) var skillsUncertain: [String: String] = [:]
    private(set) var skillsError: String?

    /// An observable token that changes whenever the bound daemon instance (or
    /// its capability set) changes. Views watch it to dismiss stale confirmation
    /// dialogs and reload the new instance's real state.
    private(set) var instanceToken = UUID()
    /// The user-visible explanation for an invalidated confirmation. Set on an
    /// instance change and when a stale plan is rejected at execution time.
    private(set) var confirmationNotice: String?

    enum McpAction: String, Sendable { case configure, rebind, uninstall }
    enum SkillAction: String, Sendable { case install, uninstall }

    /// Immutable identity of the binding a confirmation was constructed against.
    /// A plan that cannot prove it still belongs to this exact instance is never
    /// allowed to send a write, even when called directly from model code.
    struct PlanBinding: Equatable, Sendable {
        let revision: UUID?
        let generation: UUID?
        let daemon: ObjectIdentifier?
        let capabilities: Set<String>

        /// A legacy / unbound confirmation has no identity to verify, so it must
        /// always be refused.
        static let unbound = PlanBinding(revision: nil, generation: nil, daemon: nil, capabilities: [])
    }

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var capabilities: Set<String> = []
    @ObservationIgnored private var generation = UUID()
    /// Confirmation ids already claimed for execution. One confirmation can write
    /// at most once, even if the caller ignores the first result and retries.
    @ObservationIgnored private var consumedConfirmationIds: Set<UUID> = []
    /// Monotonic section epochs: a read that started before a write (or before a
    /// newer read) cannot overwrite the newer state when its reply arrives late.
    @ObservationIgnored private var mcpEpoch = 0
    @ObservationIgnored private var cliEpoch = 0
    @ObservationIgnored private var skillsEpoch = 0

    func bind(_ daemon: Daemon?, revision: UUID?, capabilities: Set<String>) {
        // A different instance invalidates everything: the ids, the paths and the
        // in-flight writes all belonged to the old one.
        let wasBound = self.revision != nil || self.daemon != nil
        let instanceChanged = self.revision != revision || self.daemon !== daemon
            || self.capabilities != capabilities
        self.daemon = daemon
        self.revision = revision
        self.capabilities = capabilities
        if instanceChanged {
            generation = UUID()
            reset()
            instanceToken = UUID()
            mcpEpoch += 1
            cliEpoch += 1
            skillsEpoch += 1
            if wasBound {
                confirmationNotice = L("daemon 实例已变化，之前未确认的操作已失效，请重新读取当前状态后重新发起。")
            }
        }
    }

    private func reset() {
        guided = nil
        guidedBusy = false
        guidedError = nil
        mcpClients = []
        mcpAvailability = .offline
        mcpLoading = false
        mcpBusy = nil
        mcpBusyAction = nil
        mcpUncertain = [:]
        mcpError = nil
        cliPath = nil
        cliAvailability = .offline
        cliLoading = false
        cliBusy = false
        cliUncertain = false
        cliError = nil
        skills = []
        skillsAvailability = .offline
        skillsLoading = false
        skillsBusy = nil
        skillsBusyAction = nil
        skillsUncertain = [:]
        skillsError = nil
        confirmationNotice = nil
    }

    private func supports(_ capability: AgentCapability) -> Bool {
        capabilities.contains(capability.rawValue)
    }

    private func service() -> (Daemon, UUID)? {
        guard let daemon, let revision, revision == self.revision else { return nil }
        return (daemon, revision)
    }

    /// Capture the current instance identity for a new confirmation and clear the
    /// previous expiry notice (the user is starting a fresh action).
    func captureBindingForConfirmation() -> PlanBinding {
        confirmationNotice = nil
        let bound = service() != nil
        return PlanBinding(
            revision: bound ? revision : nil,
            generation: bound ? generation : nil,
            daemon: daemon.map(ObjectIdentifier.init),
            capabilities: capabilities)
    }

    private func isCurrent(_ frozen: PlanBinding) -> Bool {
        guard let frozenRevision = frozen.revision,
              let frozenGeneration = frozen.generation,
              let frozenDaemon = frozen.daemon,
              let daemon = self.daemon,
              ObjectIdentifier(daemon) == frozenDaemon,
              frozenRevision == revision,
              frozenGeneration == generation,
              frozen.capabilities == capabilities,
              service() != nil
        else { return false }
        return true
    }

    /// Map a failure onto the section's availability, so "no permission" and
    /// "nothing installed" never look the same.
    func availability(for error: any Error,
                      _ capability: AgentCapability) -> IntegrationAvailability {
        guard let daemonError = error as? DaemonError else {
            return .failed(error.localizedDescription)
        }
        if daemonError.status == 403 { return .unauthorized(daemonError.message) }
        if daemonError.status == 404 { return .unsupported }
        if daemonError.status == nil { return .offline }
        return .failed(daemonError.localizedDescription)
    }

    // MARK: - MCP

    func refreshMcp() async {
        guard let (daemon, revision) = service() else {
            mcpAvailability = .offline
            return
        }
        guard supports(.mcp) else {
            mcpAvailability = .unsupported
            mcpClients = []
            return
        }
        let started = generation
        mcpEpoch += 1
        let readEpoch = mcpEpoch
        mcpLoading = true
        defer {
            if started == generation, readEpoch == mcpEpoch { mcpLoading = false }
        }
        do {
            let clients = try await daemon.get([McpClient].self, "/integrations/mcp",
                                               revision: revision)
            guard started == generation, readEpoch == mcpEpoch,
                  revision == self.revision else { return }
            mcpClients = clients
            mcpAvailability = .ready
            mcpError = nil
        } catch {
            guard started == generation, readEpoch == mcpEpoch,
                  revision == self.revision else { return }
            mcpAvailability = availability(for: error, .mcp)
            mcpError = error.localizedDescription
        }
    }

    /// Configure, rebind or uninstall one client.
    ///
    /// The client id and the instance are frozen before the write; a reply that
    /// arrives after either changed is dropped. A lost reply marks that client
    /// uncertain and is **not** retried — rebind in particular is not idempotent
    /// from the user's point of view.
    func performMcp(_ action: McpAction, on client: McpClient) async {
        _ = await performMcpOutcome(action, on: client)
    }

    @discardableResult
    func performMcpOutcome(_ action: McpAction, on client: McpClient) async -> IntegrationOutcome {
        guard let (daemon, revision) = service(), supports(.mcp) else {
            let message = L("操作未发送：daemon 未连接或当前实例不支持 MCP 集成。请刷新后重试。")
            mcpError = message
            confirmationNotice = message
            return .rejected(message)
        }
        guard mcpBusy == nil else {
            let message = L("已有 MCP 写入正在进行，请稍候再试。")
            mcpError = message
            return .rejected(message)
        }
        // A direct write still names a concrete target. If the target came from a
        // different daemon instance its config path differs; refuse before sending.
        if let live = mcpClients.first(where: { $0.id == client.id }) {
            guard live.configPath == client.configPath else {
                let message = L("操作已失效：客户端「\(client.name)」的配置路径属于其他 daemon 实例或已变化，未写入。请刷新后重试。")
                mcpError = message
                confirmationNotice = message
                return .rejected(message)
            }
            switch action {
            case .configure:
                guard live.canConfigure else {
                    let message = L("操作未发送：客户端「\(live.name)」当前不可配置。请刷新后重试。")
                    mcpError = message
                    return .rejected(message)
                }
            case .rebind, .uninstall:
                guard live.configured else {
                    let message = L("操作未发送：客户端「\(live.name)」当前未配置。请刷新后重试。")
                    mcpError = message
                    return .rejected(message)
                }
            }
        }
        let started = generation
        mcpBusy = client.id
        mcpBusyAction = action
        mcpError = nil
        mcpUncertain.removeValue(forKey: client.id)
        mcpEpoch += 1
        defer {
            if started == generation {
                mcpBusy = nil
                mcpBusyAction = nil
            }
        }
        return await sendMcpWrite(action, clientId: client.id, daemon: daemon,
                                  revision: revision, started: started)
    }

    /// Send one MCP mutation. The caller owns the busy flag, deferred cleanup and
    /// epoch bump; this method owns the response guards, error mapping and
    /// post-write re-read.
    private func sendMcpWrite(_ action: McpAction, clientId: String, daemon: Daemon,
                              revision: UUID, started: UUID) async -> IntegrationOutcome {
        let path = "/integrations/mcp/\(DaemonSettings.pathSegment(clientId))"
        do {
            switch action {
            case .configure, .rebind:
                _ = try await daemon.mutate(
                    McpClient.self, path, method: "POST",
                    body: McpActionBody(action: action.rawValue), revision: revision)
            case .uninstall:
                _ = try await daemon.mutate(McpClient.self, path, method: "DELETE",
                                            revision: revision)
            }
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            // The daemon's list is the truth, not the row we just wrote.
            await refreshMcp()
            return .completed
        } catch let error as DaemonError where error.kind == .resultUnknown {
            guard started == generation else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            mcpUncertain[clientId] = L("结果待确认：\(error.localizedDescription)")
            let message = L("操作结果待确认，请刷新核对。未自动重试。")
            mcpError = message
            confirmationNotice = message
            return .unknown(error.localizedDescription)
        } catch {
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            mcpError = error.localizedDescription
            confirmationNotice = L("操作未完成：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    private struct McpActionBody: Encodable, Sendable {
        let action: String
    }

    // MARK: - CLI PATH

    func refreshCliPath() async {
        guard let (daemon, revision) = service() else {
            cliAvailability = .offline
            return
        }
        guard supports(.cliPath) else {
            cliAvailability = .unsupported
            cliPath = nil
            return
        }
        let started = generation
        cliEpoch += 1
        let readEpoch = cliEpoch
        cliLoading = true
        defer {
            if started == generation, readEpoch == cliEpoch { cliLoading = false }
        }
        do {
            let state = try await daemon.get(CliPathState.self, "/cli/path", revision: revision)
            guard started == generation, readEpoch == cliEpoch,
                  revision == self.revision else { return }
            cliPath = state
            cliAvailability = .ready
            cliError = nil
            cliUncertain = false
        } catch {
            guard started == generation, readEpoch == cliEpoch,
                  revision == self.revision else { return }
            cliAvailability = availability(for: error, .cliPath)
            cliError = error.localizedDescription
        }
    }

    func setCliPath(installed: Bool) async {
        _ = await setCliPathOutcome(installed: installed)
    }

    @discardableResult
    func setCliPathOutcome(installed: Bool) async -> IntegrationOutcome {
        guard let (daemon, revision) = service(), supports(.cliPath), !cliBusy else {
            let message = L("操作未发送：daemon 未连接、当前实例不支持 CLI PATH，或已有写入正在进行。")
            cliError = message
            return .rejected(message)
        }
        let started = generation
        cliBusy = true
        cliError = nil
        cliUncertain = false
        cliEpoch += 1
        defer { if started == generation { cliBusy = false } }
        return await sendCliWrite(installed: installed, daemon: daemon,
                                  revision: revision, started: started)
    }

    private func sendCliWrite(installed: Bool, daemon: Daemon, revision: UUID,
                              started: UUID) async -> IntegrationOutcome {
        do {
            let state = try await daemon.mutate(
                CliPathState.self, "/cli/path", method: installed ? "POST" : "DELETE",
                revision: revision)
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            cliPath = state
            cliAvailability = .ready
            return .completed
        } catch let error as DaemonError where error.kind == .resultUnknown {
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            cliUncertain = true
            let message = L("结果待确认：\(error.localizedDescription)")
            cliError = message
            confirmationNotice = L("操作结果待确认，请刷新核对。未自动重试。")
            return .unknown(error.localizedDescription)
        } catch {
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            cliError = error.localizedDescription
            confirmationNotice = L("操作未完成：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Skills

    func refreshSkills() async {
        guard let (daemon, revision) = service() else {
            skillsAvailability = .offline
            return
        }
        guard supports(.skills) else {
            skillsAvailability = .unsupported
            skills = []
            return
        }
        let started = generation
        skillsEpoch += 1
        let readEpoch = skillsEpoch
        skillsLoading = true
        defer {
            if started == generation, readEpoch == skillsEpoch { skillsLoading = false }
        }
        do {
            let list = try await daemon.get([SkillHarness].self, "/integrations/skills",
                                            revision: revision)
            guard started == generation, readEpoch == skillsEpoch,
                  revision == self.revision else { return }
            skills = list
            skillsAvailability = .ready
            skillsError = nil
        } catch {
            guard started == generation, readEpoch == skillsEpoch,
                  revision == self.revision else { return }
            skillsAvailability = availability(for: error, .skills)
            skillsError = error.localizedDescription
        }
    }

    func performSkill(_ action: SkillAction, on harness: SkillHarness) async {
        _ = await performSkillOutcome(action, on: harness)
    }

    @discardableResult
    func performSkillOutcome(_ action: SkillAction,
                             on harness: SkillHarness) async -> IntegrationOutcome {
        guard let (daemon, revision) = service(), supports(.skills) else {
            let message = L("操作未发送：daemon 未连接或当前实例不支持 Skill 管理。请刷新后重试。")
            skillsError = message
            confirmationNotice = message
            return .rejected(message)
        }
        guard skillsBusy == nil else {
            let message = L("已有 Skill 写入正在进行，请稍候再试。")
            skillsError = message
            return .rejected(message)
        }
        if let live = skills.first(where: { $0.harnessId == harness.harnessId }) {
            guard live.installPath == harness.installPath,
                  live.installedVersion == harness.installedVersion,
                  live.bundledVersion == harness.bundledVersion,
                  live.updatable == harness.updatable,
                  live.detected == harness.detected,
                  live.name == harness.name else {
                let message = L("操作已失效：Agent「\(harness.name)」的 Skill 状态或安装路径属于其他 daemon 实例或已变化，未写入。请刷新后重试。")
                skillsError = message
                confirmationNotice = message
                return .rejected(message)
            }
            switch action {
            case .install:
                guard live.detected else {
                    let message = L("操作未发送：未检测到该 Agent，无法安装。")
                    skillsError = message
                    return .rejected(message)
                }
            case .uninstall:
                guard live.installedVersion != nil else {
                    let message = L("操作未发送：该 Skill 当前未安装。")
                    skillsError = message
                    return .rejected(message)
                }
            }
        }
        let started = generation
        skillsBusy = harness.harnessId
        skillsBusyAction = action
        skillsError = nil
        skillsUncertain.removeValue(forKey: harness.harnessId)
        skillsEpoch += 1
        defer {
            if started == generation {
                skillsBusy = nil
                skillsBusyAction = nil
            }
        }
        return await sendSkillWrite(action, harnessId: harness.harnessId, daemon: daemon,
                                    revision: revision, started: started)
    }

    private func sendSkillWrite(_ action: SkillAction, harnessId: String, daemon: Daemon,
                                revision: UUID, started: UUID) async -> IntegrationOutcome {
        do {
            switch action {
            case .install:
                _ = try await daemon.mutate(
                    SkillHarness.self, "/integrations/skills/install", method: "POST",
                    body: SkillInstallBody(harnessId: harnessId), revision: revision)
            case .uninstall:
                _ = try await daemon.mutate(
                    SkillHarness.self,
                    "/integrations/skills/\(DaemonSettings.pathSegment(harnessId))",
                    method: "DELETE", revision: revision)
            }
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            await refreshSkills()
            return .completed
        } catch let error as DaemonError where error.kind == .resultUnknown {
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            skillsUncertain[harnessId] = L("结果待确认：\(error.localizedDescription)")
            let message = L("操作结果待确认，请刷新核对。未自动重试。")
            skillsError = message
            confirmationNotice = message
            return .unknown(error.localizedDescription)
        } catch {
            guard started == generation, revision == self.revision else {
                return .rejected(L("操作结果属于已失效的 daemon 实例，已丢弃。请刷新核对当前状态。"))
            }
            skillsError = error.localizedDescription
            confirmationNotice = L("操作未完成：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    private struct SkillInstallBody: Encodable, Sendable {
        let harnessId: String
        enum CodingKeys: String, CodingKey { case harnessId = "harness_id" }
    }

    // MARK: - Confirmation plans

    /// Any confirmation that cannot prove its frozen instance, target, path,
    /// capability and one-shot claim is rejected before a request is sent.
    func execute(_ confirmation: IntegrationConfirmation) async -> IntegrationOutcome {
        let alreadyConsumed = consumedConfirmationIds.contains(confirmation.id)
        consumedConfirmationIds.insert(confirmation.id)
        if alreadyConsumed {
            return rejectConfirmed(confirmation,
                L("该确认已执行或已失效，未重复写入。请刷新状态后重新发起操作。"))
        }
        guard isCurrent(confirmation.binding) else {
            return rejectConfirmed(confirmation,
                L("操作已失效：确认针对的 daemon 实例已变化，未发送写入。请重新读取当前状态后再次确认。"))
        }
        let capability: AgentCapability
        switch confirmation.kind {
        case .mcp: capability = .mcp
        case .cliInstall, .cliRemove: capability = .cliPath
        case .skill: capability = .skills
        }
        guard supports(capability) else {
            return rejectConfirmed(confirmation,
                L("操作已失效：当前 daemon 不再支持这项功能，未发送写入。请刷新后确认。"))
        }
        if let reason = validateFrozenTarget(confirmation.kind) {
            return rejectConfirmed(confirmation, reason)
        }
        guard let (daemon, revision) = service() else {
            return rejectConfirmed(confirmation,
                L("操作已失效：daemon 已断开，未发送写入。请重新连接后再试。"))
        }
        switch confirmation.kind {
        case .mcp(let action, let frozen):
            guard mcpBusy == nil else {
                return rejectConfirmed(confirmation, L("已有 MCP 写入正在进行，请稍候再试。"))
            }
            return await executeConfirmedMcp(action, frozen, binding: confirmation.binding,
                                             confirmation: confirmation,
                                             daemon: daemon, revision: revision)
        case .cliInstall(let frozen):
            guard let frozen else {
                return rejectConfirmed(confirmation, L("操作已失效：确认时没有可用的 shell 配置路径，未发送写入。"))
            }
            guard !cliBusy else {
                return rejectConfirmed(confirmation, L("已有 CLI PATH 写入正在进行，请稍候再试。"))
            }
            return await executeConfirmedCli(installed: true, frozen, binding: confirmation.binding,
                                             confirmation: confirmation,
                                             daemon: daemon, revision: revision)
        case .cliRemove(let frozen):
            guard let frozen else {
                return rejectConfirmed(confirmation, L("操作已失效：确认时没有可用的 shell 配置路径，未发送写入。"))
            }
            guard !cliBusy else {
                return rejectConfirmed(confirmation, L("已有 CLI PATH 写入正在进行，请稍候再试。"))
            }
            return await executeConfirmedCli(installed: false, frozen, binding: confirmation.binding,
                                             confirmation: confirmation,
                                             daemon: daemon, revision: revision)
        case .skill(let action, let frozen):
            guard skillsBusy == nil else {
                return rejectConfirmed(confirmation, L("已有 Skill 写入正在进行，请稍候再试。"))
            }
            return await executeConfirmedSkill(action, frozen, binding: confirmation.binding,
                                               confirmation: confirmation,
                                               daemon: daemon, revision: revision)
        }
    }

    private func rejectConfirmed(_ confirmation: IntegrationConfirmation,
                                 _ message: String) -> IntegrationOutcome {
        confirmationNotice = message
        switch confirmation.kind {
        case .mcp:
            mcpError = message
        case .cliInstall, .cliRemove:
            cliError = message
        case .skill:
            skillsError = message
        }
        return .rejected(message)
    }

    /// Validate the frozen target against what this store currently shows. The
    /// user must not have switched to another client/harness, and the path shown
    /// in the confirmation must still be the current one.
    private func validateFrozenTarget(_ kind: IntegrationConfirmation.Kind) -> String? {
        switch kind {
        case .mcp(let action, let frozen):
            guard let live = mcpClients.first(where: { $0.id == frozen.id }) else {
                return L("操作已失效：目标客户端「\(frozen.name)」在当前 daemon 实例上不存在，未发送写入。请重新读取后确认。")
            }
            guard live.configPath == frozen.configPath else {
                return L("操作已失效：目标配置文件路径与确认时不一致，未发送写入。请重新读取后确认。")
            }
            guard live == frozen else {
                return L("操作已失效：目标客户端状态已在确认期间变化，未发送写入。请重新读取后确认。")
            }
            switch action {
            case .configure:
                guard live.canConfigure else {
                    return L("操作已失效：该客户端当前不可配置，未发送写入。请重新读取后确认。")
                }
            case .rebind, .uninstall:
                guard live.configured else {
                    return L("操作已失效：该客户端当前未配置，未发送写入。请重新读取后确认。")
                }
            }
            return nil
        case .cliInstall(let frozen), .cliRemove(let frozen):
            guard let frozen else {
                return L("操作已失效：确认时没有可用的 shell 配置路径，未发送写入。请重新读取后确认。")
            }
            guard let live = cliPath else {
                return L("操作已失效：当前 daemon 未提供 CLI PATH 状态，未发送写入。请重新读取后确认。")
            }
            guard live.shellConfigPath == frozen.shellConfigPath
                    && live.pathEntry == frozen.pathEntry else {
                return L("操作已失效：CLI PATH 目标路径与确认时不一致，未发送写入。请重新读取后确认。")
            }
            guard live == frozen else {
                return L("操作已失效：CLI PATH 状态已在确认期间变化，未发送写入。请重新读取后确认。")
            }
            if case .cliInstall = kind {
                guard !frozen.installed else {
                    return L("操作已失效：PATH 已经安装，未发送写入。请重新读取后确认。")
                }
            } else {
                guard frozen.installed else {
                    return L("操作已失效：PATH 当前未安装，未发送写入。请重新读取后确认。")
                }
            }
            return nil
        case .skill(let action, let frozen):
            guard let live = skills.first(where: { $0.harnessId == frozen.harnessId }) else {
                return L("操作已失效：Agent「\(frozen.name)」在当前 daemon 实例上不存在，未发送写入。请重新读取后确认。")
            }
            guard live.installPath == frozen.installPath else {
                return L("操作已失效：Skill 安装目录与确认时不一致，未发送写入。请重新读取后确认。")
            }
            guard live == frozen else {
                return L("操作已失效：该 Agent 的 Skill 状态已在确认期间变化，未发送写入。请重新读取后确认。")
            }
            switch action {
            case .install:
                guard frozen.detected else {
                    return L("操作已失效：未检测到该 Agent，无法安装。请重新读取后确认。")
                }
            case .uninstall:
                guard frozen.installedVersion != nil else {
                    return L("操作已失效：该 Skill 当前未安装，未发送写入。请重新读取后确认。")
                }
            }
            return nil
        }
    }

    private func executeConfirmedMcp(_ action: McpAction, _ frozen: McpClient,
                                     binding: PlanBinding,
                                     confirmation: IntegrationConfirmation,
                                     daemon: Daemon, revision: UUID) async -> IntegrationOutcome {
        let started = generation
        mcpBusy = frozen.id
        mcpBusyAction = action
        mcpError = nil
        mcpUncertain.removeValue(forKey: frozen.id)
        mcpEpoch += 1
        defer {
            if started == generation {
                mcpBusy = nil
                mcpBusyAction = nil
            }
        }
        // Re-read the target right before writing: an external change made while
        // the dialog was open must not be overwritten by a stale confirmation.
        let fresh: [McpClient]
        do {
            fresh = try await daemon.get([McpClient].self, "/integrations/mcp", revision: revision)
        } catch {
            guard started == generation, isCurrent(binding) else {
                return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
            }
            mcpError = error.localizedDescription
            confirmationNotice = L("读取当前目标失败，操作未发送：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        guard started == generation, isCurrent(binding) else {
            return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
        }
        guard let live = fresh.first(where: { $0.id == frozen.id }), live == frozen else {
            mcpClients = fresh
            mcpAvailability = .ready
            let message = L("操作已失效：目标客户端状态或配置路径在确认期间已变化，未写入。请核对当前状态后重新确认。")
            mcpError = message
            confirmationNotice = message
            return .rejected(message)
        }
        switch action {
        case .configure:
            guard live.canConfigure else {
                let message = L("操作已失效：该客户端当前不可配置，未写入。请重新确认。")
                mcpError = message
                confirmationNotice = message
                return .rejected(message)
            }
        case .rebind, .uninstall:
            guard live.configured else {
                let message = L("操作已失效：该客户端当前未配置，未写入。请重新确认。")
                mcpError = message
                confirmationNotice = message
                return .rejected(message)
            }
        }
        return await sendMcpWrite(action, clientId: frozen.id, daemon: daemon,
                                  revision: revision, started: started)
    }

    private func executeConfirmedCli(installed: Bool, _ frozen: CliPathState,
                                     binding: PlanBinding,
                                     confirmation: IntegrationConfirmation,
                                     daemon: Daemon, revision: UUID) async -> IntegrationOutcome {
        let started = generation
        cliBusy = true
        cliError = nil
        cliUncertain = false
        cliEpoch += 1
        defer { if started == generation { cliBusy = false } }
        let fresh: CliPathState
        do {
            fresh = try await daemon.get(CliPathState.self, "/cli/path", revision: revision)
        } catch {
            guard started == generation, isCurrent(binding) else {
                return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
            }
            cliError = error.localizedDescription
            confirmationNotice = L("读取当前 CLI PATH 状态失败，操作未发送：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        guard started == generation, isCurrent(binding) else {
            return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
        }
        guard fresh == frozen else {
            cliPath = fresh
            cliAvailability = .ready
            let message = L("操作已失效：CLI PATH 状态或路径在确认期间已变化，未写入。请核对当前状态后重新确认。")
            cliError = message
            confirmationNotice = message
            return .rejected(message)
        }
        return await sendCliWrite(installed: installed, daemon: daemon,
                                  revision: revision, started: started)
    }

    private func executeConfirmedSkill(_ action: SkillAction, _ frozen: SkillHarness,
                                       binding: PlanBinding,
                                       confirmation: IntegrationConfirmation,
                                       daemon: Daemon, revision: UUID) async -> IntegrationOutcome {
        let started = generation
        skillsBusy = frozen.harnessId
        skillsBusyAction = action
        skillsError = nil
        skillsUncertain.removeValue(forKey: frozen.harnessId)
        skillsEpoch += 1
        defer {
            if started == generation {
                skillsBusy = nil
                skillsBusyAction = nil
            }
        }
        let fresh: [SkillHarness]
        do {
            fresh = try await daemon.get([SkillHarness].self, "/integrations/skills",
                                         revision: revision)
        } catch {
            guard started == generation, isCurrent(binding) else {
                return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
            }
            skillsError = error.localizedDescription
            confirmationNotice = L("读取当前 Skill 状态失败，操作未发送：\(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
        guard started == generation, isCurrent(binding) else {
            return .rejected(L("操作已失效：daemon 实例已变化，写入未发送。"))
        }
        guard let live = fresh.first(where: { $0.harnessId == frozen.harnessId }),
              live == frozen else {
            skills = fresh
            skillsAvailability = .ready
            let message = L("操作已失效：Agent 的 Skill 状态或安装路径在确认期间已变化，未写入。请核对当前状态后重新确认。")
            skillsError = message
            confirmationNotice = message
            return .rejected(message)
        }
        switch action {
        case .install:
            guard live.detected else {
                let message = L("操作已失效：未检测到该 Agent，无法安装。请重新确认。")
                skillsError = message
                confirmationNotice = message
                return .rejected(message)
            }
        case .uninstall:
            guard live.installedVersion != nil else {
                let message = L("操作已失效：该 Skill 当前未安装，未写入。请重新确认。")
                skillsError = message
                confirmationNotice = message
                return .rejected(message)
            }
        }
        return await sendSkillWrite(action, harnessId: frozen.harnessId, daemon: daemon,
                                    revision: revision, started: started)
    }

    /// Refresh all three sections. Used on appear and by the manual refresh; each
    /// section reports its own availability, so one failure does not hide another.
    func refreshAll() async {
        // Sequential on purpose. These are three small loopback reads against one
        // actor-bound store; running them concurrently buys nothing and makes the
        // "which section failed" bookkeeping harder to reason about. Each call
        // records its own availability, so a failure in one never blanks another.
        await refreshGuided()
        await refreshMcp()
        await refreshCliPath()
        await refreshSkills()
    }
}
