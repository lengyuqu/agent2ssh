import AppKit
import SwiftUI

struct CloseRetentionSummary: Equatable, Sendable {
    private(set) var layouts = 0
    private(set) var tabs = 0
    private(set) var panes = 0
    private(set) var executionDrafts = 0
    private(set) var snippetDrafts = 0
    private(set) var playbookDrafts = 0
    private(set) var approvalPolicyDrafts = 0
    let fileDrafts: Int

    init(work: [WorkRecoveryRecord.Payload] = [], fileDrafts: Int = 0) {
        self.fileDrafts = fileDrafts
        for payload in work {
            switch payload {
            case .terminal(let layout):
                layouts += 1
                tabs += layout.tabs.count
                panes += layout.tabs.reduce(0) { $0 + $1.panes.count }
            case .single, .batch: executionDrafts += 1
            case .snippet: snippetDrafts += 1
            case .playbook: playbookDrafts += 1
            case .approvalPolicy: approvalPolicyDrafts += 1
            }
        }
    }

    var workCount: Int { layouts + executionDrafts + snippetDrafts + playbookDrafts + approvalPolicyDrafts }

    var lines: [String] {
        var lines: [String] = []
        if layouts > 0 { lines.append(L("终端布局：\(layouts) 套（\(tabs) 个标签页，\(panes) 个窗格）")) }
        if executionDrafts > 0 { lines.append(L("执行命令草稿：\(executionDrafts) 份")) }
        if fileDrafts > 0 { lines.append(L("未保存的文件草稿：\(fileDrafts) 份")) }
        if snippetDrafts > 0 { lines.append(L("命令片段草稿：\(snippetDrafts) 份")) }
        if playbookDrafts > 0 { lines.append(L("剧本草稿：\(playbookDrafts) 份")) }
        if approvalPolicyDrafts > 0 { lines.append(L("审批策略草稿：\(approvalPolicyDrafts) 份")) }
        return lines
    }
}

struct CloseProtectionSummary: Equatable, Sendable {
    let sessionTitles: [String]
    let sessionAddress: String?
    let activeTransfers: Int
    let broadcastInFlight: Bool
    let executionInFlight: Bool
    let playbookDirty: Bool
    /// F27: unsaved file drafts (unconfirmed saves stay dirty too).
    var editorDirtyDrafts: Int = 0
    /// F27: file writes currently in flight. Closing/quitting warns once.
    var editorSaving: Int = 0
    var workDraftKinds: Set<WorkRecoveryRecord.Kind> = []
    var approvalPolicyDraft = false
    var retention = CloseRetentionSummary()

    var workDrafts: Int { workDraftKinds.count }

    var needsConfirmation: Bool {
        !sessionTitles.isEmpty || activeTransfers > 0 || broadcastInFlight
            || executionInFlight || playbookDirty || editorDirtyDrafts > 0 || editorSaving > 0 || workDrafts > 0
            || approvalPolicyDraft
    }
}

@MainActor
enum TerminalClosePrompt {
    static func summarize(_ workspace: Workspace) -> CloseProtectionSummary {
        var live = workspace.tabs.live
        if let session = workspace.containerTerminal, !session.isClosed { live.append(session) }
        if let session = workspace.quickTerminal.session, !session.isClosed { live.append(session) }
        let model = workspace.execution.model
        return CloseProtectionSummary(
            sessionTitles: live.map { session in workspace.remoteServiceName.map { $0 + " / " + session.title } ?? session.title },
            sessionAddress: live.count == 1 ? live.first?.address : nil,
            activeTransfers: live.filter { $0.files.transferring }.count +
                (workspace.fileBrowser.transferring ? 1 : 0) + (workspace.backgroundFileTransfers.active ? 1 : 0),
            broadcastInFlight: workspace.broadcast.phase == .submitting,
            executionInFlight: (model?.singleBusy == true) || (model?.batchBusy == true) ||
                workspace.remoteTaskRequests > 0 || workspace.sharedFiles.submittingSelectedBatch,
            playbookDirty: workspace.playbooks.store?.hasUnsavedChanges == true,
            editorDirtyDrafts: workspace.remoteEditors.dirtyDraftCount,
            editorSaving: workspace.remoteEditors.savingDraftCount,
            workDraftKinds: workspace.workRecovery.activeKinds,
            approvalPolicyDraft: workspace.approvalPolicies.isDirtyOrWriting,
            retention: CloseRetentionSummary(
                work: workspace.workRecovery.retainedExitPayloads,
                fileDrafts: workspace.remoteEditors.drafts.values.filter(\.hasRetainableExitDraft).count))
    }

    static func message(for summary: CloseProtectionSummary, quitting: Bool) -> (title: String, detail: String) {
        let title: String
        var lines: [String] = []
        if let first = summary.sessionTitles.first {
            if summary.sessionTitles.count == 1 {
                title = L("结束「\(first)」的终端会话？")
                if let address = summary.sessionAddress {
                    lines.append(L("\(address)\n正在运行的命令可能中断。"))
                } else {
                    lines.append(L("正在运行的命令可能中断。"))
                }
            } else {
                title = L("结束 \(summary.sessionTitles.count) 个终端会话？")
                let sample = summary.sessionTitles.prefix(4).joined(separator: L("、"))
                lines.append(L("\(sample)\(summary.sessionTitles.count > 4 ? L(" 等") : "")\n这些终端中运行的命令可能中断。"))
            }
        } else {
            title = quitting ? L("确定退出 Agent2SSH？") : L("确定关闭窗口？")
        }
        if summary.activeTransfers > 0 {
            lines.append(L("\n关闭会停止仍在进行的 \(summary.activeTransfers) 个文件传输。已完成的文件会保留。"))
        }
        if summary.broadcastInFlight {
            lines.append(L("\n正在进行的终端广播可能中断或结果待确认。"))
        }
        if summary.executionInFlight {
            lines.append(L("\n正在进行的单机或批量执行可能中断或结果待确认。"))
        }
        if summary.playbookDirty {
            lines.append(summary.workDraftKinds.contains(.playbook)
                ? L("\n剧本编辑器中有未保存的草稿。")
                : L("\n剧本编辑器中有未保存的草稿，关闭后将丢失。"))
        }
        if summary.approvalPolicyDraft {
            lines.append("\n" + L("审批策略有未保存的草稿或待确认的写入。"))
        }
        if summary.editorSaving > 0 {
            lines.append(L("\n有 \(summary.editorSaving) 个文件正在保存，关闭或退出可能中断写入并导致结果待确认。"))
        }
        if summary.editorDirtyDrafts > 0 && summary.retention.fileDrafts == 0 {
            lines.append(L("\n文件编辑器中有 \(summary.editorDirtyDrafts) 份未保存草稿。"))
        }
        let retained = summary.retention.lines
        if !retained.isEmpty {
            let heading = L("可保留供下次恢复")
            let note = L("保留的草稿和布局不包含运行中的进程。")
            let list = ([heading] + retained.map { "• " + $0 } + [note]).joined(separator: "\n")
            lines.append((lines.isEmpty ? "" : "\n\n") + list)
        }
        let unavailableWork = summary.workDrafts - summary.retention.workCount
        if unavailableWork > 0 {
            lines.append("\n" + L("当前无法确认可保留 \(unavailableWork) 项工作草稿或终端布局。"))
        }
        let unavailableFiles = summary.editorDirtyDrafts + summary.editorSaving - summary.retention.fileDrafts
        if unavailableFiles > 0 {
            lines.append("\n" + L("当前无法确认可保留 \(unavailableFiles) 份文件草稿。"))
        }
        return (title, lines.joined())
    }

    enum DraftDecision: Equatable {
        case proceed, keep, discard
    }

    static func confirm(_ workspace: Workspace, quitting: Bool, closeLabel: String? = nil) -> Bool {
        if !quitting, !workspace.workRecovery.flush() {
            showRecoveryFailure()
            return false
        }
        guard let decision = decide(workspace, quitting: quitting, closeLabel: closeLabel) else { return false }
        return apply(decision, to: workspace)
    }

    static func confirmQuit(
        _ workspaces: [Workspace],
        decide: @MainActor (Workspace) -> DraftDecision? = { TerminalClosePrompt.decide($0, quitting: true) },
        apply: @MainActor (DraftDecision, Workspace) -> Bool = { TerminalClosePrompt.apply($0, to: $1) }
    ) -> Bool {
        var keeping: [Workspace] = []
        var discarding: [Workspace] = []
        for workspace in workspaces {
            guard let decision = decide(workspace) else { return false }
            switch decision {
            case .keep: keeping.append(workspace)
            case .discard: discarding.append(workspace)
            case .proceed: break
            }
        }
        // A failed keep must not destroy work from a service that has already
        // confirmed discard. Any cancellation above leaves both sets untouched.
        return keeping.allSatisfy { apply(.keep, $0) } &&
            discarding.allSatisfy { apply(.discard, $0) }
    }

    static func decide(_ workspace: Workspace, quitting: Bool, closeLabel: String? = nil) -> DraftDecision? {
        workspace.workRecovery.flush()
        let summary = summarize(workspace)
        guard summary.needsConfirmation else { return .proceed }
        let content = message(for: summary, quitting: quitting)
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = if let alias = workspace.remoteServiceName {
            L("远程服务 · \(alias)") + "\n" +
                L("已提交的任务可能继续运行。请在原服务核对任务和文件。") + "\n" + content.detail
        } else { content.detail }
        let cancel = addCancel(to: alert)
        let hasFileDrafts = workspace.remoteEditors.recovery?.hasStorage == true &&
            (summary.editorDirtyDrafts > 0 || summary.editorSaving > 0)
        if quitting && (summary.workDrafts > 0 || hasFileDrafts) {
            let keepTitle = summary.workDrafts == 0 ? L("保留文件草稿并退出") : L("保留草稿和布局并退出")
            let discardTitle = summary.workDrafts == 0 ? L("放弃文件草稿并退出") : L("放弃草稿和布局并退出")
            let keep = alert.addButton(withTitle: keepTitle)
            keep.keyEquivalent = ""
            keep.setAccessibilityIdentifier(summary.workDrafts > 0 ? "work-quit-keep" : "editor-quit-keep")
            let discard = alert.addButton(withTitle: discardTitle)
            discard.keyEquivalent = ""
            discard.setAccessibilityIdentifier(summary.workDrafts > 0 ? "work-quit-discard" : "editor-quit-discard")
            switch run(alert, cancel: cancel) {
            case .alertSecondButtonReturn: return .keep
            case .alertThirdButtonReturn: return .discard
            default: return nil
            }
        }
        let defaultClose = summary.sessionTitles.isEmpty
            ? (quitting ? L("仍要退出") : L("仍要关闭"))
            : (quitting ? L("关闭并退出") : L("关闭窗口"))
        let close = alert.addButton(withTitle: closeLabel ?? defaultClose)
        close.keyEquivalent = ""
        close.setAccessibilityIdentifier("terminal-close-confirm")
        return run(alert, cancel: cancel) == .alertSecondButtonReturn ? .proceed : nil
    }

    private static func addCancel(to alert: NSAlert) -> NSButton {
        let cancel = alert.addButton(withTitle: L("取消"))
        cancel.keyEquivalent = "\u{1b}"
        cancel.setAccessibilityIdentifier("terminal-close-cancel")
        return cancel
    }

    static func isSafeCancelKey(_ keyCode: UInt16) -> Bool {
        // Escape, Return and keypad Enter have stable AppKit key codes.
        keyCode == 53 || keyCode == 36 || keyCode == 76
    }

    private static func run(_ alert: NSAlert, cancel: NSButton) -> NSApplication.ModalResponse {
        let window = alert.window
        window.setAccessibilityIdentifier("terminal-close-alert")
        window.defaultButtonCell = cancel.cell as? NSButtonCell
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard NSApp.modalWindow === window, (event.window ?? NSApp.keyWindow) === window,
                  isSafeCancelKey(event.keyCode) else { return event }
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return alert.runModal()
    }

    static func apply(_ decision: DraftDecision, to workspace: Workspace) -> Bool {
        if decision == .proceed { return true }
        let keep = decision == .keep
        guard !workspace.workRecovery.prepareExit(keep: keep) ||
              !workspace.remoteEditors.prepareFileDraftExit(keep: keep) else { return true }
        showRecoveryFailure()
        return false
    }

    private static func showRecoveryFailure() {
        let failure = NSAlert()
        failure.messageText = L("草稿恢复副本未更新。")
        failure.informativeText = L("应用仍在运行。请检查磁盘或复制草稿，再重试退出。")
        failure.addButton(withTitle: L("确定"))
        failure.runModal()
    }

    static func confirm(_ sessions: [TerminalSession], quitting: Bool, closeLabel: String? = nil) -> Bool {
        guard let first = sessions.first else { return true }
        let summary = CloseProtectionSummary(
            sessionTitles: sessions.map(\.title),
            sessionAddress: sessions.count == 1 ? first.address : nil,
            activeTransfers: sessions.filter { $0.files.transferring }.count,
            broadcastInFlight: false, executionInFlight: false, playbookDirty: false)
        let content = message(for: summary, quitting: quitting)
        let alert = NSAlert()
        alert.messageText = content.title
        alert.informativeText = content.detail
        let cancel = addCancel(to: alert)
        let close = alert.addButton(withTitle: closeLabel ?? (quitting ? L("关闭并退出") : L("关闭窗口")))
        close.keyEquivalent = ""
        close.setAccessibilityIdentifier("terminal-close-confirm")
        return run(alert, cancel: cancel) == .alertSecondButtonReturn
    }
}

struct WindowCloseHook: NSViewRepresentable {
    let lifecycle: AppLifecycle

    @MainActor static func handleCommandW(workspace: Workspace) -> Bool {
        if workspace.isCommandPaletteOpen {
            workspace.dismissCommandPalette?()
            return true
        }
        if workspace.remoteEditors.closeActiveFromShortcut() { return true }
        if workspace.tabs.displayed, let active = workspace.terminal {
            workspace.requestClosePane(active)
            return true
        }
        return false
    }

    func makeNSView(context: Context) -> CloseView { CloseView(lifecycle: lifecycle) }
    func updateNSView(_ nsView: CloseView, context: Context) {}

    @MainActor
    final class CloseView: NSView {
        private let hook: CloseDelegate
        private weak var attachedWindow: NSWindow?

        init(lifecycle: AppLifecycle) {
            hook = CloseDelegate(lifecycle: lifecycle)
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let old = attachedWindow, old.delegate === hook { old.delegate = hook.original }
            attachedWindow = window
            hook.original = window?.delegate
            window?.delegate = hook
            if let window { hook.lifecycle.registerMainWindow(window) }
        }
    }

    @MainActor
    private final class CloseDelegate: NSObject, NSWindowDelegate {
        // AppKit sets this delegate and forwards its optional methods on the main thread.
        nonisolated(unsafe) weak var original: (any NSWindowDelegate)?
        let lifecycle: AppLifecycle

        init(lifecycle: AppLifecycle) { self.lifecycle = lifecycle }

        func windowShouldClose(_ window: NSWindow) -> Bool {
            if HostEditorCloseHook.requestClose(in: window) { return false }
            if let event = NSApp.currentEvent, event.type == .keyDown,
               event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
               event.charactersIgnoringModifiers == "w",
               WindowCloseHook.handleCommandW(workspace: lifecycle.workspace.remoteWorkflow.active ?? lifecycle.workspace) {
                return false
            }
            if original?.windowShouldClose?(window) ?? true {
                lifecycle.closeMainWindow(window)
            }
            return false
        }

        override func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override func forwardingTarget(for selector: Selector!) -> Any? {
            if original?.responds(to: selector) == true { return original }
            return super.forwardingTarget(for: selector)
        }
    }
}

extension Workspace {
    func requestClosePane(_ session: TerminalSession) {
        guard let tab = tabs.containing(session) else { return }
        if tab.sessions.count == 1 {
            requestCloseTab(tab)
            return
        }
        if session.isClosed || TerminalClosePrompt.confirm([session], quitting: false, closeLabel: L("关闭分屏")) {
            removeTerminal(session)
        }
        terminal?.focus()
    }

    func requestCloseTab(_ tab: TerminalTab) {
        let live = tab.sessions.filter { !$0.isClosed }
        if TerminalClosePrompt.confirm(live, quitting: false, closeLabel: L("关闭标签页")) {
            removeTab(tab)
        }
        terminal?.focus()
    }
}
