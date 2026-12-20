import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// PM04 / PM05 in a real window, rendered off-screen.
///
/// The batch bar, the confirmation sheet and the import sheet are SwiftUI views
/// whose *state* is what the cards are about — which hosts are ticked, what the
/// confirmation lists, what the preview says. Rendering them in a real
/// `NSWindow` and capturing it is the only way to check the wording a person
/// actually sees, and it needs no keystrokes, so it cannot disturb another
/// application.
///
/// Enabled by `AGENT2SSH_PM0405_RENDER_DIR`, so a normal `swift test` run is
/// unaffected.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_PM0405_RENDER_DIR"] != nil,
                "Set AGENT2SSH_PM0405_RENDER_DIR to capture the PM04/PM05 UI"))
struct HostBatchRenderTests {
    private var directory: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_PM0405_RENDER_DIR"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
    }

    @Test @MainActor func captureBatchAndImportUI() async throws {
        let directory = try #require(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 560),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        // ── The confirmation sheet, with a mixed selection ────────────────
        // A: deletable. B: retained. C: a jump host referenced by D.
        let hosts = [
            host("alpha"), host("bravo"), host("charlie"), host("delta", jump: "charlie"),
        ]
        let plan = HostBatchPlanner.plan(selected: ["alpha", "bravo", "charlie"],
                                         hosts: hosts, visible: ["alpha", "bravo"],
                                         retained: ["bravo"], connecting: [], canWrite: true)
        // `charlie` is visible in this list, so the hidden set is empty; the
        // sheet is rendered with the plan the sidebar would build.
        try await render(HostBatchDeleteSheet(workspace: Workspace(daemon: nil), plan: plan,
                                              revision: nil, finished: {}),
                         window: window, size: NSSize(width: 560, height: 520),
                         to: directory.appending(path: "pm04-confirm.png"))

        // ── The result sheet: partial success and skips ───────────────────
        let report = HostBatchReport(outcomes: [
            HostBatchOutcome(host: hosts[0], result: .deleted),
            HostBatchOutcome(host: hosts[1], result: .skipped(.retained)),
            HostBatchOutcome(host: hosts[2], result: .skipped(.referencedBy(["delta"]))),
        ], stoppedEarly: false)
        try await render(HostBatchResultPreview(report: report),
                         window: window, size: NSSize(width: 560, height: 400),
                         to: directory.appending(path: "pm04-result.png"))

        // ── The import preview ────────────────────────────────────────────
        let preview = try decodeReport(dryRun: true, sealed: 0)
        try await render(NetcattyReportPreview(report: preview),
                         window: window, size: NSSize(width: 600, height: 460),
                         to: directory.appending(path: "pm05-preview.png"))

        // ── The import result ─────────────────────────────────────────────
        let result = try decodeReport(dryRun: false, sealed: 2)
        try await render(NetcattyReportPreview(report: result),
                         window: window, size: NSSize(width: 600, height: 460),
                         to: directory.appending(path: "pm05-result.png"))

        print("PM04/PM05 renders written to \(directory.path)")
    }

    @MainActor
    private func render(_ view: some View, window: NSWindow, size: NSSize, to url: URL) async throws {
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "screencapture failed for \(url.lastPathComponent)")
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        try #require(bytes > 8_000, "\(url.lastPathComponent) looks empty (\(bytes) bytes)")
    }

    @MainActor
    private func decodeReport(dryRun: Bool, sealed: Int) throws -> NetcattyImportReport {
        let json = """
        {"dryRun":\(dryRun),"hostsPlanned":7,
         "hostsImported":["alpha","bravo","charlie"],
         "hostsSkippedExisting":["poc"],"hostsRenamed":[["dup","dup-2"]],
         "keysWritten":["import-key"],"keysSkippedExisting":["old-key"],
         "passwordsSealed":\(sealed),"groupsCreated":["imported-group"],
         "snippetsImported":["deploy"],"snippetsSkippedExisting":["ls"],
         "jumpHostsLinked":2,
         "warnings":["host 'x' carried an unreachable key path"],
         "forwardsNotImported":["agent2ssh forward start alpha --local 127.0.0.1:8080 --remote ?:?"]}
        """
        return try Daemon.decode(NetcattyImportReport.self, from: Data(json.utf8))
    }

    @MainActor
    private func host(_ name: String, jump: String? = nil) -> Agent2SSHNative.Host {
        Agent2SSHNative.Host(name: name, host: "127.0.0.1", user: "tester", port: 22,
                             keyPath: nil, jumpHost: jump, proxyId: nil, riskOverride: nil,
                             tags: nil, group: "default", env: nil, role: nil, owner: nil,
                             initCommand: nil, aiAllowed: nil)
    }
}

/// The result half of the batch sheet, without the sheet's live state, so the
/// report wording can be rendered on its own.
private struct HostBatchResultPreview: View {
    let report: HostBatchReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("删除结果").font(.title2.bold())
            Text(report.summary).font(.callout.weight(.medium))
            ScrollView {
                Text(report.detail)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 260)
            HStack { Spacer(); Button("完成") {}.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
    }
}

/// The report half of the import sheet, for the same reason.
private struct NetcattyReportPreview: View {
    let report: NetcattyImportReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(report.dryRun ? "导入预览" : "导入完成").font(.title2.bold())
            Text(report.headline).font(.callout.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(report.detailLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxHeight: 300)
            HStack {
                Spacer()
                Button("取消") {}
                Button(report.dryRun ? "确认导入" : "完成") {}.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}
