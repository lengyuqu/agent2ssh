import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the real `MainWindow` with the sessions section and the broadcast
/// sheet, against a live daemon, so the evidence comes from the same view tree
/// the app mounts.
///
/// Requires `AGENT2SSH_NATIVE_RENDER_DIR` (set by `scripts/pm15-pm17-fixture.py
/// --render`) and the fixture root that script creates.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_P2_ROOT"] != nil,
                "Run scripts/pm15-pm17-fixture.py --render to capture PM15/PM17 evidence"))
@MainActor
struct P2Render {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    @Test func capturesSessionsAndBroadcast() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_P2_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-p2-"))

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        // Wait for the daemon, then give the session store a moment to load.
        let deadline = ContinuousClock.now + .seconds(30)
        while !(workspace.available && workspace.eventStreamOnline) {
            if ContinuousClock.now > deadline { throw DaemonError(message: "workspace 未上线") }
            try await Task.sleep(for: .milliseconds(60))
        }
        workspace.sessions.load()
        try await Task.sleep(for: .milliseconds(900))

        // Open two terminals so the broadcast sheet has real candidates: a pane
        // without a `terminal_id` is not offerable, so the sheet must be built
        // after the sockets are actually up.
        workspace.openTerminal(for: "a")
        try await Task.sleep(for: .milliseconds(1200))
        if let first = workspace.terminal {
            workspace.splitTerminal(.right)
            _ = first
        }
        try await Task.sleep(for: .milliseconds(1500))

        let size = NSSize(width: 1280, height: 820)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        // The sessions section is a segment of the activity page; the shell has
        // no programmatic route to it, so the view is mounted directly with the
        // same layout preferences the app uses.
        let layout = testLayoutPreferences()
        layout.set(.activity, shown: true)
        let sessionsView = SessionsView(workspace: workspace, layout: layout)
            .frame(width: 780, height: 620)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14))
        try snapshot(sessionsView, window: window, size: NSSize(width: 780, height: 620),
                     to: directory.appending(path: "pm15-sessions.png"))

        // The broadcast sheet, with the candidates the workspace really has.
        let model = workspace.broadcast
        workspace.broadcast.bind(Daemon(settings: try DaemonSettings()),
                                 revision: workspace.hostRevision)
        model.present(candidates: workspace.broadcastCandidates(),
                      revision: workspace.hostRevision)
        model.command = "uptime"
        let sheet = BroadcastSheet(workspace: workspace, model: model)
            .frame(width: 660, height: 560)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14))
            .environment(\.colorScheme, .dark)
        try snapshot(sheet, window: window, size: NSSize(width: 660, height: 560),
                     to: directory.appending(path: "pm17-broadcast-sheet.png"))

        // And the whole window, for the layout evidence.
        let main = MainWindow(workspace: workspace, injectedLayout: testLayoutPreferences())
            .frame(width: size.width, height: size.height)
        try snapshot(main, window: window, size: size,
                     to: directory.appending(path: "pm15-pm17-window.png"))
    }

    private func snapshot(_ view: some View, window: NSWindow, size: NSSize,
                          to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 10_000, "\(url.lastPathComponent) 看起来是空的")
    }
}
