import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the three P2 surfaces against a live daemon: the approval sidebar
/// with its filter, the activity feed with its filter and gap row, and the audit
/// page with its charts.
///
/// Requires `AGENT2SSH_NATIVE_RENDER_DIR` and the fixture root that
/// `scripts/pm08-pm10-fixture.py --render` creates.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_P2B_ROOT"] != nil,
                "Run scripts/pm08-pm10-fixture.py --render to capture PM08-PM10 evidence"))
@MainActor
struct P2ApprovalRender {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    @Test func capturesApprovalActivityAndAudit() async throws {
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
        // Load the audit page so the charts have rows to aggregate.
        workspace.queryAudit(AuditQuery())
        try await Task.sleep(for: .milliseconds(1200))

        let layout = testLayoutPreferences()
        let size = NSSize(width: 1000, height: 760)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        try snapshot(ApprovalPanel(workspace: workspace, layout: layout)
            .frame(width: 420, height: 640)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 420, height: 640),
                     to: directory.appending(path: "pm08-approval-panel.png"))

        try snapshot(ActivityView(review: workspace.review, online: workspace.eventStreamOnline,
                                  layout: layout, workspace: workspace)
            .frame(width: 760, height: 620)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: NSSize(width: 760, height: 620),
                     to: directory.appending(path: "pm09-activity.png"))

        try snapshot(AuditView(workspace: workspace, layout: layout)
            .frame(width: 1000, height: 760)
            .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                     window: window, size: size,
                     to: directory.appending(path: "pm10-audit.png"))

        // The charts are collapsed by default in the page, so the evidence shot
        // renders the aggregate view on its own with the rows the page loaded.
        let rows = workspace.review.audit
        for range in [AuditStatistics.Range.day, .month] {
            let stats = AuditStatistics.compute(rows: rows, range: range, limit: AuditQuery.limit)
            try snapshot(AuditChartEvidence(statistics: stats)
                .frame(width: 860, height: 420)
                .background(Color(red: 0.11, green: 0.12, blue: 0.14)),
                         window: window, size: NSSize(width: 860, height: 420),
                         to: directory.appending(path: "pm10-charts-\(range.rawValue.replacingOccurrences(of: " ", with: "-")).png"))
        }
    }

    private func snapshot(_ view: some View, window: NSWindow, size: NSSize,
                          to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 8_000, "\(url.lastPathComponent) 看起来是空的")
    }
}
