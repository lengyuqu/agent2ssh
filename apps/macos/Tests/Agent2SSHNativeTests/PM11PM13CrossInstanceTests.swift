import AppKit
import CryptoKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// Cross-instance live regression suite for PM11–PM13.
///
/// Two real daemons (A and B) run with separate HOME, config dir, port and
/// synthetic agent files, each behind a recording HTTP proxy. The suite proves:
/// * confirmations frozen on A can never write to B (zero requests, zero file
///   changes), and are still invalid after A → B → A;
/// * re-issuing each operation on B succeeds exactly once;
/// * replaying a confirmation, rebinding, updating/uninstalling, CLI PATH and
///   Skill round-trips work with real files and request counts;
/// * a lost write reply is reported as unknown, not retried, and reconciled by a
///   read;
/// * PM11 posture confirmations are likewise bound to the workspace instance.
///
/// Run: `python3 -B apps/macos/scripts/pm11-pm13-cross-fixture.py --app "<app>"`.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_CROSS_A_ROOT"] != nil,
                "Run scripts/pm11-pm13-cross-fixture.py --app \"<app>\""))
@MainActor
struct PM11PM13CrossInstanceTests {
    private struct OutcomeMismatch: Error, CustomStringConvertible {
        let expected: String
        let actual: IntegrationOutcome
        var description: String { "expected \(expected), got \(actual)" }
    }

    // MARK: - Fixture helpers

    private func environment(_ key: String) throws -> String {
        try #require(ProcessInfo.processInfo.environment[key], "missing \(key)")
    }

    private func settings(prefix: String) throws -> DaemonSettings {
        let env = ProcessInfo.processInfo.environment
        var copy = env
        copy["AGENT2SSH_CONFIG_DIR"] = try environment("AGENT2SSH_CROSS_\(prefix)_PROFILE")
        copy["AGENT2SSH_DAEMON_ADDR"] = try environment("AGENT2SSH_CROSS_\(prefix)_ADDR")
        return try DaemonSettings(environment: copy)
    }

    private func root(_ prefix: String) throws -> URL {
        URL(fileURLWithPath: try environment("AGENT2SSH_CROSS_\(prefix)_ROOT"), isDirectory: true)
    }

    @discardableResult
    private func attach(_ store: AgentIntegrationStore, _ prefix: String) async throws
        -> (Daemon, Health) {
        let settings = try settings(prefix: prefix)
        let rootPath = try environment("AGENT2SSH_CROSS_\(prefix)_ROOT")
        let profilePath = try environment("AGENT2SSH_CROSS_\(prefix)_PROFILE")
        guard rootPath.hasPrefix("/private/tmp/a2s-p3-"),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "cross suite requires the isolated two-daemon fixture") }
        let api = Daemon(settings: settings)
        let health = try await api.prepare()
        try #require(health.ok)
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path
                     == URL(fileURLWithPath: profilePath).resolvingSymlinksInPath().path)
        try #require(health.supports(AgentCapability.mcp.rawValue))
        try #require(health.supports(AgentCapability.cliPath.rawValue))
        try #require(health.supports(AgentCapability.skills.rawValue))
        try #require(health.supports(AgentCapability.approvalMode.rawValue))
        store.bind(api, revision: health.revision, capabilities: Set(health.capabilities ?? []))
        await store.refreshAll()
        return (api, health)
    }

    /// Refuse to run a write unless every displayed target lives inside this
    /// fixture's isolated HOME/config tree.
    private func assertIsolation(_ store: AgentIntegrationStore, prefix: String, root: URL) throws {
        let rootPath = root.path
        try #require(rootPath.hasPrefix("/private/tmp/a2s-p3-"))
        try #require(store.mcpAvailability == .ready)
        try #require(store.cliAvailability == .ready)
        try #require(store.skillsAvailability == .ready)
        for client in store.mcpClients {
            try #require(client.configPath.hasPrefix(rootPath + "/home/"),
                         "\(prefix) MCP 配置路径逃出隔离根：\(client.configPath)")
            try #require(!client.configPath.hasPrefix("/Users/"))
        }
        let cli = try #require(store.cliPath)
        try #require(cli.shellConfigPath.hasPrefix(rootPath + "/home/"),
                     "\(prefix) shell 配置路径逃出隔离根：\(cli.shellConfigPath)")
        let appPath = try environment("AGENT2SSH_CROSS_APP")
        try #require(cli.pathEntry == URL(fileURLWithPath: appPath).appending(path: "Contents/Helpers").path,
                     "\(prefix) CLI 目录应指向测试应用包内 Helpers，实际 \(cli.pathEntry)")
        try #require(!cli.pathEntry.hasPrefix("/Users/yuqu"))
        for harness in store.skills {
            if let path = harness.installPath {
                try #require(path.hasPrefix(rootPath + "/home/"),
                             "\(prefix) Skill 路径逃出隔离根：\(path)")
            }
        }
    }

    private func integrationWrites(root: URL) -> [String: Int] {
        var counts = ["mcp": 0, "cli": 0, "skill": 0, "approval": 0]
        for entry in proxyEntries(root: root) {
            let method = (entry["method"] as? String) ?? "GET"
            guard !["GET", "HEAD", "OPTIONS"].contains(method) else { continue }
            let path = (entry["path"] as? String) ?? ""
            if path.hasPrefix("/integrations/mcp") { counts["mcp"]! += 1 }
            else if path.hasPrefix("/integrations/skills") { counts["skill"]! += 1 }
            else if path.hasPrefix("/cli/path") { counts["cli"]! += 1 }
            else if path.hasPrefix("/approval/mode") { counts["approval"]! += 1 }
        }
        return counts
    }

    private func proxyEntries(root: URL) -> [[String: Any]] {
        let log = root.appending(path: "proxy-requests.jsonl")
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object
        }
    }

    private func proxyTotal(root: URL) -> Int { proxyEntries(root: root).count }

    private func treeDigest(_ root: URL) -> [String: String] {
        var out: [String: String] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey])
        else { return out }
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
            // The SwiftPM test helper writes its own caches under HOME; those are
            // not daemon/agent config files and are not part of the isolation proof.
            if relative.hasPrefix("Library/Caches/") || relative.hasPrefix("Library/HTTPStorages/") {
                continue
            }
            let data = (try? Data(contentsOf: url)) ?? Data()
            out[relative] = sha256(data)
        }
        return out
    }

    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func bindingKey(_ url: URL) throws -> String? {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        let servers = object?["mcpServers"] as? [String: Any]
        let entry = servers?["agent2ssh"] as? [String: Any]
        let env = entry?["env"] as? [String: Any]
        return env?["AGENT2SSH_BINDING_KEY"] as? String
    }

    private func expectRejected(_ outcome: IntegrationOutcome, label: String) {
        guard case .rejected(let message) = outcome else {
            Issue.record("\(label) 必须被拒绝，实际 \(outcome)")
            return
        }
        #expect(message.contains("失效") || message.contains("实例"),
                "\(label) 拒绝原因必须明确说明失效：\(message)")
    }

    // MARK: - Main cross-instance scenario

    @Test func staleConfirmationsNeverWriteToAnotherInstance() async throws {
        let rootA = try root("A")
        let rootB = try root("B")
        try #require(rootA.path != rootB.path)
        let store = AgentIntegrationStore()

        // ── Instance A: isolated reads, then freeze plans from the clean state.
        let (_, healthA) = try await attach(store, "A")
        try assertIsolation(store, prefix: "A", root: rootA)
        let clientA = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let cliA = try #require(store.cliPath)
        let skillA = try #require(store.skills.first { $0.harnessId == "claude_code" })

        let staleMcpConfigure = IntegrationConfirmation.mcp(.configure, clientA, store: store)
        let staleCliInstall = IntegrationConfirmation.cliInstall(cliA, store: store)
        let staleSkillInstall = IntegrationConfirmation.skill(.install, skillA, store: store)

        // Establish real configured/installed state on A via fresh plans so we
        // can also freeze rebind/uninstall/remove plans for every action kind.
        try #require(await IntegrationConfirmation.mcp(.configure, clientA, store: store).run(store) == .completed)
        try #require(await IntegrationConfirmation.cliInstall(cliA, store: store).run(store) == .completed)
        try #require(await IntegrationConfirmation.skill(.install, skillA, store: store).run(store) == .completed)
        await store.refreshAll()
        let configuredA = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(configuredA.configured)
        let cliInstalledA = try #require(store.cliPath)
        try #require(cliInstalledA.installed)
        let skillInstalledA = try #require(store.skills.first { $0.harnessId == "claude_code" })
        try #require(skillInstalledA.installedVersion != nil)

        let staleMcpRebind = IntegrationConfirmation.mcp(.rebind, configuredA, store: store)
        let staleMcpUninstall = IntegrationConfirmation.mcp(.uninstall, configuredA, store: store)
        let staleCliRemove = IntegrationConfirmation.cliRemove(cliInstalledA, store: store)
        let staleSkillUninstall = IntegrationConfirmation.skill(.uninstall, skillInstalledA, store: store)
        let stalePlans: [(String, IntegrationConfirmation)] = [
            ("MCP configure", staleMcpConfigure),
            ("MCP rebind", staleMcpRebind),
            ("MCP uninstall", staleMcpUninstall),
            ("CLI install", staleCliInstall),
            ("CLI remove", staleCliRemove),
            ("Skill install", staleSkillInstall),
            ("Skill uninstall", staleSkillUninstall),
        ]
        let aTreeAfterSetup = treeDigest(rootA.appending(path: "home"))
        let aWritesAfterSetup = integrationWrites(root: rootA)
        let aProfileBefore = treeDigest(rootA.appending(path: "profile"))

        // ── Bind the same store to instance B.
        let (_, healthB) = try await attach(store, "B")
        try #require(healthA.pid != healthB.pid)
        try assertIsolation(store, prefix: "B", root: rootB)
        let clientB = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(clientB.configPath != clientA.configPath, "A/B 的配置路径必须不同")
        try #require(!clientB.configured)
        let bTreeBefore = treeDigest(rootB.appending(path: "home"))
        let bWritesBefore = integrationWrites(root: rootB)
        let bTotalBefore = proxyTotal(root: rootB)
        let aTotalBefore = proxyTotal(root: rootA)
        try #require(store.confirmationNotice?.contains("失效") == true,
                     "实例变化应给出明确的失效提示")
        print("EVIDENCE before-stale A[\(writeSummary(rootA))] B[\(writeSummary(rootB))] A-config[\(configSummary(rootA))] B-config[\(configSummary(rootB))]")

        // Execute every confirmation frozen on A against the store now bound to B.
        for (label, plan) in stalePlans {
            let outcome = await plan.run(store)
            print("EVIDENCE stale-plan \(label): \(outcome)")
            expectRejected(outcome, label: "A→B \(label)")
        }
        print("EVIDENCE after-stale A[\(writeSummary(rootA))] B[\(writeSummary(rootB))] A-config[\(configSummary(rootA))] B-config[\(configSummary(rootB))]")
        // Zero HTTP requests (not even a read) reached B from the stale plans, and
        // nothing was auto-resent to A.
        #expect(proxyTotal(root: rootB) == bTotalBefore, "旧确认不得向 B 发出任何 HTTP 请求")
        #expect(proxyTotal(root: rootA) == aTotalBefore, "旧确认不得自动重发到 A")
        #expect(integrationWrites(root: rootB) == bWritesBefore, "B 的写请求计数必须保持 0 增量")
        #expect(integrationWrites(root: rootA) == aWritesAfterSetup, "A 不得收到新的写请求")
        #expect(treeDigest(rootB.appending(path: "home")) == bTreeBefore, "B 的 HOME 摘要必须完全不变")
        #expect(treeDigest(rootA.appending(path: "home")) == aTreeAfterSetup, "A 的 HOME 摘要必须不变")
        #expect(treeDigest(rootA.appending(path: "profile")) == aProfileBefore, "A 的 profile 摘要必须不变")
        #expect(!FileManager.default.fileExists(atPath: rootB.appending(path: "home/.zshrc").path),
                "B 的 shell 配置不得被创建")
        #expect(!FileManager.default.fileExists(
            atPath: rootB.appending(path: "home/.claude/skills/agent2ssh/SKILL.md").path),
                "B 的 Skill 不得落盘")
        #expect(store.mcpError?.contains("失效") == true
                || store.cliError?.contains("失效") == true
                || store.skillsError?.contains("失效") == true,
                "客户端必须显示明确的操作失效提示")

        // Direct model calls with A's stale target objects are refused too.
        expectRejected(await store.performMcpOutcome(.configure, on: clientA),
                       label: "stale direct MCP target")
        expectRejected(await store.performSkillOutcome(.install, on: skillInstalledA),
                       label: "stale direct Skill target")
        #expect(proxyTotal(root: rootB) == bTotalBefore, "旧目标直接调用不得向 B 发请求")
        #expect(treeDigest(rootB.appending(path: "home")) == bTreeBefore)

        // A → B → A: a fresh bind back to A still leaves the old plans invalid.
        try await attach(store, "A")
        let aTotalOnReturn = proxyTotal(root: rootA)
        expectRejected(await staleMcpConfigure.run(store), label: "A→B→A stale plan")
        #expect(proxyTotal(root: rootA) == aTotalOnReturn, "返回 A 后旧确认仍不得重发")
        #expect(treeDigest(rootA.appending(path: "home")) == aTreeAfterSetup)

        // ── Re-issue the operations on B; each must succeed exactly once.
        try await attach(store, "B")
        let freshClient = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let freshCli = try #require(store.cliPath)
        let freshSkill = try #require(store.skills.first { $0.harnessId == "claude_code" })
        let freshMcpPlan = IntegrationConfirmation.mcp(.configure, freshClient, store: store)
        let freshCliPlan = IntegrationConfirmation.cliInstall(freshCli, store: store)
        let freshSkillPlan = IntegrationConfirmation.skill(.install, freshSkill, store: store)
        try #require(await freshMcpPlan.run(store) == .completed)
        try #require(await freshCliPlan.run(store) == .completed)
        try #require(await freshSkillPlan.run(store) == .completed)
        await store.refreshAll()
        let writesAfterFresh = integrationWrites(root: rootB)
        #expect(writesAfterFresh["mcp"]! - bWritesBefore["mcp"]! == 1, "B MCP 配置应恰好写 1 次")
        #expect(writesAfterFresh["cli"]! - bWritesBefore["cli"]! == 1, "B CLI PATH 应恰好写 1 次")
        #expect(writesAfterFresh["skill"]! - bWritesBefore["skill"]! == 1, "B Skill 应恰好写 1 次")
        print("EVIDENCE after-B-reissue A[\(writeSummary(rootA))] B[\(writeSummary(rootB))] A-config[\(configSummary(rootA))] B-config[\(configSummary(rootB))]")

        let bHome = rootB.appending(path: "home")
        let bConfigURL = URL(fileURLWithPath: try #require(store.mcpClients.first { $0.id == "claude_code" }?.configPath))
        try #require(bConfigURL.path.hasPrefix(bHome.path))
        let bConfigText = try String(contentsOf: bConfigURL, encoding: .utf8)
        #expect(bConfigText.contains("unrelated-service"), "B 配置必须保留无关 MCP 服务")
        let bJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: bConfigURL)) as? [String: Any]
        let entry = (bJSON?["mcpServers"] as? [String: Any])?["agent2ssh"] as? [String: Any]
        let registeredCommand = try #require(entry?["command"] as? String)
        #expect(registeredCommand.hasSuffix("/Contents/Helpers/agent2ssh-mcp"),
                "command 必须指向包内 agent2ssh-mcp，实际 \(registeredCommand)")
        #expect(FileManager.default.isExecutableFile(atPath: registeredCommand))
        let bCli = try #require(store.cliPath)
        #expect(bCli.installed)
        let zshrcText = try String(contentsOf: URL(fileURLWithPath: bCli.shellConfigPath), encoding: .utf8)
        #expect(zshrcText.contains(bCli.pathEntry), "shell 配置必须包含 daemon 报告的 PATH 目录")
        let bSkill = try #require(store.skills.first { $0.harnessId == "claude_code" })
        let bSkillDir = URL(fileURLWithPath: try #require(bSkill.installPath))
        try #require(bSkillDir.path.hasPrefix(bHome.path))
        #expect(FileManager.default.fileExists(atPath: bSkillDir.appending(path: "SKILL.md").path))
        #expect(treeDigest(rootA.appending(path: "home")) == aTreeAfterSetup,
                "B 上的写入不得影响 A")

        // Replaying the exact same confirmation objects must be refused.
        let bTreeAfterFresh = treeDigest(bHome)
        expectRejected(await freshMcpPlan.run(store), label: "replay MCP confirmation")
        expectRejected(await freshCliPlan.run(store), label: "replay CLI confirmation")
        expectRejected(await freshSkillPlan.run(store), label: "replay Skill confirmation")
        #expect(integrationWrites(root: rootB) == writesAfterFresh, "同一确认不得重复写入")
        #expect(treeDigest(bHome) == bTreeAfterFresh, "重复确认不得改变 B 的文件")

        // Rebind rotates the binding key; update is byte-stable; uninstall restores.
        let bConfigured = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let keyBefore = try bindingKey(bConfigURL)
        try #require(await IntegrationConfirmation.mcp(.rebind, bConfigured, store: store).run(store) == .completed)
        await store.refreshAll()
        let keyAfter = try bindingKey(bConfigURL)
        #expect(keyBefore != nil && keyAfter != nil && keyBefore != keyAfter, "rebind 必须轮换绑定密钥")
        let afterRebind = integrationWrites(root: rootB)
        #expect(afterRebind["mcp"]! - writesAfterFresh["mcp"]! == 1)
        let bAfterRebind = try #require(store.mcpClients.first { $0.id == "claude_code" })
        #expect(bAfterRebind.configured && !bAfterRebind.needsRebind)
        try #require(await IntegrationConfirmation.mcp(.configure, bAfterRebind, store: store).run(store) == .completed)
        await store.refreshAll()
        let bytesAfterUpdate = try Data(contentsOf: bConfigURL)
        let bAfterUpdate = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(await IntegrationConfirmation.mcp(.configure, bAfterUpdate, store: store).run(store) == .completed)
        #expect(try Data(contentsOf: bConfigURL) == bytesAfterUpdate, "健康状态下 configure 应字节稳定")
        await store.refreshAll()
        let bForUninstall = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(await IntegrationConfirmation.mcp(.uninstall, bForUninstall, store: store).run(store) == .completed)
        await store.refreshAll()
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == false)
        let restoredText = try String(contentsOf: bConfigURL, encoding: .utf8)
        #expect(restoredText.contains("unrelated-service"))
        #expect(!restoredText.contains("\"agent2ssh\""))

        // CLI remove and Skill uninstall on B; unrelated Skill file survives.
        let bCliForRemove = try #require(store.cliPath)
        try #require(await IntegrationConfirmation.cliRemove(bCliForRemove, store: store).run(store) == .completed)
        #expect(store.cliPath?.installed == false)
        let stranger = bSkillDir.appending(path: "USER-NOTES.md")
        try "# keep me\n".write(to: stranger, atomically: true, encoding: .utf8)
        let bSkillForUninstall = try #require(store.skills.first { $0.harnessId == "claude_code" })
        try #require(await IntegrationConfirmation.skill(.uninstall, bSkillForUninstall, store: store).run(store) == .completed)
        #expect(store.skills.first { $0.harnessId == "claude_code" }?.installedVersion == nil)
        #expect(FileManager.default.fileExists(atPath: stranger.path), "卸载 Skill 必须保留无关文件")

        // ── Lost reply: write lands, reply dropped, result is unknown, no retry.
        let dropFlag = rootB.appending(path: "proxy-drop-next-write")
        try Data("drop\n".utf8).write(to: dropFlag, options: .atomic)
        await store.refreshAll()
        let bForUnknown = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let unknownPlan = IntegrationConfirmation.mcp(.configure, bForUnknown, store: store)
        let unknownOutcome = await unknownPlan.run(store)
        guard case .unknown = unknownOutcome else {
            Issue.record("丢回复必须标为结果未知，实际 \(unknownOutcome)")
            return
        }
        #expect(store.mcpUncertain["claude_code"] != nil, "结果未知必须记录在该客户端上")
        let writesAfterUnknown = integrationWrites(root: rootB)
        expectRejected(await unknownPlan.run(store), label: "replay unknown confirmation")
        #expect(integrationWrites(root: rootB) == writesAfterUnknown, "结果未知不得自动/重复写入")
        await store.refreshAll()
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == true,
                "丢回复后刷新应看到 daemon 实际落盘的状态")
        // A fresh confirmation may be started after the re-read; it runs once and
        // clears the pending-uncertain marker. The old plan above stayed refused.
        let bAfterUnknownRead = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let freshAfterUnknown = IntegrationConfirmation.mcp(.configure, bAfterUnknownRead, store: store)
        #expect(await freshAfterUnknown.run(store) == .completed)
        #expect(store.mcpUncertain["claude_code"] == nil, "新确认完成后应清除待确认标记")
        #expect(store.mcpError == nil)

        // ── External modification during a confirmation: the pre-write re-read
        // sees the daemon's real state and refuses the stale plan.
        await store.refreshAll()
        let currentConfigured = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(currentConfigured.configured)
        let staleAcrossExternalEdit = IntegrationConfirmation.mcp(.rebind, currentConfigured, store: store)
        try await externalMcpUninstall(prefix: "B", clientId: "claude_code")
        let writesBeforeExternalStale = integrationWrites(root: rootB)
        expectRejected(await staleAcrossExternalEdit.run(store),
                       label: "external-change stale confirmation")
        #expect(integrationWrites(root: rootB) == writesBeforeExternalStale,
                "确认期间被外部修改后，旧确认不得写入")
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == false,
                "拒绝后应刷新为 daemon 当前状态")
        #expect(!String(decoding: try Data(contentsOf: bConfigURL), as: UTF8.self).contains("\"agent2ssh\""),
                "外部修改的结果必须保留")

        // ── Concurrent refresh and write: a GET that started before the write
        // must not overwrite the post-write state when its reply arrives late.
        let currentUnconfigured = try #require(store.mcpClients.first { $0.id == "claude_code" })
        let configureDuringRefresh = IntegrationConfirmation.mcp(.configure, currentUnconfigured, store: store)
        let writesBeforeRace = integrationWrites(root: rootB)
        try Data("hold\n".utf8).write(to: rootB.appending(path: "proxy-hold-next-mcp-read"), options: .atomic)
        let heldRead = Task { await store.refreshMcp() }
        try await waitForFile(rootB.appending(path: "proxy-read-held"), label: "held MCP read")
        #expect(await configureDuringRefresh.run(store) == .completed)
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == true)
        try Data("release\n".utf8).write(to: rootB.appending(path: "proxy-release-held-read"), options: .atomic)
        await heldRead.value
        try await Task.sleep(for: .milliseconds(150))
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == true,
                "写入前开始的旧刷新响应不得覆盖写入后的状态")
        #expect(integrationWrites(root: rootB)["mcp"]! - writesBeforeRace["mcp"]! == 1,
                "并发刷新下仍应恰好写入一次")
        #expect(String(decoding: try Data(contentsOf: bConfigURL), as: UTF8.self).contains("\"agent2ssh\""))

        // A remains untouched through the whole B workflow.
        let aTreeFinal = treeDigest(rootA.appending(path: "home"))
        let aChanged = Set(aTreeFinal.keys).union(aTreeAfterSetup.keys).filter {
            aTreeFinal[$0] != aTreeAfterSetup[$0]
        }
        #expect(aTreeFinal == aTreeAfterSetup, "A 在 B 工作流期间不得改变，变化文件：\(aChanged.sorted())")
        print("CHECK cross-instance: staleA→B writes=0, files unchanged; B re-issued ops exactly once; replay refused; unknown not retried; external edit and stale read handled")

        // ── A write that started on A but whose reply arrives after the store
        // switched to B must be dropped, not applied to B's state.
        try await attach(store, "A")
        let aConfigured = try #require(store.mcpClients.first { $0.id == "claude_code" })
        try #require(aConfigured.configured)
        let latePlan = IntegrationConfirmation.mcp(.rebind, aConfigured, store: store)
        try Data("hold\n".utf8).write(to: rootA.appending(path: "proxy-hold-next-write"), options: .atomic)
        let lateTask = Task { await latePlan.run(store) }
        try await waitForFile(rootA.appending(path: "proxy-write-held"), label: "held A write")
        try await attach(store, "B")
        let bTreeAfterBind = treeDigest(bHome)
        let bWritesAfterBind = integrationWrites(root: rootB)
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == true,
                "切回 B 后应显示 B 自己的状态")
        try Data("release\n".utf8).write(to: rootA.appending(path: "proxy-release-held-write"), options: .atomic)
        let lateOutcome = await lateTask.value
        guard case .rejected(let lateMessage) = lateOutcome else {
            Issue.record("晚到的旧实例回复必须被丢弃，实际 \(lateOutcome)")
            return
        }
        #expect(lateMessage.contains("失效") || lateMessage.contains("实例"))
        #expect(store.mcpClients.first { $0.id == "claude_code" }?.configured == true,
                "旧 A 的晚到回复不得覆盖 B 的状态")
        #expect(integrationWrites(root: rootB) == bWritesAfterBind, "晚到回复不得触发 B 的任何写入")
        #expect(treeDigest(bHome) == bTreeAfterBind, "旧 A 的晚到回复不得改变 B 的文件")
        #expect(store.mcpError == nil, "被丢弃的旧回复不应把 B 标成失败")
        print("CHECK cross-instance: late reply from old instance dropped without touching B")
    }

    // MARK: - PM11 posture confirmation is bound to its instance

    @Test func approvalModeConfirmationIsBoundToItsWorkspaceInstance() async throws {
        let rootA = try root("A")
        let rootB = try root("B")
        let workspaceA = Workspace(daemon: Daemon(settings: try settings(prefix: "A")))
        let workspaceB = Workspace(daemon: Daemon(settings: try settings(prefix: "B")))
        workspaceA.start()
        workspaceB.start()
        defer { workspaceA.stop(); workspaceB.stop() }
        try await waitFor("workspace A online") {
            workspaceA.available && workspaceA.supports(.approvalMode) && workspaceA.approvalMode.isKnown
        }
        try await waitFor("workspace B online") {
            workspaceB.available && workspaceB.supports(.approvalMode) && workspaceB.approvalMode.isKnown
        }
        // Put both daemons in a known non-full mode.
        try await workspaceA.setApprovalMode(.ask, waitingFor: workspaceA)
        try await workspaceB.setApprovalMode(.ask, waitingFor: workspaceB)

        let planFromA = try #require(workspaceA.makeApprovalModePlan(for: .full),
                                     "A 在非 full 状态下必须能生成确认计划")
        let approvalsBefore = integrationWrites(root: rootA)["approval"]!
        let approvalsBeforeB = integrationWrites(root: rootB)["approval"]!
        let policiesURL = rootB.appending(path: "profile/approval_policies.toml")
        let policiesB = try Data(contentsOf: policiesURL)

        // Executing A's plan against workspace B must be rejected before any PUT.
        let outcome = await workspaceB.confirmApprovalMode(planFromA)
        if case .rejected(let message) = outcome {
            #expect(message.contains("失效") || message.contains("实例"),
                    "跨实例审批确认必须明确拒绝：\(message)")
        } else {
            Issue.record("A 的 full 确认在 B 上必须被拒绝，实际 \(outcome)")
        }
        #expect(integrationWrites(root: rootB)["approval"]! == approvalsBeforeB,
                "B 不得收到审批模式 PUT")
        #expect(try Data(contentsOf: policiesURL) == policiesB, "B 的策略文件不得改变")
        #expect(workspaceB.approvalMode.mode == .ask)
        #expect(integrationWrites(root: rootA)["approval"]! == approvalsBefore,
                "A 不得收到额外 PUT")
        _ = rootA

        // A fresh plan on B applies exactly once and is then invalid.
        let planFromB = try #require(workspaceB.makeApprovalModePlan(for: .full))
        let applied = await workspaceB.confirmApprovalMode(planFromB)
        #expect(applied == .applied)
        try await waitFor("B full") { workspaceB.approvalMode.mode == .full }
        let writesAfter = integrationWrites(root: rootB)["approval"]!
        #expect(writesAfter == approvalsBeforeB + 1, "B 应恰好收到一次 PUT")
        let replay = await workspaceB.confirmApprovalMode(planFromB)
        if case .rejected(let message) = replay {
            #expect(message.contains("失效") || message.contains("变化") || message.contains("实例"))
        } else {
            Issue.record("重复执行旧审批确认必须被拒绝，实际 \(replay)")
        }
        #expect(integrationWrites(root: rootB)["approval"]! == writesAfter, "重复确认不得再次 PUT")
        _ = workspaceA
    }

    /// A daemon restart at the same address produces a new workspace instance;
    /// the old plan is rejected without any PUT and the UI model dismisses it.
    @Test func approvalModePlanIsInvalidAfterTheInstanceChanges() async throws {
        let rootA = try root("A")
        let workspace = Workspace(daemon: Daemon(settings: try settings(prefix: "A")))
        workspace.start()
        defer { workspace.stop() }
        try await waitFor("workspace online") {
            workspace.available && workspace.supports(.approvalMode) && workspace.approvalMode.isKnown
        }
        await workspace.setApprovalMode(.ask)
        try await waitFor("ask") { workspace.approvalMode.mode == .ask }
        let plan = try #require(workspace.makeApprovalModePlan(for: .full))

        // UI model: a pending dialog is dismissed with an explicit reason when
        // the view observes an instance change.
        let confirmation = ApprovalModeConfirmationModel()
        confirmation.present(plan)
        #expect(confirmation.pending?.id == plan.id)
        confirmation.instanceDidChange()
        #expect(confirmation.pending == nil, "实例变化后旧确认框必须立即失效")
        #expect(confirmation.notice?.contains("失效") == true, "必须说明旧确认失效原因")
        #expect(confirmation.consume() == nil, "失效后不得再取到待执行计划")

        // Model layer: even ignoring the UI model, a plan whose generation no
        // longer matches the workspace is refused before any request.
        let outcome = await workspace.confirmApprovalMode(.init(
            id: UUID(), target: .full, fromMode: .ask, fromUnknownMode: nil,
            requiresConfirmation: true, revision: plan.revision, generation: UUID()))
        if case .rejected(let message) = outcome {
            #expect(message.contains("失效") || message.contains("实例"))
        } else {
            Issue.record("generation 不匹配的旧计划必须被拒绝，实际 \(outcome)")
        }
        _ = rootA
        #expect(workspace.approvalMode.mode == .ask, "旧计划不得改变当前审批模式")
    }

    private func fingerprint(_ url: URL) -> String {
        guard let data = try? Data(contentsOf: url) else { return "absent" }
        return sha256(data)
    }

    private func writeSummary(_ root: URL) -> String {
        let counts = integrationWrites(root: root)
        return "mcp=\(counts["mcp"]!) cli=\(counts["cli"]!) skill=\(counts["skill"]!) approval=\(counts["approval"]!) total=\(proxyTotal(root: root))"
    }

    private func configSummary(_ root: URL) -> String {
        let home = root.appending(path: "home")
        return "claude_json=\(fingerprint(home.appending(path: ".claude.json"))) "
            + "zshrc=\(fingerprint(home.appending(path: ".zshrc"))) "
            + "skill=\(fingerprint(home.appending(path: ".claude/skills/agent2ssh/SKILL.md")))"
    }

    private func externalMcpUninstall(prefix: String, clientId: String) async throws {
        let addr = try environment("AGENT2SSH_CROSS_\(prefix)_ADDR")
        let profile = try environment("AGENT2SSH_CROSS_\(prefix)_PROFILE")
        let token = try String(contentsOf: URL(fileURLWithPath: profile)
            .appending(path: "daemon.token"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try #require(URL(string: "http://\(addr)/integrations/mcp/\(clientId)"))
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        try #require((response as? HTTPURLResponse)?.statusCode == 200,
                     "external uninstall failed: \(String(decoding: data, as: UTF8.self))")
    }

    private func waitForFile(_ url: URL, label: String,
                             timeout: Duration = .seconds(20)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !FileManager.default.fileExists(atPath: url.path) {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "超时等待 \(label)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitFor(_ label: String, timeout: Duration = .seconds(25),
                         _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "等待超时：\(label)")
            }
            try await Task.sleep(for: .milliseconds(60))
        }
    }
}

private extension Workspace {
    @MainActor
    func setApprovalMode(_ target: ApprovalMode, waitingFor workspace: Workspace) async throws {
        await setApprovalMode(target)
        let deadline = ContinuousClock.now + .seconds(20)
        while workspace.approvalMode.mode != target {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "审批模式未切换到 \(target.rawValue)")
            }
            try await Task.sleep(for: .milliseconds(60))
        }
    }
}
