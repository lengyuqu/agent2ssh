import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the two surfaces PM09-R1 changed: the approval sidebar with a revealed
/// card (filter lifted, card highlighted), and the activity page with a revealed
/// event (segment switched, row expanded).
///
/// Requires `AGENT2SSH_NATIVE_RENDER_DIR` and the fixture root that
/// `scripts/pm09-locate-render.py` creates.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_P2B_ROOT"] != nil,
                "Run scripts/pm09-locate-render.py to capture PM09-R1 evidence"))
@MainActor
struct PM09LocateRender {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    @Test func capturesTheRevealedApprovalAndEvent() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root = try #require(ProcessInfo.processInfo.environment["AGENT2SSH_P2B_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-p2b-"))

        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        defer { workspace.stop() }
        let deadline = ContinuousClock.now + .seconds(30)
        while !(workspace.available && workspace.eventStreamOnline) {
            if ContinuousClock.now > deadline { throw DaemonError(message: "workspace 未上线") }
            try await Task.sleep(for: .milliseconds(60))
        }
        workspace.queryAudit(AuditQuery())
        try await Task.sleep(for: .milliseconds(1000))

        let layout = testLayoutPreferences()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        // A reveal request naming a real pending card, as a tapped notification
        // would produce. The panel's own `reveal` lifts the filter and highlights.
        if let first = workspace.approvals.first {
            workspace.locateRequest = LocateRequest(target: .approval(first.id),
                                                    revision: workspace.hostRevision)
        }
        try snapshot(ApprovalPanel(workspace: workspace, layout: layout)
            .frame(width: 420, height: 640)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 420, height: 640),
                     to: directory.appending(path: "pm09-locate-approval.png"))

        // An event reveal: the activity page switches to the events segment and
        // expands the row.
        if let eventRow = workspace.review.activity.compactMap({ item -> DaemonEvent? in
            guard case .event(let event) = item else { return nil }
            return event
        }).first {
            workspace.locateRequest = LocateRequest(target: .event(eventRow.id),
                                                    revision: workspace.hostRevision)
        }
        try snapshot(ActivityView(review: workspace.review, online: workspace.eventStreamOnline,
                                  layout: layout, workspace: workspace)
            .frame(width: 760, height: 620)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 760, height: 620),
                     to: directory.appending(path: "pm09-locate-activity.png"))
    }

    private func snapshot(_ view: some View, window: NSWindow, size: NSSize,
                          to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 8_000, "\(url.lastPathComponent) 看起来是空的")
    }
}
