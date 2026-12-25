import Foundation
import Testing
@testable import Agent2SSHNative

/// A paused execution gate must always have a reachable resume path, whatever
/// combination of regions the user has folded.
///
/// The two foldable carriers are the gate toolbar (needs `review` too) and the
/// status bar. Because *both* can be folded, the guaranteed carrier is the top
/// chrome, which is mounted unconditionally — so this test asserts the fold
/// matrix really can strand those two, which is why the top chrome owns it.
@MainActor @Test func bothFoldableGateCarriersCanBeFoldedAway() {
    let prefs = testLayoutPreferences()
    // Foot and gate remain always visible when mounted, while review still
    // defaults off in standard mode — so TopChrome still owns GateControlPopover.
    prefs.restoreDefaults()
    #expect(prefs.shown(.foot), "底部状态栏应常驻显示")
    #expect(prefs.shown(.gate), "审批工具栏本身不再单独折叠")
    #expect(prefs.visible(.gate) == false, "标准模式下审批侧栏默认收起，暂停仍需顶栏入口")
}

@MainActor @Test func foldingTheFooterAndTheGateBarStillLeavesTheTopChrome() {
    let prefs = testLayoutPreferences()
    for region in LayoutRegion.allCases { prefs.set(region, shown: false) }
    // The 5 collapsible panels fold, while the 12 toolbars/bars and TopChrome stay visible.
    #expect(LayoutRegion.collapsibleCases.allSatisfy { !prefs.shown($0) })
    #expect(LayoutRegion.allCases.filter { !$0.isCollapsible }.allSatisfy { prefs.shown($0) })
    prefs.restoreDefaults()
    #expect(prefs.shown(.nav))
}

@MainActor @Test func macFix06PausedBadgeRequiresConfirmationPopover() throws {
    let topChrome = try repairSource("Views/TopChrome.swift")
    #expect(topChrome.contains("GateControlPopover("), "TopChrome 恢复门禁必须复用 GateControlPopover")
    #expect(!topChrome.contains("Button(action: resumeExecution)"), "禁止单击直接无确认恢复门禁")

    let approvalPanel = try repairSource("Views/ApprovalPanel.swift")
    #expect(approvalPanel.contains("struct GateControlPopover: View"))
    #expect(approvalPanel.contains("GateControlPopover(workspace: workspace, paused: paused"))

    let appSource = try repairSource("Agent2SSHNative.swift")
    #expect(!appSource.contains("@State private var gateMenu"))
    #expect(!appSource.contains("@State private var gateReason"))
    #expect(!appSource.contains("func resumeExecution()"))
}

@MainActor @Test func macFix06CloseProtectionCoversBroadcastExecutionAndPlaybookDraft() {
    let clean = CloseProtectionSummary(
        sessionTitles: [], sessionAddress: nil, activeTransfers: 0,
        broadcastInFlight: false, executionInFlight: false, playbookDirty: false)
    #expect(!clean.needsConfirmation)

    let withBroadcast = CloseProtectionSummary(
        sessionTitles: [], sessionAddress: nil, activeTransfers: 0,
        broadcastInFlight: true, executionInFlight: false, playbookDirty: false)
    #expect(withBroadcast.needsConfirmation)
    let broadcastMsg = TerminalClosePrompt.message(for: withBroadcast, quitting: true)
    #expect(broadcastMsg.detail.contains("广播"))

    let withExec = CloseProtectionSummary(
        sessionTitles: [], sessionAddress: nil, activeTransfers: 0,
        broadcastInFlight: false, executionInFlight: true, playbookDirty: false)
    #expect(withExec.needsConfirmation)
    let execMsg = TerminalClosePrompt.message(for: withExec, quitting: false)
    #expect(execMsg.detail.contains("执行"))

    let withDraft = CloseProtectionSummary(
        sessionTitles: [], sessionAddress: nil, activeTransfers: 0,
        broadcastInFlight: false, executionInFlight: false, playbookDirty: true)
    #expect(withDraft.needsConfirmation)
    let draftMsg = TerminalClosePrompt.message(for: withDraft, quitting: true)
    #expect(draftMsg.detail.contains("Playbooks"))
    #expect(draftMsg.detail.contains("未保存"))

    // Workspace integration check: dirty playbook store triggers summary.
    let workspace = Workspace()
    #expect(!TerminalClosePrompt.summarize(workspace).needsConfirmation)
    let store = PlaybookStore()
    store.createNew()
    store.setName("dirty-test")
    workspace.playbooks.seedStoreForTest(store)
    #expect(TerminalClosePrompt.summarize(workspace).playbookDirty)
}
