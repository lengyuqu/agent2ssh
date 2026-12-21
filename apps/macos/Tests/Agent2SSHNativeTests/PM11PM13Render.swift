import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the PM11 / PM12 / PM13 surfaces against a real daemon.
///
/// These are **offscreen renders of the real view tree**, not screen captures —
/// the distinction matters and is stated in the receipt. What they prove is that
/// the views mount, lay out and show the state the daemon reported; they do not
/// prove a human clicked anything.
///
/// Requires `AGENT2SSH_NATIVE_RENDER_DIR` and the fixture root that
/// `scripts/pm11-pm13-render.py` creates.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm11-pm13-render.py to capture PM11-PM13 evidence"))
@MainActor
struct PM11PM13Render {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func workspace() async throws -> Workspace {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        guard root.hasPrefix("/private/tmp/a2s-p3-"),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM11-PM13 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        let deadline = ContinuousClock.now + .seconds(30)
        while !(workspace.available && workspace.eventStreamOnline) {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "workspace 未上线：\(workspace.status) / \(workspace.eventError ?? "-")")
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        // Let the posture and the three integration sections load.
        try await Task.sleep(for: .milliseconds(700))
        await workspace.integrations.refreshAll()
        return workspace
    }

    @Test func capturesApprovalModeAndIntegrations() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let workspace = try await workspace()
        defer { workspace.stop() }
        let layout = testLayoutPreferences()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        // ── PM11: ask (the default) and full (the standing warning) ──────────
        await workspace.setApprovalMode(.ask)
        try await waitFor { workspace.approvalMode.mode == .ask }
        try snapshot(ApprovalPanel(workspace: workspace, layout: layout)
            .frame(width: 420, height: 640)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 420, height: 640),
                     to: directory.appending(path: "pm11-mode-ask.png"))

        await workspace.setApprovalMode(.full)
        try await waitFor { workspace.approvalMode.mode == .full }
        try snapshot(ApprovalPanel(workspace: workspace, layout: layout)
            .frame(width: 420, height: 640)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 420, height: 640),
                     to: directory.appending(path: "pm11-mode-full-warning.png"))

        // The review settings tab, with the same state.
        try snapshot(ReviewSettingsView(workspace: workspace)
            .frame(width: 560, height: 460)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 560, height: 460),
                     to: directory.appending(path: "pm11-review-settings-full.png"))

        // Focus mode: the top strip is the only chrome, so the badge must still be
        // there. Rendered as the real TopChrome in focus layout.
        layout.select(.focus)
        try snapshot(TopChrome(workspace: workspace, layout: layout,
                              page: .constant(.terminal), paletteOpen: .constant(false),
                              toggleSidebar: {}, toggleApprovals: {},
                              leaveFocus: {}, resumeExecution: {})
            .frame(width: 900, height: 40)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 900, height: 40),
                     to: directory.appending(path: "pm11-focus-mode-badge.png"))
        layout.select(.standard)

        // ── PM12 / PM13: the Agent integration page ─────────────────────────
        try snapshot(AgentIntegrationSettingsView(workspace: workspace)
            .frame(width: 700, height: 760)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 700, height: 760),
                     to: directory.appending(path: "pm12-agent-integrations.png"))

        // Narrow window: the same page at the settings sheet's minimum width.
        try snapshot(AgentIntegrationSettingsView(workspace: workspace)
            .frame(width: 420, height: 700)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 420, height: 700),
                     to: directory.appending(path: "pm12-agent-integrations-narrow.png"))

        // Light theme, to prove the panels do not hardcode dark colours.
        try snapshot(AgentIntegrationSettingsView(workspace: workspace)
            .frame(width: 700, height: 760)
            .background(Color(red: 0.98, green: 0.98, blue: 0.99))
            .environment(\.colorScheme, .light),
                     window: window, size: NSSize(width: 700, height: 760),
                     appearance: NSAppearance(named: .aqua),
                     to: directory.appending(path: "pm12-agent-integrations-light.png"))

        // Instance change: the store reports an explicit invalidation notice and
        // the page re-reads the (now offline) real state instead of showing the
        // previous instance's rows.
        workspace.integrations.bind(nil, revision: nil, capabilities: [])
        try snapshot(AgentIntegrationSettingsView(workspace: workspace)
            .frame(width: 700, height: 760)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 700, height: 760),
                     to: directory.appending(path: "pm12-agent-integrations-invalidated.png"))

        // Leave the fixture in `ask` so a later run is not surprised.
        await workspace.setApprovalMode(.ask)
    }

    private func waitFor(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            if ContinuousClock.now > deadline { throw DaemonError(message: "render 等待超时") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func snapshot(_ view: some View, window: NSWindow, size: NSSize,
                          appearance: NSAppearance? = nil, to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        window.contentView = hosting
        window.appearance = appearance ?? NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 6_000, "\(url.lastPathComponent) 看起来是空的")
    }
}
