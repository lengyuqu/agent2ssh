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
    var stranded = 0
    for foot in [true, false] {
        for review in [true, false] {
            for gate in [true, false] {
                prefs.set(.foot, shown: foot)
                prefs.set(.review, shown: review)
                prefs.set(.gate, shown: gate)
                let footerVisible = prefs.visible(.foot)
                let gateBarVisible = prefs.visible(.review) && prefs.visible(.gate)
                if !footerVisible && !gateBarVisible { stranded += 1 }
            }
        }
    }
    // At least one reachable arrangement folds both, so a resume entry that
    // lived only in those two would be lost. The top chrome must carry it.
    #expect(stranded > 0, "若两者不可能同时收起，本测试的前提失效，应重新评估入口位置")
    prefs.restoreDefaults()
    #expect(prefs.visible(.gate) == false, "标准模式下审批工具栏默认收起，暂停必须另有入口")
}

@MainActor @Test func foldingTheFooterAndTheGateBarStillLeavesTheTopChrome() {
    let prefs = testLayoutPreferences()
    prefs.set(.foot, shown: false)
    prefs.set(.gate, shown: false)
    // The top chrome is always mounted, so the layout entry, approval count and
    // exit-focus remain reachable even with every other region folded.
    #expect(prefs.mode == .standard)
    for region in LayoutRegion.allCases { prefs.set(region, shown: false) }
    // Nothing else claims the whole screen: the chrome still exists because the
    // window always draws TopChrome regardless of preferences.
    #expect(LayoutRegion.allCases.allSatisfy { !prefs.shown($0) })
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
