import AppKit
import Foundation
import GhosttyVt
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// PM02 命令片段。The rules that matter here are the ones a wrong
/// implementation would still pass a "does it save" test with: a snippet must
/// never submit itself, and it must never reach a pane the user is not using.

// MARK: - 插入语义：不自动回车

@MainActor @Test func pm02ATrailingNewlineIsDroppedSoTheSnippetNeverSubmits() {
    // The common shape: a line copied out of a shell, which ends with `\n`.
    let insertion = try? #require(SnippetInsertion.prepare("tail -n 20 app.log\n"))
    #expect(insertion?.text == "tail -n 20 app.log")
    #expect(insertion?.lineBreaks == 0)
    #expect(insertion?.needsPreview == false, "单行片段不需要预览确认")
}

@MainActor @Test func pm02EveryTrailingTerminatorIsRemovedNotJustOne() {
    // A snippet saved with a blank line at the end would otherwise still submit.
    for command in ["ls\r\n", "ls\n\n", "ls\r\r\n\n"] {
        let insertion = SnippetInsertion.prepare(command)
        #expect(insertion?.text == "ls", "「\(command.debugDescription)」仍带换行")
        #expect(insertion?.needsPreview == false)
    }
}

@MainActor @Test func pm02AnEmptyOrTerminatorOnlyCommandIsRefused() {
    // Nothing to insert: sending an empty paste would be a no-op at best and a
    // bare submit at worst.
    #expect(SnippetInsertion.prepare("") == nil)
    #expect(SnippetInsertion.prepare("\n") == nil)
    #expect(SnippetInsertion.prepare("\r\n\n") == nil)
    #expect(SnippetInsertion.prepare("   ")?.text == "   ", "只有空白仍是有内容的片段")
}

@MainActor @Test func pm02MultiLineCommandsKeepTheirBreaksAndDemandAPreview() {
    let command = "cd /srv/api\nsystemctl status api"
    let insertion = try? #require(SnippetInsertion.prepare(command))
    #expect(insertion?.text == command, "内部的换行是用户写的内容，不能丢")
    #expect(insertion?.lineBreaks == 1)
    #expect(insertion?.needsPreview == true, "多行片段必须先预览")
    #expect(insertion?.isSingleLine == false)
}

@MainActor @Test func pm02TheInsertedTextNeverCarriesASubmitSequence() {
    // The one assertion that matters most: whatever the stored shape, the text
    // handed to the terminal does not end in CR or LF.
    for command in ["ls\n", "ls\n\n", "cd /tmp\nls\n", "echo 中文\n", "echo 'a b'\r\n"] {
        let insertion = try? #require(SnippetInsertion.prepare(command))
        let text = try? #require(insertion?.text)
        #expect(text?.unicodeScalars.last.map { !CharacterSet.newlines.contains($0) } == true,
                "「\(command.debugDescription)」插入后仍以换行结尾")
    }
}

// MARK: - 中文、空格与引号

@MainActor @Test func pm02ChineseSpacesAndQuotesSurviveVerbatim() {
    // Nothing is escaped or re-quoted on the way in: the snippet is text the
    // user wrote for a shell, so quoting is already theirs.
    for command in ["echo '你好 世界'",
                    "grep -n \"a b\" \"/var/log/my app.log\"",
                    "printf '%s\\n' '单引号' \"双引号\"",
                    "echo 中文 > /tmp/中文 文件.txt"] {
        let insertion = try? #require(SnippetInsertion.prepare(command))
        #expect(insertion?.text == command, "片段文本被改写：\(command)")
        #expect(insertion?.needsPreview == false)
    }
}

@MainActor @Test func pm02AMenuRowRendersMultiLineCommandsOnOneLine() {
    let summary = SnippetInsertion.summary("cd /srv\nsystemctl status api\n", limit: 60)
    #expect(!summary.contains("\n"), "菜单行不能含真实换行")
    #expect(summary.contains("⏎"), "换行应以可见符号表示")
    #expect(summary.contains("systemctl"))
    // Truncation is marked, so a cut command is not mistaken for the whole one.
    let long = SnippetInsertion.summary(String(repeating: "a", count: 200), limit: 10)
    #expect(long.count == 11 && long.hasSuffix("…"))
}

// MARK: - 目标窗格

@MainActor @Test func pm02OnlyTheActiveConnectedFocusedPaneAcceptsAnInsertion() {
    // The happy path.
    #expect(SnippetTarget.check(hasTerminal: true, displayed: true, connected: true, focused: true) == nil)
    // Each guard has its own reason, so the notice can say what to do.
    #expect(SnippetTarget.check(hasTerminal: false, displayed: true, connected: true, focused: true) == .noTerminal)
    #expect(SnippetTarget.check(hasTerminal: true, displayed: false, connected: true, focused: true) == .pageHidden)
    #expect(SnippetTarget.check(hasTerminal: true, displayed: true, connected: false, focused: true) == .notConnected)
    #expect(SnippetTarget.check(hasTerminal: true, displayed: true, connected: true, focused: false) == .notFocused)
    // Every reason is a sentence the user can act on, not a code.
    for rejection in [SnippetTarget.Rejection.noTerminal, .pageHidden, .notConnected, .notFocused] {
        #expect(rejection.message.count > 6)
        #expect(!rejection.message.contains("nil"))
    }
}

/// The delivery check must not refuse a legitimate insert just because another
/// window was briefly key — a Settings sheet closing does exactly that.
@MainActor @Test func pm02DeliveryUsesTheFirstResponderNotATransientKeyWindow() {
    // Terminal owns the responder chain and the app is frontmost: allowed,
    // even if a settings window was key a moment ago.
    #expect(SnippetTarget.checkDelivery(hasTerminal: true, displayed: true, connected: true,
                                        holdsFirstResponder: true, appActive: true) == nil)
    // App in the background: refuse, because keystrokes would go elsewhere.
    #expect(SnippetTarget.checkDelivery(hasTerminal: true, displayed: true, connected: true,
                                        holdsFirstResponder: true, appActive: false) == .notFocused)
    // Another view owns the responder: refuse.
    #expect(SnippetTarget.checkDelivery(hasTerminal: true, displayed: true, connected: true,
                                        holdsFirstResponder: false, appActive: true) == .notFocused)
    // The other guards still apply first.
    #expect(SnippetTarget.checkDelivery(hasTerminal: true, displayed: false, connected: true,
                                        holdsFirstResponder: true, appActive: true) == .pageHidden)
    #expect(SnippetTarget.checkDelivery(hasTerminal: true, displayed: true, connected: false,
                                        holdsFirstResponder: true, appActive: true) == .notConnected)
}

/// A disconnected-but-not-yet-closed pane must not accept text: the bytes would
/// go nowhere. This is the expression the menu used to get wrong.
@MainActor @Test func pm02AnOpeningOrClosedPaneIsNotAValidTarget() throws {
    let menu = try repairSource("Views/SnippetMenu.swift")
    #expect(menu.contains("!$0.isClosed && !$0.isOpening"),
            "菜单的连接判定必须排除正在打开与已关闭的窗格")
    #expect(!menu.contains("canUseFiles == true ||"), "旧的恒真判定应已移除")
}

/// A terminal that refuses the text must be reported as a refusal, not as a
/// successful insertion. Ghostty declines a multi-line paste when the remote has
/// not enabled bracketed paste, and claiming "已插入" for text that never left
/// the client is the exact failure this guard exists for.
@MainActor @Test func pm02ATerminalRefusalIsReportedNotSwallowed() {
    // The real refusal, through a real VT: bracketed paste off, multi-line text.
    let vt = GhosttyTerminalModel(cols: 40, rows: 6)
    vt.feed("\u{1b}[?2004l")
    let (_, refused) = vt.paste(Data("echo a\necho b".utf8))
    #expect(!refused, "括号粘贴关闭时多行粘贴必须被拒绝")
    #expect(vt.takeWrites().isEmpty, "被拒绝时不能写出任何数据块")

    // And the accepted case, so the two are distinguishable by the same probe.
    vt.feed("\u{1b}[?2004h")
    let (okResult, okPasted) = vt.paste(Data("echo a\necho b".utf8))
    #expect(okResult == GHOSTTY_SUCCESS)
    #expect(okPasted)
    #expect(vt.takeWrites().count == 1, "括号粘贴开启时恰好写出一个数据块")
}

/// The outcome type has to be able to say all of these apart, because each one
/// needs a different thing from the user.
@MainActor @Test func pm02r1EveryInsertionResultIsDistinctAndActionable() {
    let outcomes: [SnippetInsertionOutcome] = [
        .inserted, .cancelled, .noTerminal, .pageHidden, .notConnected,
        .targetChanged, .targetClosed, .notFocused, .inputComposing,
        .refusedByTerminal, .queueRejected, .emptySnippet
    ]
    // Only one of them is success, and only success claims anything happened.
    #expect(outcomes.filter(\.isSuccess) == [.inserted])
    #expect(outcomes.filter(\.sentNothing).count == outcomes.count - 1)
    // Every message is a sentence, and none of them claims a remote execution.
    for outcome in outcomes {
        #expect(outcome.message.count > 6, "\(outcome) 缺少可读消息")
        #expect(!outcome.message.contains("执行成功"), "\(outcome) 不能把本地发送说成远端执行成功")
    }
    // The refusal message has to point at the cause and keep the content.
    #expect(SnippetInsertionOutcome.refusedByTerminal.message.contains("bracketed paste"))
    #expect(SnippetInsertionOutcome.refusedByTerminal.message.contains("保留"))
    // A changed target and a closed one are different problems.
    #expect(SnippetInsertionOutcome.targetChanged.message
            != SnippetInsertionOutcome.targetClosed.message)
    // Cancelling says zero bytes went out.
    #expect(SnippetInsertionOutcome.cancelled.message.contains("没有发送"))
}

/// Both menus must reach the same pipeline. The old bug was that the toolbar
/// checked `needsPreview` and the menu bar did not, so this pins the *entry
/// point* rather than a call order.
@MainActor @Test func pm02r1BothMenusGoThroughTheOneInsertionEntryPoint() throws {
    let menu = try repairSource("Views/SnippetMenu.swift")
    #expect(menu.contains("from: .toolbar"), "工具栏入口必须声明自己的入口点")
    // The menu itself no longer decides about previews or owns a dialog.
    #expect(!menu.contains("needsPreview"), "预览判断不应留在菜单里")
    #expect(!menu.contains("confirmationDialog"), "确认框应只有一处，避免两个入口漂移")

    let window = try repairSource("Agent2SSHNative.swift")
    #expect(window.contains("from: .systemMenu"), "系统菜单入口必须走同一函数")
    #expect(window.contains("workspace.pendingSnippet"), "确认框由窗口统一承载")
    #expect(window.contains("workspace.confirmSnippet("))
    #expect(window.contains("workspace.cancelSnippet()"))

    // One place builds the plan and one place sends it.
    let workspace = try repairSource("Workspace.swift")
    #expect(workspace.contains("func insertSnippet(_ snippet: Snippet, from entryPoint: SnippetEntryPoint"))
    #expect(workspace.contains("if plan.needsPreview {"))
    #expect(workspace.contains("func deliverSnippet("))
    // The old per-entry signature is gone, so no caller can bypass the entry point.
    #expect(!workspace.contains("func insertSnippet(_ snippet: Snippet, pageDisplayed: Bool) -> Bool"),
            "旧的布尔返回入口应已移除")
}

/// The preview has to show the whole text with the breaks visible, and it must
/// not be offered for single-line snippets.
@MainActor @Test func pm02r1ThePreviewShowsEveryLineAndIsOnlyAskedForMultiLineText() {
    let multi = Snippet(name: "部署", command: "cd /srv\nmake deploy\necho done", description: nil)
    let plan = SnippetPlan(snippet: multi,
                           insertion: SnippetInsertion.prepare(multi.command)!,
                           entryPoint: .systemMenu, target: UUID(), host: "poc", composing: false)
    #expect(plan.needsPreview)
    #expect(plan.insertion.lineBreaks == 2)
    // Every line is present, and the breaks are visible as ⏎.
    for line in ["cd /srv", "make deploy", "echo done"] {
        #expect(plan.previewText.contains(line), "预览缺少 \(line)")
    }
    #expect(plan.previewText.contains("⏎"))
    #expect(plan.previewText.contains("不会自动回车"))
    #expect(plan.previewText.contains("2 处换行"))

    let single = Snippet(name: "ls", command: "ls -la", description: nil)
    let singlePlan = SnippetPlan(snippet: single,
                                 insertion: SnippetInsertion.prepare(single.command)!,
                                 entryPoint: .toolbar, target: nil, host: nil, composing: false)
    #expect(!singlePlan.needsPreview, "单行片段不应要求确认")
    #expect(singlePlan.blocked == nil)
}

/// An input method holding uncommitted text is a refusal, not a preview: there
/// is no coherent text to show yet, and committing would put the snippet into
/// the preedit instead of the shell.
@MainActor @Test func pm02r1ComposingInputBlocksTheInsertionOutright() {
    let snippet = Snippet(name: "ls", command: "ls", description: nil)
    let composing = SnippetPlan(snippet: snippet,
                                insertion: SnippetInsertion.prepare(snippet.command)!,
                                entryPoint: .toolbar, target: UUID(), host: "poc",
                                composing: true)
    #expect(composing.blocked == .inputComposing)
    #expect(composing.blocked?.message.contains("输入法") == true)
    // It is not a preview condition: the user must resolve the composition first.
    #expect(!composing.needsPreview)
}

/// The session's delivery path must be able to report the terminal's refusal and
/// a full input queue, so `inserted` is never claimed for bytes that were
/// dropped locally.
@MainActor @Test func pm02r1DeliveryReportsRefusalAndQueuePressure() throws {
    let session = try repairSource("TerminalSession.swift")
    let insert = try #require(session.range(of: "func insertSnippet("))
    let body = session[insert.lowerBound...].prefix(1_600)
    #expect(body.contains("-> SnippetInsertionOutcome"), "送达必须返回真实结果")
    #expect(body.contains("case .accepted: return .inserted"))
    #expect(body.contains("case .refused: return .refusedByTerminal"))
    #expect(body.contains("return .queueRejected"), "输入队列放不下时不能报告已插入")
    #expect(body.contains("view.isComposing"), "组合输入期间必须拒绝")
    // It goes through the paste path that reports a result, never raw bytes.
    #expect(body.contains("view.deliver("))

    let view = try repairSource("TerminalInputView.swift")
    #expect(view.contains("enum PasteResult"))
    #expect(view.contains("case accepted(chunks: Int)"), "返回值要能说明写了几块")
    // The clipboard path keeps its own refusal surface.
    #expect(view.contains("if deliver(text) == .refused { pasteRefused() }"))
}

/// A preview that stays open while the user switches panes must not deliver
/// into whatever became active.
@MainActor @Test func pm02r1ASwitchedOrClosedTargetIsRefusedAtDelivery() throws {
    let workspace = try repairSource("Workspace.swift")
    let deliver = try #require(workspace.range(of: "func deliverSnippet("))
    let body = workspace[deliver.lowerBound...].prefix(1_600)
    // The pane identity captured by the plan is what is compared, not the host
    // name — two panes can share a host.
    #expect(body.contains("if let target = plan.target, target != session.id"))
    #expect(body.contains(".targetChanged"))
    #expect(body.contains(".targetClosed"))
    #expect(body.contains("original?.isClosed == true"))
    // And the plan captures that identity before the confirmation.
    let plan = try #require(workspace.range(of: "func planSnippet("))
    #expect(workspace[plan.lowerBound...].prefix(900).contains("target: session?.id"))
}

@MainActor @Test func pm02TheInsertionTargetIsRecheckedAtDeliveryTime() throws {
    // A menu built while the pane was focused must not type into it after the
    // user moved to another pane: the check lives next to the delivery, not in
    // the menu's `disabled` state.
    let source = try repairSource("TerminalSession.swift")
    let insert = try #require(source.range(of: "func insertSnippet("))
    let body = source[insert.lowerBound...].prefix(1_400)
    #expect(body.contains("SnippetTarget.checkDelivery("))
    #expect(body.contains("view.holdsFirstResponder"))
    #expect(body.contains("NSApp.isActive"))
    #expect(body.contains("phase == .attached"))
    // And the text goes through the paste path, not raw keystrokes.
    #expect(body.contains("view.deliver("), "文本必须走能返回结果的送达路径")
}

// MARK: - 名称替换与校验

@MainActor @Test func pm02ValidationMirrorsTheDaemonRules() {
    #expect(SnippetRequest(name: "ok", command: "ls", description: nil).validate() == nil)
    // Name: trimmed non-empty, ≤128 chars, no control characters.
    #expect(SnippetRequest(name: "   ", command: "ls", description: nil).validate() != nil)
    #expect(SnippetRequest(name: String(repeating: "名", count: 129), command: "ls",
                           description: nil).validate() != nil)
    #expect(SnippetRequest(name: "a\tb", command: "ls", description: nil).validate() != nil)
    // Command: non-blank, ≤64 KiB.
    #expect(SnippetRequest(name: "a", command: "  \n ", description: nil).validate() != nil)
    #expect(SnippetRequest(name: "a", command: String(repeating: "x", count: 65_537),
                           description: nil).validate() != nil)
    // Description: ≤4096 characters.
    #expect(SnippetRequest(name: "a", command: "ls",
                           description: String(repeating: "d", count: 4_097)).validate() != nil)
    // A 128-character Chinese name is legal: the daemon counts characters.
    #expect(SnippetRequest(name: String(repeating: "名", count: 128), command: "ls",
                           description: nil).validate() == nil)
}

@MainActor @Test func pm02ARepeatedNameIsDetectedAsAReplacement() {
    let store = SnippetStore()
    store.seed([Snippet(name: "日志", command: "tail -n 20 app.log", description: nil)])
    #expect(store.existing(named: "日志")?.command == "tail -n 20 app.log")
    #expect(store.existing(named: "  日志  ")?.name == "日志", "名称按 daemon 的规则去空白后比较")
    #expect(store.existing(named: "别的") == nil)
}

@MainActor @Test func pm02SearchMatchesNameCommandAndDescriptionByEveryWord() {
    let store = SnippetStore()
    store.seed([
        Snippet(name: "日志", command: "tail -n 20 /var/log/app.log", description: "看最近的错误"),
        Snippet(name: "重启", command: "systemctl restart api", description: "生产重启"),
        Snippet(name: "磁盘", command: "df -h", description: nil)
    ])
    store.query = "日志"
    #expect(store.matches.map(\.name) == ["日志"])
    store.query = "systemctl"
    #expect(store.matches.map(\.name) == ["重启"], "应按命令匹配")
    store.query = "生产"
    #expect(store.matches.map(\.name) == ["重启"], "应按说明匹配")
    store.query = "log app"
    #expect(store.matches.map(\.name) == ["日志"], "多个词应同时命中")
    store.query = "  "
    #expect(store.matches.count == 3, "空白查询等于不过滤")
    store.query = "没有这个"
    #expect(store.matches.isEmpty)
}

// MARK: - 入口与布局约束

@MainActor @Test func pm02TheEntryPointsAreTheSettingsTabAndTheTerminalMenu() throws {
    // Settings page.
    let window = try repairSource("Agent2SSHNative.swift")
    #expect(window.contains("SnippetsSettingsView(workspace: workspace)"))
    #expect(SettingsGroup.allCases.flatMap(\.sections).filter { $0 == .snippets }.count == 1)
    #expect(SettingsView.isSectionAvailable(.snippets, for: Workspace()))
    #expect(SettingsView.meta(for: .snippets, language: .zhHans).title == "命令片段")
    #expect(SettingsView.meta(for: .snippets, language: .en).title == "Command Snippets")
    // Terminal toolbar menu, inside the existing tools row.
    let page = try repairSource("Views/TerminalPage.swift")
    #expect(page.contains("SnippetMenu(workspace: workspace"))
    let tools = try #require(page.range(of: "private var tools: some View"))
    let body = page[tools.lowerBound...].prefix(900)
    #expect(body.contains("SnippetMenu("), "片段菜单应挂在现有终端工具栏里")
    // No new top-level navigation and no new always-on strip.
    #expect(!window.contains("ConsolePage.snippets"))
    #expect(!window.contains("case snippets"))
}

@MainActor @Test func pm02TheMenuOnlyInsertsAndManagementLivesInSettings() throws {
    let menu = try repairSource("Views/SnippetMenu.swift")
    // The menu inserts and links to settings; it does not duplicate CRUD.
    #expect(menu.contains("workspace.insertSnippet("))
    #expect(menu.contains("管理片段…"))
    #expect(!menu.contains("store.save("), "终端菜单不应重复创建/编辑逻辑")
    #expect(!menu.contains("store.delete("))
    // A multi-line snippet is confirmed, never inserted straight from the menu.
    // PM02-R1: the confirmation moved to `MainWindow` so both menus share it,
    // so this asserts that the menu hands off rather than owning a dialog.
    #expect(menu.contains("from: .toolbar"))
    #expect(!menu.contains("insertion.needsPreview"),
            "预览判断不应留在菜单里——两个入口必须共用同一处")
    let window = try repairSource("Agent2SSHNative.swift")
    #expect(window.contains("confirmationDialog"))
    #expect(window.contains("workspace.pendingSnippet"))
}

@MainActor @Test func pm02TheSettingsPageOwnsTheFullCRUD() throws {
    let view = try repairSource("Views/SnippetsSettingsView.swift")
    for id in ["snippet-new", "snippet-edit-", "snippet-delete-", "snippet-search",
               "snippet-refresh", "snippet-empty", "snippet-collision",
               "snippet-save", "snippet-replace"] {
        #expect(view.contains(id), "设置页缺少 \(id)")
    }
    // Deleting asks first.
    #expect(view.contains("confirmationDialog"))
    // Replacing a same-named snippet asks too, and is a distinct action.
    #expect(view.contains("confirmingReplace"))
}

@MainActor @Test func pm02TheStoreIsBoundToTheDaemonInstance() throws {
    let source = try repairSource("Workspace.swift")
    #expect(source.contains("let snippets = SnippetStore()"))
    #expect(source.contains("snippets.bind(daemon, revision: revision)"))
    #expect(source.contains("snippets.reset()"))
    // A lost write reply is re-read rather than reported as a plain failure.
    let store = try repairSource("SnippetStore.swift")
    #expect(store.contains("kind == .resultUnknown"))
    #expect(store.contains("uncertain = true"))
}
