import AppKit
import Testing
@testable import Agent2SSHNative

@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M11_04_ROOT"] != nil,
                "Run scripts/m11-04-live.py --swift-live"))
@MainActor
struct M11SystemConnectionLiveTests {
    @Test func simulatedWakeRecoversTheRegisteredServiceAfterARealRelayFault() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["AGENT2SSH_M11_04_ROOT"]))
            .resolvingSymlinksInPath()
        try #require(root.deletingLastPathComponent().path == URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path)
        try #require(root.lastPathComponent.hasPrefix("a11-04-"))
        let settings = try DaemonSettings()
        let profile = settings.directory.resolvingSymlinksInPath()
        try #require(profile.path == root.appending(path: "local/profile").path)
        let daemon = Daemon(settings: settings)
        let health = try await daemon.prepare()
        try #require(URL(fileURLWithPath: health.configDir).resolvingSymlinksInPath().path == profile.path)

        _ = NSApplication.shared
        let workspace = Workspace(daemon: daemon)
        let workflow = workspace.remoteWorkflow
        let notifications = NotificationCenter()
        let monitor = SystemConnectionMonitor(notifications: notifications, settle: .milliseconds(20))
        monitor.start(observeNetwork: false) { workspace.recoverSystemConnection($0) }
        workspace.start()
        defer {
            monitor.stop()
            workflow.stop()
            workspace.stop()
        }

        try await until("local snapshots and events") {
            workspace.eventStreamOnline && workspace.hosts.contains { $0.name == "poc" }
        }
        await workflow.refreshRegistry()
        let entry = try #require(workflow.registry?.entries.first(where: { $0.alias == "qa-peer" }))
        await workflow.select(entry, from: workspace) { _ in false }
        let peer = try #require(workflow.active)
        let originalBinding = try #require(peer.remoteFileServiceBinding)
        let remoteHost = try #require(peer.hosts.first(where: { $0.name == "poc" }))
        #expect(peer.available && remoteHost.port != workspace.hosts.first(where: { $0.name == "poc" })?.port)

        let fault = root.appending(path: "peer-http-silent")
        try Data().write(to: fault)
        defer { try? FileManager.default.removeItem(at: fault) }
        notifications.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await until("the registered peer read actually failed") { !peer.available && workflow.error != nil }
        #expect(workflow.active === peer && !workflow.needsReselection)
        try FileManager.default.removeItem(at: fault)

        // With no view polling the store, this can only recover through the
        // read retry scheduled by the simulated system wake.
        try await until("same registered peer recovered without manual refresh") {
            peer.available && workflow.error == nil
        }
        #expect(workflow.active === peer && peer.remoteFileServiceBinding == originalBinding)
        try await until("local wake pass verified") { workspace.systemConnectionRecoveryTitle == verifiedTitle(.wake) }
        #expect(workspace.daemonPID == health.pid)
        print("SIMULATED wake plus real loopback loss: fresh local snapshots and the same registered peer recovered")

        peer.openTerminal(for: "poc", newTab: true)
        let pane = try #require(peer.terminal)
        try await until("registered peer terminal ready") { pane.commandInputReady }
        let termID = try #require(pane.terminalId)
        let marker = root.appending(path: "peer/files/m11-input")
        insert("echo m11-once >> m11-input", into: pane)
        let before = try #require(peer.syncedAt)

        monitor.networkPathChanged(usable: false)
        monitor.networkPathChanged(usable: true)
        try await until("simulated path change re-read both services") {
            workspace.systemConnectionRecoveryTitle == verifiedTitle(.network) && (peer.syncedAt ?? .distantPast) > before
        }
        #expect(peer.terminal === pane && pane.isAttached && pane.terminalId == termID)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        insert("\r", into: pane)
        try await until("one explicit submit reached only the registered peer") {
            (try? String(contentsOf: marker, encoding: .utf8)) == "m11-once\n"
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "local/files/m11-input").path))
        print("SIMULATED network change: same registered peer and attached terminal, input sent once on Enter")

        let registry = profile.appending(path: "remotes.toml")
        let prior = try String(contentsOf: registry, encoding: .utf8)
        try #require(prior.contains("qa-peer"))
        try prior.replacingOccurrences(of: "qa-peer", with: "qa-peer-renamed")
            .write(to: registry, atomically: false, encoding: .utf8)
        await workflow.refreshActive()
        #expect(workflow.needsReselection && !peer.available && pane.isClosed)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "m11-once\n")
    }

    private func verifiedTitle(_ trigger: SystemConnectionTrigger) -> String {
        "\(trigger.title) · \(SystemConnectionRecovery<Int>.Phase.verified.title)"
    }

    private func insert(_ text: String, into pane: TerminalSession) {
        pane.view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func until(_ label: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
