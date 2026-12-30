import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Offscreen renders of the PM18–PM23 surfaces against the isolated fixture.
/// Run through `scripts/pm18-pm23-fixture.py --render <dir>`.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_P3_MANIFEST"] != nil,
                "Run scripts/pm18-pm23-fixture.py --render <dir> to capture PM18-PM23 renders"))
@MainActor
struct PM18PM23Render {
    struct Manifest: Decodable {
        struct Dav: Decodable {
            let url: String
            let user: String
            let pass: String
            let remotePath: String
            let objectPath: String
        }
        struct Context: Decodable {
            let addr: String
            let configDir: String
            let token: String
        }
        let helperVersion: String
        let root: String
        let cli: String
        let dav: Dav
        let deadDavUrl: String
        let webhookUrl: String
        let webhookSecret: String
        let recordings: [String: String]
        let diagnostics: [String: JSONValue]
        let contexts: [String: Context]
    }

    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func manifest() throws -> Manifest {
        let environment = ProcessInfo.processInfo.environment
        let path = try #require(environment["AGENT2SSH_P3_MANIFEST"])
        let root = try #require(environment["AGENT2SSH_P3_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-p3-"))
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Manifest.self, from: data)
    }

    private func waitFor(_ timeout: Duration = .seconds(15),
                         _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "render wait timed out") }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func workspace(_ name: String, manifest: Manifest,
                           start: Bool = true) throws -> Workspace {
        let context = try #require(manifest.contexts[name])
        let settings = try DaemonSettings(environment: [
            "AGENT2SSH_CONFIG_DIR": context.configDir,
            "AGENT2SSH_DAEMON_ADDR": context.addr,
            "AGENT2SSH_NATIVE_CLI": manifest.cli,
        ])
        let workspace = Workspace(daemon: Daemon(settings: settings))
        if start { workspace.start() }
        return workspace
    }

    private func readyWorkspace(_ name: String, manifest: Manifest) async throws -> Workspace {
        let ws = try workspace(name, manifest: manifest)
        try await waitFor { ws.available && ws.hostsLoaded }
        return ws
    }

    private func renderHTTP(_ url: String) async throws -> Int {
        var request = URLRequest(url: try #require(URL(string: url)))
        request.httpMethod = "GET"
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private func snapshot(_ view: some View, size: NSSize, name: String,
                          dark: Bool = true) throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: AnyView(
            view.frame(width: size.width, height: size.height)))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            throw DaemonError(message: "no bitmap for \(name)")
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw DaemonError(message: "no png for \(name)")
        }
        try png.write(to: directory.appending(path: name))
        guard png.count > 4_000 else {
            throw DaemonError(message: "\(name) looks empty (\(png.count) bytes)")
        }
        window.contentView = nil
        window.orderOut(nil)
        print("wrote \(name) (\(png.count) bytes)")
    }

    private func snapshotView(_ view: NSView, size: NSSize, name: String) throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw DaemonError(message: "no bitmap for \(name)")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw DaemonError(message: "no png for \(name)")
        }
        try png.write(to: directory.appending(path: name))
        guard png.count > 2_000 else {
            throw DaemonError(message: "\(name) looks empty (\(png.count) bytes)")
        }
        window.contentView = nil
        window.orderOut(nil)
        print("wrote \(name) (\(png.count) bytes)")
    }

    // MARK: - PM18

    @Test func capturesPM18() async throws {
        let manifest = try manifest()
        let ws = try await readyWorkspace("primary", manifest: manifest)
        defer { ws.stop() }
        let store = ws.configSync
        await store.loadIfNeeded()
        store.snapshotLabel = "发布前配置"
        await store.createSnapshot()
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .snapshots),
                     size: NSSize(width: 700, height: 640), name: "pm18-snapshots.png")
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .templates),
                     size: NSSize(width: 700, height: 640), name: "pm18-templates.png")
        let payload = try #require(await store.exportConfig())
        var bundle = try JSONSerialization.jsonObject(with: payload.data) as! [String: Any]
        var hosts = bundle["hosts"] as! [[String: Any]]
        hosts.append(["name": "preview-only", "host": "10.20.30.40", "user": "ops", "port": 22])
        if !hosts.isEmpty, hosts[0]["name"] as? String == "other" {
            hosts[0]["port"] = 2299
        }
        bundle["hosts"] = hosts
        let temp = FileManager.default.temporaryDirectory
            .appending(path: "a2s-p3-render-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = temp.appending(path: "team.json")
        try JSONSerialization.data(withJSONObject: bundle, options: [.prettyPrinted])
            .write(to: file)
        await store.previewImport(at: file)
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .transport),
                     size: NSSize(width: 700, height: 640), name: "pm18-import-preview.png")
        store.cancelImportPreview()
        await store.loadSshSyncDiff(force: true)
        store.beginSshExport()
        _ = await store.confirmPending()
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .sshSync),
                     size: NSSize(width: 700, height: 640), name: "pm18-ssh-sync.png")
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .snapshots),
                     size: NSSize(width: 380, height: 600), name: "pm18-snapshots-narrow-light.png",
                     dark: false)
    }

    // MARK: - PM19

    @Test func capturesPM19() async throws {
        let manifest = try manifest()
        let ws = try await readyWorkspace("primary", manifest: manifest)
        defer { ws.stop() }
        let store = ws.webdav
        await store.loadConfig(force: true)
        store.setEnabled(true)
        store.setURL(manifest.dav.url)
        store.setUsername(manifest.dav.user)
        store.setRemotePath("backup/render.a2s")
        store.setPassword(manifest.dav.pass)
        store.setSyncPassword("sync-secret")
        _ = await store.save()
        await store.testConnection()
        _ = await store.pushForRender()
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .webdav),
                     size: NSSize(width: 700, height: 640), name: "pm19-webdav-configured.png")
        store.setPassword("wrong-password")
        _ = await store.save()
        await store.testConnection()
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .webdav),
                     size: NSSize(width: 700, height: 640), name: "pm19-webdav-error.png")
        try snapshot(ConfigSyncSettingsView(workspace: ws, initialSection: .webdav),
                     size: NSSize(width: 380, height: 620), name: "pm19-webdav-narrow-light.png",
                     dark: false)
    }

    // MARK: - PM20

    @Test func capturesPM20() async throws {
        let manifest = try manifest()
        let ws = try await readyWorkspace("primary", manifest: manifest)
        defer { ws.stop() }
        await ws.recordings.refresh()
        try snapshot(RecordingSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640), name: "pm20-recordings.png")

        let realID = try #require(manifest.recordings["real"])
        let info = try #require(ws.recordings.list.first(where: { $0.id == realID }))
        let model = RecordingPlayerModel(ticking: false)
        await model.load(info: info, service: ws)
        #expect(model.phase == .ready)

        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 600),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        let hosting = NSHostingView(rootView: RecordingPlayerView(model: model)
            .frame(width: 920, height: 600))
        hosting.frame = NSRect(x: 0, y: 0, width: 920, height: 600)
        window.contentView = hosting
        window.setContentSize(NSSize(width: 920, height: 600))
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        model.play()
        model.advance(by: 10)
        try await Task.sleep(for: .milliseconds(450))
        hosting.layoutSubtreeIfNeeded()
        let directory = try #require(output)
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: directory.appending(path: "pm20-player.png"))
                print("wrote pm20-player.png (\(png.count) bytes)")
            }
        }
        window.contentView = nil
        window.orderOut(nil)

        let corruptID = try #require(manifest.recordings["corrupt"])
        let corruptInfo = try #require(ws.recordings.list.first(where: { $0.id == corruptID }))
        let badModel = RecordingPlayerModel(ticking: false)
        await badModel.load(info: corruptInfo, service: ws)
        guard case .failed = badModel.phase else {
            Issue.record("expected corrupt recording failure")
            return
        }
        try snapshot(RecordingPlayerView(model: badModel),
                     size: NSSize(width: 920, height: 600), name: "pm20-player-error.png")
    }

    // MARK: - PM21

    @Test func capturesPM21() async throws {
        let manifest = try manifest()
        let context = try #require(manifest.contexts["containers_fake"])
        let ws = try await readyWorkspace("containers_fake", manifest: manifest)
        defer { ws.stop() }
        let store = ws.containers

        _ = try await renderHTTP("http://\(context.addr)/__fixture/scenario?name=stopped")
        await store.loadIfNeeded()
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-service-stopped.png")

        let apple = try #require(store.runtimes.first(where: { $0.runtime == "apple" }))
        store.beginStartService(apple)
        _ = await store.confirmStart()
        store.includeStopped = true
        await store.loadContainers(force: true)
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-running.png")

        ws.containers.searchText = "old-db"
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-filtered.png")
        ws.containers.searchText = ""

        _ = try await renderHTTP("http://\(context.addr)/__fixture/scenario?name=no_runtime")
        await store.refresh()
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-no-runtime.png")

        _ = try await renderHTTP("http://\(context.addr)/__fixture/scenario?name=empty")
        await store.refresh()
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-empty.png")

        _ = try await renderHTTP("http://\(context.addr)/__fixture/scenario?name=error")
        await store.refresh()
        try snapshot(ContainersView(workspace: ws).frame(width: 780, height: 640),
                     size: NSSize(width: 780, height: 640), name: "pm21-containers-error.png")
        try snapshot(ContainersView(workspace: ws).frame(width: 380, height: 600),
                     size: NSSize(width: 380, height: 600), name: "pm21-containers-narrow-light.png",
                     dark: false)
    }

    // MARK: - PM22

    @Test func capturesPM22() async throws {
        let manifest = try manifest()
        let ws = try await readyWorkspace("primary", manifest: manifest)
        defer { ws.stop() }
        let store = ws.rules

        await store.loadAlgo()
        var draft = try #require(store.algoDraft)
        let kexItems = draft.kex.split(separator: ",").map(String.init)
        if kexItems.count >= 2 { draft.kex = kexItems.reversed().joined(separator: ",") }
        store.setAlgoDraft(draft)
        _ = await store.saveAlgo()
        try snapshot(ConnectionAlgorithmSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640), name: "pm22-algorithm.png")
        store.beginResetAlgo()
        _ = await store.confirmPending()

        await store.loadRedactRules()
        try snapshot(SecuritySettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640), name: "pm22-security.png")
        try snapshot(SecuritySettingsView(workspace: ws),
                     size: NSSize(width: 380, height: 600), name: "pm22-security-narrow-light.png",
                     dark: false)

        await store.loadWebhook()
        store.setWebhookURL(manifest.webhookUrl)
        store.setWebhookEvent("exec_completed", enabled: true)
        store.setWebhookSecretInput(manifest.webhookSecret)
        _ = await store.saveWebhook()
        try snapshot(NotificationWebhookSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640), name: "pm22-webhook.png")
        store.setWebhookClearSecret(true)
        _ = await store.saveWebhook()

        await store.loadHighlightRules()
        store.beginAddHighlightRule()
        store.setHighlightDraft(keyword: "ERROR|错误", name: "错误高亮", color: "#FFD166",
                                isRegex: true, isCaseSensitive: false)
        _ = await store.saveHighlightEditor()
        try snapshot(TerminalRulesSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640), name: "pm22-highlight.png")
        store.beginAddHighlightRule()
        store.setHighlightDraft(keyword: "[unclosed", name: "坏正则", color: "red")
        _ = await store.saveHighlightEditor()
        try snapshot(TerminalRulesSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 640),
                     name: "pm22-highlight-editor-error.png")
        store.cancelHighlightEditor()

        // Actual terminal rendering with the live highlight rule.
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 680, height: 220))
        view.feed(Data("\u{1B}[37mERROR: 错误 日志\u{1B}[0m\r\nnormal line\r\n".utf8))
        view.highlightRules = store.highlightRules
        try snapshotView(view, size: NSSize(width: 680, height: 220),
                         name: "pm22-terminal-highlight.png")

        if let rule = store.highlightRules.first(where: { $0.keyword == "ERROR|错误" }) {
            store.beginDeleteHighlightRule(rule)
            _ = await store.confirmPending()
        }
    }

    // MARK: - PM23

    @Test func capturesPM23() async throws {
        let manifest = try manifest()
        let ws = try await readyWorkspace("primary", manifest: manifest)
        defer { ws.stop() }
        await ws.diagnostics.loadLog()
        try snapshot(DiagnosticsSettingsView(workspace: ws),
                     size: NSSize(width: 700, height: 680), name: "pm23-diagnostics.png")
        try snapshot(HelpAboutView(workspace: ws),
                     size: NSSize(width: 700, height: 680), name: "pm23-help-about.png")

        let empty = try await readyWorkspace("empty", manifest: manifest)
        defer { empty.stop() }
        #expect(empty.isFirstUse)
        let layout = testLayoutPreferences()
        layout.set(.side, shown: true)
        layout.set(.hosts, shown: true)
        try snapshot(HostSidebar(workspace: empty, action: Binding<HostAction?>.constant(nil),
                                 open: { _, _ in }, layout: layout),
                     size: NSSize(width: 320, height: 620), name: "pm23-onboarding.png")

        let stripped = try await readyWorkspace("stripped", manifest: manifest)
        defer { stripped.stop() }
        #expect(stripped.daemonVersion == manifest.helperVersion)
        try snapshot(ConfigSyncSettingsView(workspace: stripped, initialSection: .snapshots),
                     size: NSSize(width: 700, height: 640), name: "pm23-old-daemon-snapshots.png")
        try snapshot(DiagnosticsSettingsView(workspace: stripped),
                     size: NSSize(width: 700, height: 680), name: "pm23-old-daemon-diagnostics.png")
    }
}

private extension WebDavStore {
    /// Render-only helper: perform a confirmed push so the status card shows
    /// the real upload result.
    func pushForRender() async -> Bool {
        beginPush()
        return await confirmPending()
    }
}
