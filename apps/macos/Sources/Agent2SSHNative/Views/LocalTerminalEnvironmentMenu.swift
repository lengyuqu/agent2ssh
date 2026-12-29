import SwiftUI

/// AppKit can keep a menu alive while the service or the active pane changes.
struct LocalTerminalMenuScope: Equatable {
    let instance: UUID
    let revision: UUID?
    let service: String?
    let tab: UUID?
    let pane: UUID?

    @MainActor init(_ workspace: Workspace) {
        instance = workspace.instanceToken
        revision = workspace.hostRevision
        service = workspace.daemonHealth?.instanceId
        tab = workspace.tabs.currentTab?.id
        pane = workspace.terminal?.id
    }

    @MainActor func matches(_ workspace: Workspace) -> Bool {
        workspace.remoteServiceName == nil && workspace.isPresentedService && self == Self(workspace)
    }

    @MainActor func afterTracking(in workspace: Workspace, perform: @escaping @MainActor () -> Void) {
        let window = NSApp.keyWindow
        ModuleNavigationInput.afterMenuTracking {
            guard ConsoleMenuWindowFocus.ownsCommands(window: window, keyWindow: NSApp.keyWindow),
                  ModuleNavigationInput.allowsNavigation(), !workspace.isCommandPaletteOpen else { return }
            guard matches(workspace) else {
                workspace.noteError(L("本机终端目标已变化，请重新选择。"))
                return
            }
            perform()
        }
    }
}

struct LocalTerminalPicker {
    struct Row: Identifiable, Equatable {
        let id: String
        let environment: LocalEnvironment?
        let reason: String?

        var environmentID: String { environment?.id ?? "local" }
        var title: String {
            guard let environment else { return L("打开本机终端") }
            return [environment.id, environment.base.isEmpty ? nil : environment.base, environment.sourceTitle]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    let rows: [Row]
    let notice: String?
    let canRefresh: Bool

    @MainActor init(_ workspace: Workspace) {
        self.init(catalog: workspace.localEnvironments, loaded: workspace.localEnvironmentsLoaded,
                  unavailable: workspace.localTerminalUnavailable,
                  supportsNamed: workspace.hostCapabilities.isSuperset(of: [
                    "terminal.local.environments", "local-environments.list"
                  ]))
    }

    init(catalog: LocalEnvironmentCatalog, loaded: Bool, unavailable: String?, supportsNamed: Bool) {
        // L1 does not need a catalog row, even after a failed refresh.
        let first = Row(id: "local", environment: nil, reason: unavailable)
        canRefresh = unavailable == nil && supportsNamed
        guard canRefresh else {
            rows = [first]
            notice = unavailable ?? L("当前服务仅支持默认本机终端。")
            return
        }
        guard loaded, catalog.failure == nil else {
            rows = [first]
            notice = catalog.failure ?? L("本机环境尚未加载，请刷新。")
            return
        }
        var seen = Set<String>()
        var choices = [first]
        var diagnostics: [Row] = []
        // Preserve daemon order: built-ins, custom entries, then rejected definitions.
        // A rejected duplicate can share its ID with a valid entry kept by the daemon.
        for (index, row) in catalog.rows.enumerated() where !row.isDefault {
            guard row.isDiagnostic || LocalEnvironment.isTerminalID(row.id) else { continue }
            let unique = seen.insert(row.id).inserted
            if unique, row.terminalSelectable {
                choices.append(Row(id: row.id, environment: row, reason: nil))
            } else {
                diagnostics.append(Row(id: unique ? row.id : "diagnostic-\(index):\(row.id)",
                                       environment: row, reason: row.terminalDisabledReason ?? L("不可用")))
            }
        }
        rows = choices + diagnostics
        notice = rows.count == 1 ? L("默认本机（local）") : nil
    }

    func permits(_ row: Row) -> Bool { row.reason == nil && rows.contains(row) }
}

struct LocalTerminalChoice: Equatable {
    let scope: LocalTerminalMenuScope
    let row: LocalTerminalPicker.Row
    var split: TerminalSplitDirection?

    @MainActor func open(in workspace: Workspace) {
        guard scope.matches(workspace), LocalTerminalPicker(workspace).permits(row),
              split.map({ workspace.tabs.displayed && workspace.tabs.canSplit($0) }) ?? true else {
            workspace.noteError(L("本机终端目标已变化，请重新选择。"))
            return
        }
        workspace.openLocalTerminal(environmentID: row.environmentID, split: split)
    }
}

struct LocalTerminalEnvironmentMenu: View {
    let workspace: Workspace
    let source: String
    var split: TerminalSplitDirection?
    var iconOnly = false

    var body: some View {
        let scope = LocalTerminalMenuScope(workspace)
        let picker = LocalTerminalPicker(workspace)
        let title = [split?.title, L("本机终端环境")].compactMap { $0 }.joined(separator: " · ")
        Menu {
            ForEach(picker.rows) { row in
                Button {
                    let choice = LocalTerminalChoice(scope: scope, row: row, split: split)
                    scope.afterTracking(in: workspace) { choice.open(in: workspace) }
                } label: {
                    Text(verbatim: [row.title, row.reason].compactMap { $0 }.joined(separator: " — "))
                }
                .disabled(row.reason != nil)
                .accessibilityIdentifier("\(source)-local-environment:\(row.id)")
            }
            if let notice = picker.notice { Text(verbatim: notice) }
            if picker.canRefresh {
                Divider()
                Button(L("刷新本机环境"), systemImage: "arrow.clockwise") {
                    Task {
                        guard scope.matches(workspace), LocalTerminalPicker(workspace).canRefresh else { return }
                        await workspace.refreshLocalEnvironments()
                    }
                }
                .accessibilityIdentifier("\(source)-refresh-local-environments")
            }
        } label: {
            if iconOnly { Image(systemName: "chevron.down").accessibilityLabel(title) }
            else { Label(title, systemImage: split?.icon ?? "terminal") }
        }
        .disabled(split.map { !workspace.tabs.displayed || !workspace.tabs.canSplit($0) } ?? false)
        .help(title)
        .accessibilityIdentifier("\(source)-local-environments")
    }
}
