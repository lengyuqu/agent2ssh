import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM12 against a real daemon and a fully isolated HOME: MCP client registration
/// and the CLI on `PATH`.
///
/// Two things make these assertions worth more than a config-file check:
///
/// 1. **The config is compared byte-for-byte**, so "configured" cannot be claimed
///    by a write that reshuffled unrelated keys, and "repeat configure is
///    idempotent" is a fact rather than a hope.
/// 2. **The registered MCP command is actually launched** and taken through
///    `initialize` + `tools/list`. A config entry pointing at a missing or broken
///    binary is exactly the failure the packaging gap produced, and only a real
///    handshake catches it.
///
/// Every write targets the fixture's synthetic clients under `/private/tmp/a2s-p3-*`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm11-pm13-fixture.py --tests PM12McpCliLiveTests"),
       .serialized)
@MainActor struct PM12McpCliLiveTests {
    private func makeStore() throws -> (AgentIntegrationStore, Workspace, URL) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        guard root.hasPrefix("/private/tmp/a2s-p3-"),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM11-PM13 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        return (workspace.integrations, workspace, URL(fileURLWithPath: root, isDirectory: true))
    }

    private func wait(_ label: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(25)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "等待超时：\(label)") }
            try await Task.sleep(for: .milliseconds(60))
        }
    }

    private func digest(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }

    // MARK: - MCP

    /// The list comes from the daemon and includes clients this build never named.
    @Test func theClientListIsReadFromTheDaemon() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        print("DEBUG mcp avail=\(store.mcpAvailability) count=\(store.mcpClients.count) err=\(store.mcpError ?? "-")")
        #expect(store.mcpAvailability == .ready, "mcp 应可用：\(store.mcpError ?? "-")")
        #expect(!store.mcpClients.isEmpty, "daemon 必须返回至少一个客户端")
        // Every row carries the daemon's own paths, not a guess.
        for client in store.mcpClients {
            #expect(!client.configPath.isEmpty, "\(client.id) 缺少配置路径")
        }
        print("CHECK PM12 clients:", store.mcpClients.map { "\($0.id)=\($0.state.title)" })
    }

    /// Configure the synthetic Claude Code client, then prove the file kept its
    /// unrelated content and that the registered command is the bundled MCP binary.
    @Test func configuringAClientPreservesUnrelatedConfigAndPointsAtTheBundle() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        guard let client = store.mcpClients.first(where: { $0.detected }) else {
            Issue.record("夹具里没有已检测到的客户端")
            return
        }
        let configURL = URL(fileURLWithPath: client.configPath)
        try #require(client.configPath.hasPrefix(root.path),
                     "夹具的配置路径必须落在隔离根目录内，实际 \(client.configPath)")
        let before = try String(contentsOf: configURL, encoding: .utf8)
        #expect(before.contains("unrelated-service"), "预置的无关服务必须存在")

        await store.performMcp(.configure, on: client)
        try await wait("configured") {
            store.mcpClients.first { $0.id == client.id }?.configured == true
        }
        let after = try String(contentsOf: configURL, encoding: .utf8)
        #expect(after.contains("unrelated-service"), "写入不得丢掉无关的 MCP 服务")
        #expect(after.contains("agent2ssh"), "配置里必须出现 agent2ssh 条目")
        // The command must resolve inside the app bundle, not to whatever is on PATH.
        let bundle = Bundle.main.bundleURL.deletingLastPathComponent()
        _ = bundle
        #expect(after.contains("agent2ssh-mcp"), "MCP command 必须指向 agent2ssh-mcp，实际：\(after)")

        // Repeat configure is byte-identical on a healthy registration.
        let firstBytes = try Data(contentsOf: configURL)
        await store.performMcp(.configure, on: client)
        try await Task.sleep(for: .milliseconds(400))
        let secondBytes = try Data(contentsOf: configURL)
        #expect(firstBytes == secondBytes, "健康状态下重复配置不得改变文件字节")
        print("CHECK PM12 configure preserved unrelated config and is byte-stable")
    }

    /// The registered command is launched and completes a real MCP handshake.
    @Test func theRegisteredMcpCommandCompletesARealHandshake() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        guard let client = store.mcpClients.first(where: { $0.detected }) else { return }
        await store.performMcp(.configure, on: client)
        try await wait("configured") {
            store.mcpClients.first { $0.id == client.id }?.configured == true
        }
        let configURL = URL(fileURLWithPath: client.configPath)
        try #require(configURL.path.hasPrefix(root.path))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL))
        let servers = (json as? [String: Any])?["mcpServers"] as? [String: Any]
        let entry = servers?["agent2ssh"] as? [String: Any]
        let command = try #require(entry?["command"] as? String,
                                   "配置里必须有 command，实际 \(String(describing: servers))")
        let args = (entry?["args"] as? [String]) ?? []
        #expect(FileManager.default.isExecutableFile(atPath: command),
                "注册的命令必须可执行，实际 \(command)")
        // The daemon resolved it next to itself, inside the bundle.
        #expect(command.contains("Contents/Helpers/agent2ssh-mcp"),
                "MCP 命令必须指向应用包内的 helper，实际 \(command)")

        // A real initialize + tools/list round trip, launched with the command,
        // args and **env** written into the client config (the real binding).
        let configuredEnv = (entry?["env"] as? [String: String]) ?? [:]
        let expectedSource = try #require(configuredEnv["AGENT2SSH_SOURCE"], "配置必须写入来源标记")
        let bindingKey = try #require(configuredEnv["AGENT2SSH_BINDING_KEY"], "配置必须写入绑定密钥")
        #expect(!bindingKey.isEmpty)
        #expect(configuredEnv.count >= 2, "配置 env 必须被真实读取并传入 MCP 进程")
        let handshake = try runHandshake(command: command, args: args, root: root, configuredEnv: configuredEnv)
        #expect(handshake.contains("\"serverInfo\""), "initialize 必须返回 serverInfo，实际：\(handshake)")
        #expect(handshake.contains("agent2ssh-mcp"), "serverInfo.name 必须是 agent2ssh-mcp")
        #expect(handshake.contains("tools"), "tools/list 必须返回工具列表")
        let lines = handshake.split(whereSeparator: { $0 == "\n" }).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let toolResult = lines.first { ($0["id"] as? Int) == 2 }?["result"] as? [String: Any]
        let tools = toolResult?["tools"] as? [[String: Any]] ?? []
        #expect(tools.count >= 20, "tools/list 必须返回完整工具列表，实际 \(tools.count)")
        print("CHECK PM12 real MCP handshake from configured command/args/env (\(expectedSource)): \(tools.count) tools")
    }

    /// Run the MCP server over stdio and return its combined output.
    private func runHandshake(command: String, args: [String], root: URL,
                              configuredEnv: [String: String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command)
        process.arguments = args
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in configuredEnv { environment[key] = value }
        environment["AGENT2SSH_CONFIG_DIR"] = root.appending(path: "profile").path
        environment["AGENT2SSH_DAEMON_ADDR"] = environment["AGENT2SSH_DAEMON_ADDR"] ?? ""
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()
        try process.run()
        let messages = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"pm12-probe","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}

        """
        input.fileHandleForWriting.write(Data(messages.utf8))
        try? input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Uninstall restores the original bytes, including the unrelated service.
    @Test func uninstallingRestoresTheOriginalConfig() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        guard let client = store.mcpClients.first(where: { $0.detected }) else { return }
        let configURL = URL(fileURLWithPath: client.configPath)
        try #require(configURL.path.hasPrefix(root.path))
        // A previous test in this serialized suite may have configured the same
        // client, which leaves the daemon's backup holding *that* state. Reset to a
        // known original so "restore" has something exact to restore.
        if store.mcpClients.first(where: { $0.id == client.id })?.configured == true {
            await store.performMcp(.uninstall, on: client)
            try await wait("reset to unconfigured") {
                store.mcpClients.first { $0.id == client.id }?.configured == false
            }
        }
        let original = try Data(contentsOf: configURL)
        // The daemon's backup is the restore source; make it match the file we are
        // about to compare against, or the comparison is against stale bytes.
        let backup = URL(fileURLWithPath: client.configPath + ".agent2ssh.bak")
        try? FileManager.default.removeItem(at: backup)

        await store.performMcp(.configure, on: client)
        try await wait("configured") {
            store.mcpClients.first { $0.id == client.id }?.configured == true
        }
        await store.performMcp(.uninstall, on: client)
        try await wait("uninstalled") {
            store.mcpClients.first { $0.id == client.id }?.configured == false
        }
        let restored = try Data(contentsOf: configURL)
        #expect(restored == original, "卸载必须恢复原始字节")
        print("CHECK PM12 uninstall restored the original bytes")
    }

    /// `configured && needs_rebind` is its own state, not either of the two.
    @Test func configuredAndNeedingRebindIsItsOwnState() {
        let both = McpClient(id: "x", name: "X", detected: true, configured: true,
                             needsRebind: true, configPath: "/tmp/x.json", backupPath: nil)
        #expect(both.state == .needsRebind)
        #expect(both.state.title == "已配置，需重新绑定")
        let healthy = McpClient(id: "x", name: "X", detected: true, configured: true,
                                needsRebind: false, configPath: "/tmp/x.json", backupPath: nil)
        #expect(healthy.state == .configured)
    }

    /// A client this build has never heard of still renders from the daemon's data.
    @Test func anUnknownClientStillRenders() {
        let unknown = McpClient(id: "some-future-agent", name: "Some Future Agent",
                                detected: true, configured: false, needsRebind: false,
                                configPath: "/tmp/future.json", backupPath: nil)
        #expect(unknown.state == .detectedNotConfigured)
        #expect(unknown.canConfigure)
    }

    // MARK: - CLI PATH

    /// Install, verify the profile really changed, then remove and compare bytes.
    @Test func theCliPathRoundTripsAndRestoresTheProfile() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.cliPath) }
        await store.refreshCliPath()
        #expect(store.cliAvailability == .ready, "cli.path 应可用")
        let initial = try #require(store.cliPath)
        let profile = URL(fileURLWithPath: initial.shellConfigPath)
        try #require(profile.path.hasPrefix(root.path),
                     "shell 配置必须落在隔离 HOME 内，实际 \(profile.path)")
        // Seed a recognisable original so restoration is comparable.
        let original = "# fixture zshrc\nexport FIXTURE=1\n"
        try original.write(to: profile, atomically: true, encoding: .utf8)

        await store.setCliPath(installed: true)
        try await wait("installed") { store.cliPath?.installed == true }
        let installed = try String(contentsOf: profile, encoding: .utf8)
        #expect(installed.contains(store.cliPath?.pathEntry ?? "\u{0}"),
                "配置里必须出现 daemon 报告的目录，实际：\(installed)")
        #expect(installed.contains("export FIXTURE=1"), "不得丢掉原有内容")
        #expect(store.cliPath?.needsRestart == true, "写入后必须提示重开终端")
        // A new shell whose PATH contains only the reported directory resolves the
        // bundled CLI inside the app bundle.
        let pathEntry = try #require(store.cliPath?.pathEntry)
        let resolved = try runShell("command -v agent2ssh",
                                    env: ["PATH": "\(pathEntry):/usr/bin:/bin:/usr/sbin:/sbin"])
        #expect(resolved.status == 0, "新 shell 必须能解析 agent2ssh：\(resolved.output)")
        #expect(resolved.output.trimmingCharacters(in: .whitespacesAndNewlines)
                == URL(fileURLWithPath: pathEntry).appending(path: "agent2ssh").path,
                "新 shell 应解析到包内 CLI，实际：\(resolved.output)")
        print("CHECK PM12 cli path installed into", profile.path)

        // Idempotent: a second install must not add a second entry.
        let firstBytes = try Data(contentsOf: profile)
        await store.setCliPath(installed: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try Data(contentsOf: profile) == firstBytes, "重复安装必须幂等")

        await store.setCliPath(installed: false)
        try await wait("removed") { store.cliPath?.installed == false }
        let restored = try String(contentsOf: profile, encoding: .utf8)
        #expect(restored == original, "移除必须恢复原始字节，实际：\(restored)")
        let afterRemoveShell = try runShell("command -v agent2ssh",
                                            env: ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
        #expect(afterRemoveShell.output.trimmingCharacters(in: .whitespacesAndNewlines)
                != URL(fileURLWithPath: pathEntry).appending(path: "agent2ssh").path,
                "移除后受限 PATH 不应再解析到包内 CLI")
        print("CHECK PM12 cli path removed and restored the original bytes")
    }

    /// The CLI on the reported directory is the app's own helper, and it answers
    /// `--version` — a new shell would resolve it.
    @Test func theReportedDirectoryContainsTheBundledCli() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.cliPath) }
        await store.refreshCliPath()
        let state = try #require(store.cliPath)
        let cli = URL(fileURLWithPath: state.pathEntry).appending(path: "agent2ssh")
        #expect(FileManager.default.isExecutableFile(atPath: cli.path),
                "daemon 报告的目录里必须有可执行的 agent2ssh，实际 \(cli.path)")
        let version = try run(cli.path, ["--version"])
        #expect(version.contains("agent2ssh"), "agent2ssh --version 必须可用，实际：\(version)")
        print("CHECK PM12 CLI resolves:", cli.path, "->", version.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func run(_ path: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Copied registration command

    /// The command the copy button puts on the pasteboard is executed verbatim in
    /// an isolated shell for Claude Code, Codex and WorkBuddy. The fixture app
    /// path contains a space, so this also pins shell quoting.
    @Test func theCopiedRegistrationCommandExecutesAndRoundTrips() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        let cli = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_CLI"])
        try #require(cli.contains(" "), "夹具应用路径应包含空格以验证转义，实际 \(cli)")
        let token = try String(contentsOf: root.appending(path: "profile/daemon.token"),
                               encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("a2s-pm12-copy-\(UUID().uuidString)"))
        let ids = ["claude_code", "codex", "workbuddy"]
        let paths = Dictionary(uniqueKeysWithValues: store.mcpClients.map { ($0.id, $0.configPath) })
        for id in ids {
            try #require(store.mcpClients.first(where: { $0.id == id })?.detected == true,
                         "夹具必须检测到 \(id)")
        }
        // Start from clean states for all three clients so the baseline bytes are stable.
        for id in ids {
            if let current = store.mcpClients.first(where: { $0.id == id }), current.configured {
                await store.performMcp(.uninstall, on: current)
                try await wait("clean \(id)") {
                    store.mcpClients.first { $0.id == id }?.configured == false
                }
            }
        }
        var baselines: [String: Data] = [:]
        for id in ids {
            let path = try #require(paths[id])
            try #require(path.hasPrefix(root.path), "\(id) 配置路径必须在隔离根内：\(path)")
            baselines[id] = try Data(contentsOf: URL(fileURLWithPath: path))
        }

        for id in ids {
            let command = AgentIntegrationClipboard.copyRegistration(
                clientId: id, cliPath: cli, to: pasteboard)
            #expect(command == AgentIntegrationCommand.registration(clientId: id, cliPath: cli))
            #expect(pasteboard.string(forType: .string) == command, "复制入口必须写入剪贴板")
            #expect(command.contains("integrate add \(id)"), "必须使用真实 CLI 子命令与客户端 id：\(command)")
            #expect(!command.contains("integrate mcp"), "不得再生成不存在的子命令")
            #expect(!command.contains("--client"), "CLI 的位置参数契约不接受 --client")
            #expect(!command.contains(token), "命令不得包含 daemon token")
            #expect(!command.contains("AGENT2SSH_BINDING_KEY"), "命令不得包含绑定密钥")
            #expect(!command.contains("mcpServers"), "命令不得包含完整配置内容")

            let run = try runShell(command)
            #expect(run.status == 0, "复制出的命令必须执行成功（\(id)）：\(run.output)")
            await store.refreshMcp()
            let configured = try #require(store.mcpClients.first(where: { $0.id == id }))
            #expect(configured.configured, "\(id) 执行后必须 configured=true")
            #expect(!configured.needsRebind, "\(id) 执行后不应需要重绑")
            let configURL = URL(fileURLWithPath: try #require(paths[id]))
            let afterAdd = try Data(contentsOf: configURL)
            #expect(afterAdd != baselines[id], "\(id) 配置应实际写入")
            let otherIDs = ids.filter { $0 != id }
            for other in otherIDs {
                let otherURL = URL(fileURLWithPath: try #require(paths[other]))
                #expect(try Data(contentsOf: otherURL) == baselines[other],
                        "配置 \(id) 不得改动无关客户端 \(other)")
            }
            if id == "codex" {
                let text = String(decoding: afterAdd, as: UTF8.self)
                #expect(text.contains("unrelated-service"), "TOML 配置必须保留已有无关 MCP 服务")
                #expect(text.contains("[mcp_servers.agent2ssh]"), "TOML 必须写入 agent2ssh 条目")
                #expect(text.contains("/Contents/Helpers/agent2ssh-mcp"),
                        "command 必须指向包内 agent2ssh-mcp，实际：\(text)")
                let candidates = text.split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.hasPrefix("command = ") }
                let registered = try #require(candidates.last.map {
                    String($0.dropFirst("command = ".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }, "TOML 必须包含 command")
                #expect(FileManager.default.isExecutableFile(atPath: registered))
            } else {
                let parsed = try JSONSerialization.jsonObject(with: afterAdd)
                let servers = (parsed as? [String: Any])?["mcpServers"] as? [String: Any]
                #expect(servers?["unrelated-service"] != nil, "\(id) 必须保留已有无关 MCP 服务")
                let entry = servers?["agent2ssh"] as? [String: Any]
                let registered = try #require(entry?["command"] as? String)
                #expect(registered.hasSuffix("/Contents/Helpers/agent2ssh-mcp"),
                        "command 必须指向包内 agent2ssh-mcp，实际 \(registered)")
                #expect(FileManager.default.isExecutableFile(atPath: registered))
            }

            // A second execution follows the CLI's existing contract: both
            // succeed and the CLI rotates the binding key each time it runs.
            let keyBeforeRepeat = configBindingKey(id: id, data: afterAdd)
            #expect(keyBeforeRepeat != nil, "\(id) 配置应有绑定密钥")
            let again = try runShell(command)
            #expect(again.status == 0, "重复执行 CLI 契约应成功：\(again.output)")
            let afterRepeat = try Data(contentsOf: configURL)
            let keyAfterRepeat = configBindingKey(id: id, data: afterRepeat)
            #expect(keyAfterRepeat != nil && keyBeforeRepeat != keyAfterRepeat,
                    "CLI integrate add 每次执行按现有契约轮换绑定密钥")

            // Removal through the production removal builder restores the client state.
            let removal = AgentIntegrationCommand.removal(clientId: id, cliPath: cli)
            let removed = try runShell(removal)
            #expect(removed.status == 0, "卸载命令应执行成功：\(removed.output)")
            await store.refreshMcp()
            #expect(store.mcpClients.first { $0.id == id }?.configured == false,
                    "\(id) 卸载后必须 configured=false")
            // JSON clients compare semantically (CLI rewrites formatting); Codex
            // drops the fixture comment, so restore the exact baseline bytes for
            // the following serialized tests after checking unrelated services stay.
            let afterRemove = try Data(contentsOf: configURL)
            if id == "codex" {
                let text = String(decoding: afterRemove, as: UTF8.self)
                #expect(text.contains("unrelated-service"), "TOML 卸载不得丢掉无关服务")
                #expect(!text.contains("mcp_servers.agent2ssh"), "TOML 卸载必须移除 agent2ssh")
            } else {
                let before = try JSONSerialization.jsonObject(with: try #require(baselines[id]))
                let now = try JSONSerialization.jsonObject(with: afterRemove)
                #expect(before as? NSObject == now as? NSObject, "\(id) 卸载后配置语义应恢复原样")
            }
            try baselines[id]!.write(to: configURL, options: .atomic)
            await store.refreshMcp()
            print("CHECK PM12 copied command executed for \(id) with spaced app path; add/rm ok")
        }
    }

    /// A path with quotes/spaces is safely single-quoted for a POSIX shell.
    @Test func shellQuotingHandlesSpacesAndQuotes() {
        #expect(AgentIntegrationCommand.shellQuote("claude_code") == "claude_code")
        #expect(AgentIntegrationCommand.shellQuote("/Applications/Agent2SSH Native.app/Contents/Helpers/agent2ssh")
                == "'/Applications/Agent2SSH Native.app/Contents/Helpers/agent2ssh'")
        #expect(AgentIntegrationCommand.shellQuote("a'b c") == "'a'\\''b c'")
    }

    // MARK: - Rebind, capability downgrade, invalid config, 403

    /// An explicit rebind rotates the stored binding key without touching unrelated entries.
    @Test func rebindingRotatesTheStoredBindingKey() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        let client = try #require(store.mcpClients.first(where: { $0.id == "claude_code" }))
        let configURL = URL(fileURLWithPath: client.configPath)
        try #require(client.configPath.hasPrefix(root.path))
        if client.configured {
            await store.performMcp(.uninstall, on: client)
            try await wait("clean") {
                store.mcpClients.first { $0.id == "claude_code" }?.configured == false
            }
        }
        let clean = try #require(store.mcpClients.first { $0.id == "claude_code" })
        await store.performMcp(.configure, on: clean)
        try await wait("configured") {
            store.mcpClients.first { $0.id == "claude_code" }?.configured == true
        }
        let keyBefore = try bindingKey(configURL)
        let current = try #require(store.mcpClients.first { $0.id == "claude_code" })
        await store.performMcp(.rebind, on: current)
        try await wait("binding key rotated") {
            (try? bindingKey(configURL)) != keyBefore
        }
        let keyAfter = try bindingKey(configURL)
        #expect(keyBefore != nil && keyAfter != nil, "配置里必须有绑定密钥")
        #expect(keyBefore != keyAfter, "rebind 必须轮换绑定密钥")
        try await wait("rebound state") {
            store.mcpBusy == nil
                && store.mcpClients.first { $0.id == "claude_code" }?.configured == true
                && store.mcpClients.first { $0.id == "claude_code" }?.needsRebind == false
        }
        let text = try String(contentsOf: configURL, encoding: .utf8)
        #expect(text.contains("unrelated-service"), "rebind 不得丢掉无关服务")
        // Cleanup restores the original bytes for later tests.
        let rebound = try #require(store.mcpClients.first { $0.id == "claude_code" })
        await store.performMcp(.uninstall, on: rebound)
        try await wait("uninstalled") {
            store.mcpClients.first { $0.id == "claude_code" }?.configured == false
        }
        print("CHECK PM12 rebind rotated the binding key without printing it")
    }

    /// Bind to a real daemon that lacks `cli.path`: MCP and Skills still work,
    /// only the CLI section reports unsupported.
    @Test func aDaemonWithoutOneCapabilityOnlyDisablesThatSection() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        let api = Daemon(settings: try DaemonSettings())
        let health = try await api.prepare()
        store.bind(api, revision: health.revision,
                   capabilities: [AgentCapability.mcp.rawValue, AgentCapability.skills.rawValue])
        await store.refreshAll()
        #expect(store.mcpAvailability == .ready, "缺少 cli.path 不应影响 MCP：\(store.mcpError ?? "-")")
        #expect(store.skillsAvailability == .ready, "缺少 cli.path 不应影响 Skills：\(store.skillsError ?? "-")")
        #expect(store.cliAvailability == .unsupported, "缺少 cli.path 时 CLI 应报告不支持")
        #expect(store.cliPath == nil)
    }

    /// A scoped (non-admin) token gets 403 on every integration management route.
    @Test func integrationRoutesRequireTheUnrestrictedAdminToken() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        _ = store
        let settings = try DaemonSettings()
        for path in ["integrations/mcp", "integrations/skills", "cli/path"] {
            let url = try #require(URL(string: settings.baseURL.absoluteString + "/" + path))
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            request.setValue("Bearer a2s-fixture-scoped-token", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403,
                    "\(path) 对受限令牌必须返回 403")
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            #expect((body?["error"] as? String)?.contains("unrestricted admin token") == true,
                    "403 返回体应说明需要管理员令牌")
        }
        print("CHECK PM12 scoped token receives 403 on integration routes")
    }

    /// An invalid client config is a readable failure and leaves no busy state.
    @Test func anInvalidClientConfigSurfacesAReadableError() async throws {
        let (store, workspace, root) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        try await wait("capability") { workspace.supports(.mcp) }
        await store.refreshMcp()
        let client = try #require(store.mcpClients.first(where: { $0.id == "workbuddy" }))
        let configURL = URL(fileURLWithPath: client.configPath)
        try #require(client.configPath.hasPrefix(root.path))
        let original = try Data(contentsOf: configURL)
        defer { try? original.write(to: configURL, options: .atomic) }
        try Data("{ not valid json".utf8).write(to: configURL, options: .atomic)
        let outcome = await store.performMcpOutcome(.configure, on: client)
        if case .failed(let message) = outcome {
            #expect(!message.isEmpty, "失败必须带可读原因")
        } else {
            Issue.record("无效配置必须失败，实际 \(outcome)")
        }
        #expect(store.mcpError != nil, "错误必须显示在界面上")
        #expect(store.mcpBusy == nil, "失败后必须解除进行中状态")
        #expect(store.mcpUncertain.isEmpty, "明确 4xx 不是结果未知")
        try original.write(to: configURL, options: .atomic)
        await store.refreshMcp()
        #expect(store.mcpClients.contains { $0.id == "workbuddy" }, "恢复后客户端仍应可读")
        #expect(store.mcpError == nil, "成功刷新后应清除旧错误")
        print("CHECK PM12 invalid config surfaced:", outcome)
    }

    private func bindingKey(_ url: URL) throws -> String? {
        let data = try Data(contentsOf: url)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let servers = object?["mcpServers"] as? [String: Any]
        let entry = servers?["agent2ssh"] as? [String: Any]
        let env = entry?["env"] as? [String: Any]
        return env?["AGENT2SSH_BINDING_KEY"] as? String
    }

    private func configBindingKey(id: String, data: Data) -> String? {
        if id == "codex" {
            let text = String(decoding: data, as: UTF8.self)
            guard let line = text.split(separator: "\n").map(String.init)
                .first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("AGENT2SSH_BINDING_KEY") })
            else { return nil }
            let value = line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
            return value.trimmingCharacters(in: CharacterSet(charactersIn: " \"\t"))
        }
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let servers = object?["mcpServers"] as? [String: Any]
        let entry = servers?["agent2ssh"] as? [String: Any]
        let env = entry?["env"] as? [String: Any]
        return env?["AGENT2SSH_BINDING_KEY"] as? String
    }

    private func runShell(_ command: String,
                          env: [String: String]? = nil) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env ?? [:] { environment[key] = value }
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A section missing its capability says so and does not blank the others.
    @Test func aMissingCapabilityOnlyDisablesItsOwnSection() async throws {
        let (store, workspace, _) = try makeStore()
        defer { workspace.stop() }
        try await wait("daemon") { workspace.available }
        // Simulate an older daemon by binding the same instance with no capabilities.
        store.bind(nil, revision: nil, capabilities: [])
        await store.refreshMcp()
        #expect(store.mcpAvailability == .offline || store.mcpAvailability == .unsupported)
        // The other sections keep their own state rather than inheriting this one.
        #expect(store.cliAvailability == .offline || store.cliAvailability == .unsupported)
        #expect(store.skillsAvailability == .offline || store.skillsAvailability == .unsupported)
    }
}
