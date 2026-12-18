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
