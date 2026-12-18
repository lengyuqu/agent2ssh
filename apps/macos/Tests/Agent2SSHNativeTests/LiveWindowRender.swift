import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the **real** `MainWindow` against a **real** daemon and a **real**
/// loopback SSH target, then writes the pixels to disk. This is the evidence
/// path when Screen Recording is not available to the session: the image is
/// produced by the same view the app mounts, with live session data.
///
/// Requires `AGENT2SSH_NATIVE_SMOKE_ROOT` (set by `scripts/smoke.py`) plus
/// `AGENT2SSH_NATIVE_RENDER_DIR`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/smoke.py with AGENT2SSH_NATIVE_RENDER_DIR to capture live evidence"))
@MainActor
struct LiveWindowRender {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    @Test func capturesTheLiveWindowInEveryMode() async throws {
        let directory = try #require(output)
        let environment = ProcessInfo.processInfo.environment
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        let settings = try DaemonSettings(environment: environment)
        let profile = URL(fileURLWithPath: root, isDirectory: true).appending(path: "profile", directoryHint: .isDirectory)
        guard root.hasPrefix("/private/tmp/a2sn-"),
              settings.directory.resolvingSymlinksInPath() == profile.resolvingSymlinksInPath(),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "Live render requires an isolated fixture profile.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        do {
            try await waitFor("live host list", workspace: workspace) {
                workspace.eventStreamOnline && !workspace.hosts.isEmpty
            }
        } catch {
            throw DaemonError(message: "hosts=\(workspace.hosts.count) online=\(workspace.eventStreamOnline) available=\(workspace.available) status=\(workspace.status) err=\(workspace.eventError ?? "-") refresh=\(workspace.refreshError ?? "-")")
        }
        // A real SSH PTY so the screenshot shows a live session, not a mock.
        let host = try #require(workspace.hosts.first)
        workspace.openTerminal(for: host.name)
        try await waitFor("live SSH terminal", workspace: workspace) {
            workspace.terminal?.isOpening == false && workspace.terminal?.terminalId != nil
        }

        let size = NSSize(width: 1190, height: 680)
        // One window for every capture: a window that hosted a live SwiftUI
        // tree must not be torn down between shots.
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.orderOut(nil)
        }
        for mode in LayoutMode.allCases {
            for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                let layout = testLayoutPreferences()
                layout.select(mode)
                let root = MainWindow(workspace: workspace, injectedLayout: layout)
                    .frame(width: size.width, height: size.height)
                let hosting = NSHostingView(rootView: root)
                window.contentView = hosting
                window.appearance = NSAppearance(named: appearance)
                window.setContentSize(size)
                hosting.layoutSubtreeIfNeeded()
                // Let SwiftUI settle its first pass without blocking the
                // cooperative pool.
                try await Task.sleep(for: .milliseconds(500))
                hosting.layoutSubtreeIfNeeded()
                let name = "live-\(mode.rawValue)-\(appearance == .darkAqua ? "dark" : "light").png"
                try snapshot(hosting, to: directory.appending(path: name))
            }
        }

        // The three widths U12/U17 call out, in the standard mode.
        let layout = testLayoutPreferences()
        // 1440/1190 exercise the four-column file list; 950/880 are the
        // narrow widths where the type and modification columns must drop.
        for width in [1440.0, 1190.0, 950.0, 880.0] {
            let root = MainWindow(workspace: workspace, injectedLayout: layout)
                .frame(width: width, height: 620)
            let hosting = NSHostingView(rootView: root)
            window.contentView = hosting
            window.appearance = NSAppearance(named: .darkAqua)
            window.setContentSize(NSSize(width: width, height: 620))
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            hosting.layoutSubtreeIfNeeded()
            try snapshot(hosting, to: directory.appending(path: "live-width-\(Int(width)).png"))
        }

        // The layout palette, in a real window: MF07's height and MF08's
        // accessibility children are both about this popover.
        let palette = LayoutPalette(layout: testLayoutPreferences())
            .frame(width: 420, height: 680)
        let paletteHost = NSHostingView(rootView: palette)
        window.contentView = paletteHost
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 420, height: 680))
        paletteHost.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        paletteHost.layoutSubtreeIfNeeded()
        try snapshot(paletteHost, to: directory.appending(path: "live-palette.png"))
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
    }

    private func waitFor(_ label: String, workspace: Workspace, _ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw DaemonError(message: "Timed out waiting for \(label).")
    }
}
