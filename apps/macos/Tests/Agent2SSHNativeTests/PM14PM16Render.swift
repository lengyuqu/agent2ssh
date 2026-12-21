import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// Renders the PM14 and PM16 surfaces against a **real daemon** with a **real
/// loopback sshd** and the fixture's synthetic playbooks and environments.
///
/// These are **offscreen renders of the real view tree**, not screen captures —
/// the distinction matters and is stated in the receipt. What they prove is that
/// the views mount, lay out, and show the state the daemon reported; they do not
/// prove a human clicked anything.
///
/// Requires `AGENT2SSH_NATIVE_RENDER_DIR` and the fixture root that
/// `scripts/pm14-pm16-fixture.py --render <dir>` creates.
@Suite(.serialized,
       .enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"] != nil
                && ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_SMOKE_ROOT"] != nil,
                "Run scripts/pm14-pm16-fixture.py --render <dir> to capture PM14-PM16 evidence"))
@MainActor
struct PM14PM16Render {
    private var output: URL? {
        ProcessInfo.processInfo.environment["AGENT2SSH_NATIVE_RENDER_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func workspace() async throws -> (Workspace, PM14RenderGuard) {
        let environment = ProcessInfo.processInfo.environment
        let settings = try DaemonSettings(environment: environment)
        let root = try #require(environment["AGENT2SSH_NATIVE_SMOKE_ROOT"])
        guard root.hasPrefix("/private/tmp/a2s-p4-"),
              settings.baseURL.host == "127.0.0.1", settings.baseURL.port != 7722
        else { throw DaemonError(message: "This suite requires the isolated PM14-PM16 fixture.") }
        _ = NSApplication.shared
        let workspace = Workspace()
        workspace.start()
        let deadline = ContinuousClock.now + .seconds(30)
        while !(workspace.available && workspace.eventStreamOnline) {
            if ContinuousClock.now > deadline {
                throw DaemonError(message: "workspace 未上线：\(workspace.status)")
            }
            try await Task.sleep(for: .milliseconds(60))
        }
        await workspace.refreshLocalEnvironments()
        return (workspace, PM14RenderGuard(workspace: workspace))
    }

    private func store(_ workspace: Workspace) async -> PlaybookStore {
        let store = PlaybookStore()
        store.bind(workspace, revision: workspace.hostRevision, canWrite: workspace.canWritePlaybooks)
        await store.reload()
        return store
    }

    private func snapshot(_ view: some View, window: NSWindow, size: NSSize,
                          dark: Bool = true, to url: URL) throws {
        let hosting = NSHostingView(rootView: AnyView(view))
        window.contentView = hosting
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(size)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        hosting.layoutSubtreeIfNeeded()
        let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: url)
        try #require(png.count > 8_000, "\(url.lastPathComponent) 看起来是空的")
        print("wrote \(url.lastPathComponent) (\(png.count) bytes)")
    }

    @Test func capturesPlaybookListAndEditor() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (workspace, guardBox) = try await workspace()
        defer { guardBox.close() }
        let store = await store(workspace)
        #expect(store.select(name: "发布探针"))
        store.setEditorMode(.form)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }
        let size = NSSize(width: 1120, height: 740)

        // 1. The list plus the form editor, with the parameterised playbook open.
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: size,
                     to: directory.appending(path: "pm14-list-editor.png"))

        // 2. The YAML view of the same playbook.
        store.setEditorMode(.yaml)
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: size,
                     to: directory.appending(path: "pm14-yaml.png"))

        // 3. A YAML syntax error: the text is kept and the line is named.
        store.setYAMLText("name: [unclosed\nsteps:\n  - echo hi\n")
        _ = store.applyYAML(switchingToForm: false)
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: size,
                     to: directory.appending(path: "pm14-yaml-error.png"))
        store.setEditorMode(.form)
    }

    @Test func capturesDryRunAndRunResults() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (workspace, guardBox) = try await workspace()
        defer { guardBox.close() }
        let store = await store(workspace)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 900),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        // 4. A dry run, including the parameter row it resolved.
        #expect(store.select(name: "发布探针"))
        store.setParamValue("name", "渲染预演")
        await store.runDryRun()
        for _ in 0..<200 where store.dryRun == nil && store.dryRunError == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: NSSize(width: 1120, height: 900),
                     to: directory.appending(path: "pm14-dry-run.png"))

        // 5. A successful two-step run.
        store.runHost = "poc"
        store.requestRun()
        await store.confirmPending()
        for _ in 0..<400 where store.runResult == nil && store.runError == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: NSSize(width: 1120, height: 900),
                     to: directory.appending(path: "pm14-run-success.png"))

        // 6. The failing second step: the third is absent, not "successful".
        #expect(store.select(name: "第二步失败"))
        await store.runDryRun()
        for _ in 0..<200 where store.dryRun == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        store.runHost = "poc"
        store.requestRun()
        await store.confirmPending()
        for _ in 0..<400 where store.runResult == nil && store.runError == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: NSSize(width: 1120, height: 900),
                     to: directory.appending(path: "pm14-run-failed.png"))
    }

    /// New PM14 states after the review fixes: an unapplied YAML edit (dirty
    /// marker, stale preview, disabled buttons, blocked run) and a save-as
    /// overwrite prompt. The PNGs are inspected offscreen for Chinese text,
    /// warning colours, button state and layout.
    @Test func capturesUnappliedYAMLAndSaveAsOverwriteStates() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (workspace, guardBox) = try await workspace()
        defer { guardBox.close() }
        let store = await store(workspace)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 900),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }
        let size = NSSize(width: 1120, height: 900)

        #expect(store.select(name: "发布探针"))
        store.runHost = "poc"
        await store.runDryRun()
        for _ in 0..<200 where store.dryRun == nil && store.dryRunError == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.previewIsCurrent)
        store.setEditorMode(.yaml)
        let edited = store.yamlText.replacingOccurrences(of: "a2s-step-one", with: "unsaved-render")
        store.setYAMLText(edited)
        #expect(store.hasUnappliedYAMLChanges)
        #expect(!store.previewIsCurrent)
        #expect(store.runBlockedReason != nil)
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: size,
                     to: directory.appending(path: "pm14-yaml-unapplied.png"))

        // Back to a clean form, then save-as onto an existing playbook.
        store.requestRegenerateYAML()
        await store.confirmPending()
        #expect(store.hasUnappliedYAMLChanges == false)
        #expect(store.select(name: "简单探针"))
        store.setEditorMode(.form)
        store.setName("发布探针")
        store.requestSave()
        guard case .saveAsOverwrite(let from, let to, _) = store.pending else {
            Issue.record("expected a save-as overwrite prompt, got \(String(describing: store.pending))")
            return
        }
        #expect(from == "简单探针")
        #expect(to == "发布探针")
        try snapshot(PlaybooksWindow(workspace: workspace, store: store,
                                     coordinator: PlaybooksCoordinator()),
                     window: window, size: size,
                     to: directory.appending(path: "pm14-save-as-overwrite.png"))
        store.cancelPending()
    }

    @Test func capturesTheLocalEnvironmentPicker() async throws {
        let directory = try #require(output)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let (workspace, guardBox) = try await workspace()
        defer { guardBox.close() }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.orderOut(nil) }

        let model = ExecutionModel(service: workspace, hosts: workspace.hosts)
        model.adopt(workspace.localEnvironments)
        model.setSingleTarget(.namedEnvironment("local:probe"))
        model.setSingleCommand("echo \"$A2S_PROBE_VAR\" && pwd")

        // 7. The picker with the named environment selected.
        try snapshot(ExecutionWindow(workspace: workspace, model: model,
                                     coordinator: ExecutionCoordinator()),
                     window: window, size: NSSize(width: 1180, height: 760),
                     to: directory.appending(path: "pm16-local-environments.png"))

        // 8. An invalid definition: drawn, disabled, with its reason.
        let invalid = LocalEnvironment(id: "local:broken", base: "nope",
                                       description: "非法环境", envCount: 0,
                                       source: "user", valid: false,
                                       problem: "unknown base 'nope': expected default or one of zsh, bash, sh, pwsh")
        model.adopt(LocalEnvironmentCatalog(rows: workspace.localEnvironments.rows + [invalid]))
        try snapshot(ExecutionWindow(workspace: workspace, model: model,
                                     coordinator: ExecutionCoordinator()),
                     window: window, size: NSSize(width: 1180, height: 760),
                     to: directory.appending(path: "pm16-invalid-environment.png"))

        // 9. A narrow window, to prove the picker does not clip.
        try snapshot(ExecutionWindow(workspace: workspace, model: model,
                                     coordinator: ExecutionCoordinator()),
                     window: window, size: NSSize(width: 900, height: 640),
                     to: directory.appending(path: "pm16-narrow.png"))

        // 10. The light appearance.
        try snapshot(ExecutionWindow(workspace: workspace, model: model,
                                     coordinator: ExecutionCoordinator()),
                     window: window, size: NSSize(width: 1180, height: 760), dark: false,
                     to: directory.appending(path: "pm16-light.png"))
    }
}

@MainActor
final class PM14RenderGuard {
    private let workspace: Workspace
    init(workspace: Workspace) { self.workspace = workspace }
    func close() { workspace.stop() }
}
