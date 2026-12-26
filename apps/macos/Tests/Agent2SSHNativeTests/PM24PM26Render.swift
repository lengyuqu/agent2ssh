import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Offscreen renders for PM24–PM26: overview, topology, command palette and
/// appearance/terminal surfaces. Enabled only when AGENT2SSH_NATIVE_RENDER_DIR
/// names an output directory, matching the other render suites.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil,
                "Set AGENT2SSH_NATIVE_RENDER_DIR to capture PM24-PM26 renders"))
@MainActor
struct PM24PM26Render {
    private var output: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]!,
            isDirectory: true)
    }

    private func host(_ name: String, address: String, user: String = "ops",
                      jump: String? = nil, proxy: String? = nil, tags: [String] = [],
                      group: String? = "dev") -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: address, user: user, port: 22, jumpHost: jump,
             proxyId: proxy, tags: tags, group: group)
    }

    private func approval(_ id: String, host: String, command: String, risk: String = "high") -> Approval {
        Approval(id: id, host: host, command: command, riskLevel: risk,
                 requestedAt: "2026-12-21T12:00:00Z", ttlSecs: 60, status: "pending",
                 context: nil, rewrittenCommand: nil, revokedAt: nil)
    }

    private func demoWorkspace(online: Bool = true) -> (Workspace, [UUID]) {
        let ws = Workspace()
        let ruleA = UUID()
        let ruleB = UUID()
        let rules = [
            ForwardRule(id: ruleA, host: "api-prod", direction: .local, bindPort: 15432,
                        targetHost: "db.internal", targetPort: 5432, name: "API → DB", groupId: nil, via: "bastion"),
            ForwardRule(id: ruleB, host: "worker", direction: .local, bindPort: 9000,
                        targetHost: "127.0.0.1", targetPort: 9000, name: nil, groupId: nil, via: nil)
        ]
        let stats = [
            ForwardStats(id: ruleA, host: "api-prod", state: .active, connected: true, listening: true,
                         connections: 2, bytesTx: 12_345, bytesRx: 67_890, effectivePort: 15432),
            ForwardStats(id: ruleB, host: "worker", state: .stopped, connected: false, listening: false,
                         connections: 0, bytesTx: 0, bytesRx: 0, effectivePort: nil)
        ]
        ws.seedForTest(
            hosts: [
                host("bastion", address: "203.0.113.10", user: "jump", tags: ["入口"]),
                host("api-prod", address: "10.0.1.8", jump: "bastion", proxy: "corp-proxy", tags: ["生产", "web"], group: "prod"),
                host("worker", address: "10.0.1.9", proxy: "corp-proxy", tags: ["队列"], group: "prod"),
                host("orphan", address: "10.0.2.4", tags: ["备用"])
            ],
            connections: [
                Connection(host: "api-prod", connected: true, healthy: true, reconnecting: false, lastError: nil),
                Connection(host: "worker", connected: false, healthy: false, reconnecting: false, lastError: nil)
            ],
            proxies: [
                HostProxy(id: "corp-proxy", name: "corp-http", protocolName: "http", host: "10.0.0.2", port: 3128, username: "ops")
            ],
            approvals: [
                approval("a1", host: "api-prod", command: "systemctl restart api", risk: "high"),
                approval("a2", host: "worker", command: "rm -rf /var/tmp/cache", risk: "high")
            ],
            online: online, hostsLoaded: true, streamOnline: online,
            version: "0.6.0", capabilities: ["containers.discover", "sftp.terminal", "approvals.write"],
            rules: rules, stats: stats, tunnelCapability: online ? .live : .withoutStats
        )
        return (ws, [ruleA, ruleB])
    }

    @Test func rendersPM24() throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let preferences = testLayoutPreferences()
        let (online, _) = demoWorkspace(online: true)
        try snapshot(OverviewView(workspace: online), size: NSSize(width: 900, height: 620),
                     name: "pm24-overview-online.png", dark: true)
        let (offline, _) = demoWorkspace(online: false)
        try snapshot(OverviewView(workspace: offline), size: NSSize(width: 900, height: 620),
                     name: "pm24-overview-offline.png", dark: false)
        try snapshot(ActivityView(review: online.review, online: true, layout: preferences,
                                  workspace: online), size: NSSize(width: 900, height: 640),
                     name: "pm24-activity-overview-segment.png", dark: true)
        try snapshot(TopologyView(workspace: online), size: NSSize(width: 1120, height: 720),
                     name: "pm24-topology-full.png", dark: true)
        try snapshot(TopologyView(workspace: online, initialSelection: "host:api-prod"),
                     size: NSSize(width: 1120, height: 720), name: "pm24-topology-node-detail.png", dark: false)
        try snapshot(TopologyView(workspace: online, initialSelection: "host:api-prod"),
                     size: NSSize(width: 520, height: 520), name: "pm24-topology-narrow.png", dark: false)
        let empty = Workspace()
        empty.seedForTest(hosts: [], online: true, hostsLoaded: true)
        try snapshot(TopologyView(workspace: empty), size: NSSize(width: 1120, height: 720),
                     name: "pm24-topology-empty.png", dark: false)
        // Complex jump/proxy relations with a cycle, missing reference and isolated node.
        let complex = Workspace()
        complex.seedForTest(
            hosts: [
                host("edge-a", address: "10.1.0.1", jump: "edge-b", proxy: "p1"),
                host("edge-b", address: "10.1.0.2", jump: "edge-a", proxy: "p1"),
                host("edge-c", address: "10.1.0.3", jump: "gone-jump"),
                host("edge-d", address: "10.1.0.4", proxy: "p2"),
                host("edge-e", address: "10.1.0.5")
            ],
            proxies: [HostProxy(id: "p1", name: "corp", protocolName: "socks5", host: "10.0.0.2", port: 1080)],
            online: true, hostsLoaded: true, version: "0.6.0")
        try snapshot(TopologyView(workspace: complex), size: NSSize(width: 1120, height: 720),
                     name: "pm24-topology-complex.png", dark: true)
    }

    @Test func rendersPM25() throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let (ws, _) = demoWorkspace()
        try snapshot(CommandPalette(workspace: ws), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-initial.png", dark: true)
        try snapshot(CommandPalette(workspace: ws, initialQuery: "生产"), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-chinese-host.png", dark: true)
        try snapshot(CommandPalette(workspace: ws, initialQuery: "api"), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-english-search.png", dark: false)
        try snapshot(CommandPalette(workspace: ws, initialQuery: ">ssh_exec"), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-mcp.png", dark: true)
        try snapshot(CommandPalette(workspace: ws, initialQuery: "审批"), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-approvals.png", dark: true)
        try snapshot(CommandPalette(workspace: ws, initialQuery: "zzz-no-match"), size: NSSize(width: 780, height: 560),
                     name: "pm25-palette-no-result.png", dark: false)
        try snapshot(CommandPalette(workspace: ws, initialQuery: "设置"), size: NSSize(width: 640, height: 460),
                     name: "pm25-palette-narrow.png", dark: true)
    }

    @Test func rendersPM26() throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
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
        let (ws, _) = demoWorkspace()
        // Appearance settings in Chinese dark, English light.
        prefs.setLanguage(.zhHans); prefs.setTheme(.dark); prefs.setTerminalPalette(.system); _ = prefs.setTerminalFontSize(13)
        try snapshot(LayoutPalette(layout: testLayoutPreferences()), size: NSSize(width: 440, height: 690),
                     name: "pm26-layout-zh.png", dark: false)
        try snapshot(AppearanceSettingsView(workspace: ws), size: NSSize(width: 700, height: 640),
                     name: "pm26-appearance-settings-zh-dark.png", dark: true)
        prefs.setLanguage(.en); prefs.setTheme(.light); prefs.setTerminalPalette(.highContrast); _ = prefs.setTerminalFontSize(16)
        try snapshot(LayoutPalette(layout: testLayoutPreferences()), size: NSSize(width: 440, height: 690),
                     name: "pm26-layout-en.png", dark: false)
        try snapshot(AppearanceSettingsView(workspace: ws), size: NSSize(width: 700, height: 640),
                     name: "pm26-appearance-settings-en-light.png", dark: false)
        // English management surfaces.
        try snapshot(HelpAboutView(workspace: ws), size: NSSize(width: 700, height: 640),
                     name: "pm26-help-en.png", dark: false)
        try snapshot(ActivityView(review: ws.review, online: true, layout: testLayoutPreferences(), workspace: ws),
                     size: NSSize(width: 900, height: 620), name: "pm26-overview-en.png", dark: true)
        try snapshot(CommandPalette(workspace: ws), size: NSSize(width: 780, height: 560),
                     name: "pm26-palette-en.png", dark: true)
        try snapshot(TopologyView(workspace: ws), size: NSSize(width: 1120, height: 720),
                     name: "pm26-topology-en.png", dark: false)
        // Chinese/English main window chrome.
        prefs.setLanguage(.zhHans)
        let layout = testLayoutPreferences()
        try snapshot(MainWindow(workspace: ws, injectedLayout: layout), size: NSSize(width: 1190, height: 680),
                     name: "pm26-main-zh-dark.png", dark: true)
        prefs.setLanguage(.en)
        try snapshot(MainWindow(workspace: ws, injectedLayout: testLayoutPreferences()), size: NSSize(width: 1190, height: 680),
                     name: "pm26-main-en-light.png", dark: false)
        // Terminal palettes at 16 pt and 13 pt comparison.
        for choice in TerminalPaletteChoice.allCases {
            prefs.setTerminalPalette(choice)
            _ = prefs.setTerminalFontSize(16)
            try snapshotTerminal(name: "pm26-terminal-\(choice.rawValue)-16pt.png", dark: choice == .dark)
        }
        prefs.setTerminalPalette(.dark)
        _ = prefs.setTerminalFontSize(13)
        try snapshotTerminal(name: "pm26-terminal-dark-13pt.png", dark: true)
        _ = prefs.setTerminalFontSize(16)
        try snapshotTerminal(name: "pm26-terminal-dark-16pt.png", dark: true)
        // Replay uses the same palette/font, still read-only.
        prefs.setTerminalPalette(.highContrast)
        _ = prefs.setTerminalFontSize(16)
        try snapshotReplay(name: "pm26-replay-highcontrast-16pt.png")
    }

    // MARK: Snapshot helpers

    private func snapshot(_ view: some View, size: NSSize, name: String, dark: Bool) throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let wrapped = view.frame(width: size.width, height: size.height)
            .environment(\.colorScheme, dark ? .dark : .light)
            .preferredColorScheme(dark ? .dark : .light)
        let hosting = NSHostingView(rootView: AnyView(wrapped))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            throw DaemonError(message: "no bitmap for \(name)")
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw DaemonError(message: "no png for \(name)")
        }
        guard png.count > 4_000 else { throw DaemonError(message: "\(name) looks empty (\(png.count) bytes)") }
        try png.write(to: output.appending(path: name))
        window.contentView = nil
        window.orderOut(nil)
        print("wrote \(name) (\(png.count) bytes)")
    }

    private let sampleBytes = Data("""
    \u{1B}[1;32mok\u{1B}[0m  \u{1B}[31merror\u{1B}[0m \u{1B}[38;5;208m256-color\u{1B}[0m \u{1B}[38;2;120;180;255mtruecolor\u{1B}[0m \u{1B}[7minverse\u{1B}[0m\r
    \u{1B}[4munderline\u{1B}[0m  bold \u{1B}[1mBOLD\u{1B}[0m  中文终端输入输出  😀 emoji\r
    $ ssh ops@api-prod \u{1B}[36m~/deploy\u{1B}[0m $ echo "hello"\r
    hello\r
    """.utf8)

    private func snapshotTerminal(name: String, dark: Bool) throws {
        _ = NSApplication.shared
        let view = TerminalInputView(frame: NSRect(x: 0, y: 0, width: 620, height: 220))
        view.feed(sampleBytes)
        try snapshotView(view, size: NSSize(width: 620, height: 220), name: name, dark: dark)
    }

    private func snapshotReplay(name: String) throws {
        _ = NSApplication.shared
        let view = ReplayTerminalView(cols: 64, rows: 8)
        view.feed(sampleBytes)
        try snapshotView(view, size: NSSize(width: 620, height: 200), name: name, dark: true)
    }

    private func snapshotView(_ view: NSView, size: NSSize, name: String, dark: Bool) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        view.needsDisplay = true
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw DaemonError(message: "no bitmap for \(name)")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw DaemonError(message: "no png for \(name)")
        }
        guard png.count > 2_000 else { throw DaemonError(message: "\(name) looks empty") }
        try png.write(to: output.appending(path: name))
        window.contentView = nil
        window.orderOut(nil)
        print("wrote \(name) (\(png.count) bytes)")
    }
}
