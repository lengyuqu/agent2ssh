import AppKit
import Foundation
import Testing
@testable import Agent2SSHNative

/// PM24–PM26 against the isolated fixture daemon, real loopback sshd hosts,
/// a real HTTP CONNECT proxy and a real started tunnel. Run through
/// `scripts/pm24-pm26-fixture.py --live`.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_P4_MANIFEST"] != nil,
                "Run scripts/pm24-pm26-fixture.py --live to run PM24–PM26 live checks"))
@MainActor
struct PM24PM26LiveTests {
    struct Manifest: Decodable {
        struct HostInfo: Decodable { let name: String; let port: Int }
        struct Tunnel: Decodable { let id: String; let port: Int; let echo_port: Int }
        let root: String
        let addr: String
        let config_dir: String
        let cli: String
        let alpha: HostInfo
        let beta: HostInfo
        let gamma: HostInfo
        let tunnel: Tunnel
        let failed_command: String
    }

    private func manifest() throws -> Manifest {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["AGENT2SSH_P4_MANIFEST"])
        let root = try #require(environment["AGENT2SSH_P4_MANIFEST"])
            .replacingOccurrences(of: "/p4-manifest.json", with: "")
        guard root.hasPrefix("/private/tmp/a2s-pm03-") else {
            throw DaemonError(message: "This suite requires the isolated fixture profile.")
        }
        return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func token(_ manifest: Manifest) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: manifest.config_dir).appending(path: "daemon.token"),
                   encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func http(_ manifest: Manifest, _ method: String, _ path: String,
                      body: [String: Any]? = nil, timeout: TimeInterval = 30) async throws -> (Int, Any) {
        var request = URLRequest(url: URL(string: "http://\(manifest.addr)\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(try token(manifest))", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        request.timeoutInterval = timeout
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) ?? [:]
        return (status, json)
    }

    private func makeWorkspace(_ manifest: Manifest) throws -> (Workspace, Daemon) {
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": manifest.config_dir,
            "AGENT2SSH_DAEMON_ADDR": manifest.addr,
            "AGENT2SSH_NATIVE_CLI": manifest.cli
        ])
        let daemon = Daemon(settings: settings)
        let workspace = Workspace(daemon: daemon)
        workspace.start()
        return (workspace, daemon)
    }

    private func wait(_ label: String, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw DaemonError(message: "Timed out waiting for \(label)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func type(into session: TerminalSession, _ text: String) {
        session.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func screen(_ session: TerminalSession) -> String { session.view.visibleText() }

    @Test func overviewAndTopologyMatchRealDaemonAndLoopbackSSH() async throws {
        let manifest = try manifest()
        _ = NSApplication.shared
        let (workspace, _) = try makeWorkspace(manifest)
        defer { workspace.stop() }
        try await wait("hosts and event stream") {
            workspace.available && workspace.hostsLoaded && workspace.eventStreamOnline
                && workspace.hosts.contains { $0.name == "alpha" }
                && workspace.proxies.contains { $0.id == "p4-proxy" }
                && workspace.tunnels.rules.contains { $0.id.uuidString.lowercased() == manifest.tunnel.id.lowercased() || $0.id.uuidString == manifest.tunnel.id }
        }
        // Retain a connection on alpha (through jump host beta) and gamma
        // (through the real HTTP CONNECT proxy).
        workspace.retain("alpha", connect: true)
        workspace.retain("gamma", connect: true)
        try await wait("retained connections") {
            workspace.connections.contains { $0.host == "alpha" && $0.connected && $0.healthy }
                && workspace.connections.contains { $0.host == "gamma" && $0.connected && $0.healthy }
        }
        let tunnelID = try #require(workspace.tunnels.rules.first {
            $0.id.uuidString.lowercased() == manifest.tunnel.id.lowercased()
        })
        try await wait("tunnel active in store") {
            workspace.tunnels.stats[tunnelID.id]?.state == .active
        }
        // Failed execution from the fixture appears in the loaded audit.
        workspace.queryAudit(AuditQuery())
        try await wait("audit failure loaded") {
            workspace.review.audit.contains { $0.host == "alpha" && $0.result == "error" }
        }
        // Pending approval raised through the real policy: a background /exec
        // waits on the approval card while the overview and palette read it.
        let approvalBox = ApprovalGate()
        let awaiting = workspace.approvals
        #expect(awaiting.isEmpty)
        let execTask = Task {
            let result = try await http(manifest, "POST", "/exec",
                                       body: ["host": "alpha", "command": "echo A2S_PM03_P4_LIVE",
                                              "source": "native"], timeout: 60)
            approvalBox.finish(status: result.0, body: result.1)
        }
        defer { execTask.cancel() }
        try await wait("pending approval") { !workspace.approvals.isEmpty }
        let card = try #require(workspace.approvals.first)
        #expect(card.status == "pending")
        #expect(card.command.contains("A2S_PM03_P4_LIVE"))

        // PM24 overview: six cards agree with the daemon's own snapshots.
        workspace.showOverviewAudit(revision: workspace.hostRevision)
        workspace.refreshOverview()
        try await wait("overview audit and credentials") {
            workspace.overviewAudit.sample != nil && workspace.credentials.supported
        }
        let snapshot = OverviewModel.snapshot(workspace)
        #expect(snapshot.cards.count == 6)
        let (hostsStatus, hostsJSON) = try await http(manifest, "GET", "/hosts")
        #expect(hostsStatus == 200)
        let daemonHostCount = (hostsJSON as? [[String: Any]])?.count ?? -1
        #expect(snapshot.card(.hosts)?.value == "\(daemonHostCount) 台主机")
        let (connStatus, connJSON) = try await http(manifest, "GET", "/connections")
        #expect(connStatus == 200)
        let connected = ((connJSON as? [[String: Any]]) ?? []).filter {
            ($0["connected"] as? Bool) == true && ($0["healthy"] as? Bool) == true
        }.count
        #expect(snapshot.card(.hosts)?.detail.contains("保持连接 \(connected) 台") == true)
        #expect(snapshot.card(.approvals)?.value == "1 条待审批")
        #expect(snapshot.card(.anomalies)?.state == .ready)
        #expect(snapshot.card(.anomalies)?.detail.contains("失败执行") == true)
        #expect(snapshot.card(.executions)?.scope?.contains("5000") == true)
        let (secretsStatus, _) = try await http(manifest, "GET", "/secrets/status")
        #expect(secretsStatus == 200)
        #expect(snapshot.card(.credentials)?.value.isEmpty == false)
        #expect(snapshot.card(.daemon)?.value.contains(workspace.daemonVersion ?? "?") == true || snapshot.card(.daemon)?.value.hasPrefix("运行中") == true)

        // PM24 topology: real hosts, jump, proxy and tunnel, with runtime state
        // separated from configuration edges.
        let graph = TopologyModel.graph(of: workspace)
        #expect(graph.nodes.filter { $0.kind == .host }.count == daemonHostCount)
        #expect(graph.node("host:alpha")?.runtime == .connected)
        #expect(graph.node("host:gamma")?.runtime == .connected)
        #expect(graph.node("proxy:p4-proxy") != nil)
        #expect(graph.node("tunnel:\(tunnelID.id.uuidString)")?.runtime == .active)
        #expect(graph.edges.contains { $0.kind == .jump && $0.from == "host:alpha" && $0.to == "host:beta" })
        #expect(graph.edges.contains { $0.kind == .proxy && $0.from == "host:gamma" && $0.to == "proxy:p4-proxy" })
        #expect(graph.edges.contains { $0.kind == .tunnel && $0.from == "host:alpha" })
        #expect(graph.issues.isEmpty, "fixture topology should have no missing refs: \(graph.issues)")
        let layout = TopologyModel.layout(graph)
        #expect(layout.point("host:alpha") != nil)
        #expect(layout.point("host:beta")!.x < layout.point("host:alpha")!.x, "jump host left of alpha")

        // PM25 palette reads the live state and never decides an approval.
        let commands = PaletteModel.commands(for: workspace)
        #expect(commands.contains { $0.id == "host-connect:alpha" && $0.isEnabled })
        let approvalCommand = try #require(commands.first { $0.id == "approval:\(card.id)" })
        #expect(approvalCommand.destination == .approval(card.id))
        #expect(approvalCommand.title.contains("#" + String(card.id.prefix(8))))
        #expect(!approvalCommand.title.contains(card.command))
        #expect(!approvalCommand.keywords.contains(card.command))
        // Building and selecting the command does not respond to the request.
        let (pendingStatus, pendingJSON) = try await http(manifest, "GET", "/approvals")
        #expect(pendingStatus == 200)
        let stillPending = ((pendingJSON as? [[String: Any]]) ?? []).contains {
            ($0["id"] as? String) == card.id && ($0["status"] as? String) == "pending"
        }
        #expect(stillPending, "命令面板不得自动决定审批")
        // Tunnel stop changes topology runtime without deleting the rule.
        let (stopStatus, _) = try await http(manifest, "POST", "/forwards/\(tunnelID.id.uuidString)/stop", body: [:])
        #expect(stopStatus == 200)
        workspace.refreshOverview()
        try await wait("tunnel stopped state in workspace") {
            workspace.tunnels.stats[tunnelID.id]?.state == .stopped
        }
        let stoppedGraph = TopologyModel.graph(of: workspace)
        #expect(stoppedGraph.node("tunnel:\(tunnelID.id.uuidString)")?.runtime == .stopped)
        #expect(stoppedGraph.node("tunnel:\(tunnelID.id.uuidString)") != nil)
        // Restore the active tunnel for later runs.
        _ = try await http(manifest, "POST", "/forwards/\(tunnelID.id.uuidString)/start", body: [:])
        workspace.refreshOverview()
        try await wait("tunnel restarted in workspace") {
            workspace.tunnels.stats[tunnelID.id]?.state == .active
        }
        // Reject the pending card so the fixture leaves no dangling wait.
        let (rejectStatus, _) = try await http(manifest, "POST", "/approvals/\(card.id)/reject", body: [:])
        #expect(rejectStatus == 200)
        _ = await approvalBox.wait()
        try await wait("approval cleared") { workspace.approvals.isEmpty }
    }

    @Test func terminalFontSizeResizesRealPTYWithoutReconnecting() async throws {
        let manifest = try manifest()
        _ = NSApplication.shared
        let (workspace, _) = try makeWorkspace(manifest)
        let previousFontSize = AppearancePreferences.shared.terminalFontSize
        defer {
            AppearancePreferences.shared.setTerminalFontSize(previousFontSize)
            workspace.stop()
        }
        try await wait("hosts") { workspace.available && workspace.hosts.contains { $0.name == "alpha" } }
        workspace.tabs.displayed = true
        workspace.openTerminal(for: "alpha")
        let session = try #require(workspace.terminal)
        try await wait("terminal attached") { session.terminalId != nil }
        let terminalId = try #require(session.terminalId)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 460),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let view = session.view
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 460)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await wait("shell attached") { view.terminalDimensions.cols > 30 }
        // Set baseline size 13 and establish shell identity.
        _ = AppearancePreferences.shared.setTerminalFontSize(13)
        type(into: session, "echo P4_BEFORE_$$; pwd\n")
        try await wait("shell marker before") {
            screen(session).split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("P4_BEFORE_") }
        }
        let pidLine = try #require(screen(session).split(separator: "\n").first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("P4_BEFORE_")
        })
        let pid = pidLine.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "P4_BEFORE_", with: "")
        let dims13 = view.terminalDimensions
        type(into: session, "stty size\n")
        try await wait("stty size 13") { screen(session).contains("\(dims13.rows) \(dims13.cols)") }

        // Font size 13 -> 16 while the SSH session stays alive.
        _ = AppearancePreferences.shared.setTerminalFontSize(16)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        try await wait("grid recomputed at 16pt") {
            view.terminalDimensions != dims13 && view.terminalDimensions.cols < dims13.cols
        }
        try await Task.sleep(for: .milliseconds(250))
        let dims16 = view.terminalDimensions
        #expect(dims16.cols < dims13.cols && dims16.rows < dims13.rows)
        type(into: session, "echo P4_AFTER_$$; stty size\n")
        try await wait("stty size 16") {
            let current = view.terminalDimensions
            let text = screen(session)
            return text.contains("P4_AFTER_\(pid)") && text.contains("\(current.rows) \(current.cols)")
        }
        #expect(screen(session).split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("P4_AFTER_\(pid)") }, "字号变化不得重建 shell（PID 保持一致）")
        #expect(session.terminalId == terminalId, "字号变化不得重建 PTY/终端")
        #expect(!session.isClosed)
        #expect(workspace.tabs.sessions.contains { $0 === session })
        // Back to 13: another resize, same shell.
        _ = AppearancePreferences.shared.setTerminalFontSize(13)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        try await wait("grid back at 13pt") { view.terminalDimensions == dims13 }
        type(into: session, "echo P4_BACK_$$\n")
        try await wait("shell marker after back") {
            screen(session).split(separator: "\n").contains {
                $0.trimmingCharacters(in: .whitespaces).hasPrefix("P4_BACK_\(pid)")
            }
        }
        // IME composition survives an appearance change (preedit not dropped).
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.hasMarkedText())
        _ = AppearancePreferences.shared.setTerminalFontSize(14)
        #expect(view.hasMarkedText(), "外观变化不得丢弃输入法组合")
        view.unmarkText()
    }

    @Test func languageAndThemeSwitchInstantly() throws {
        let prefs = AppearancePreferences.shared
        let savedLanguage = prefs.language
        let savedTheme = prefs.theme
        let savedPalette = prefs.terminalPalette
        let savedSize = prefs.terminalFontSize
        defer {
            prefs.setLanguage(savedLanguage)
            prefs.setTheme(savedTheme)
            prefs.setTerminalPalette(savedPalette)
            _ = prefs.setTerminalFontSize(savedSize)
        }
        for language in [AppearanceLanguage.zhHans, .en, .zhHans] {
            prefs.setLanguage(language)
            let groups = LayoutRegion.groups
            let rows = LayoutRegion.allCases.filter { groups.contains($0.group) }
            #expect(rows.count == 17, "Switching languages must keep every layout control")
            let hostList = try #require(McpPaletteDirectory.entry(named: "ssh_list_hosts"))
            #expect(hostList.title == L("查看主机列表"))
            #expect(WebhookConfig.eventTitle("approval_required") == L("审批请求"))
        }
        prefs.setLanguage(.zhHans)
        #expect(Localization.shared.render(LocalizedStringValue("外观"), language: .zhHans) == "外观")
        let zh = Localization.shared.text("外观", language: .zhHans)
        let en = Localization.shared.text("外观", language: .en)
        #expect(zh == "外观")
        #expect(en == "Appearance")
        #expect(Localization.shared.text("设置", language: .en) == "Settings")
        prefs.setTheme(.dark)
        #expect(NSApp?.appearance?.name == .darkAqua)
        prefs.setTheme(.light)
        #expect(NSApp?.appearance?.name == .aqua)
        prefs.setTheme(.system)
        #expect(NSApp?.appearance == nil)
    }
}

@MainActor
private final class ApprovalGate {
    private var result: (Int, Any)?
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func finish(status: Int, body: Any) {
        result = (status, body)
        for continuation in continuations { continuation.resume() }
        continuations.removeAll()
    }

    func wait() async -> (Int, Any)? {
        if result == nil {
            await withCheckedContinuation { continuation in
                continuations.append(continuation)
            }
        }
        return result
    }
}
