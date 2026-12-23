import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
private func preferences(_ storage: MemoryLayoutStorage = MemoryLayoutStorage()) -> LayoutPreferences {
    LayoutPreferences(storage: storage)
}

@MainActor
@Test func threeModesHaveTheirDocumentedDefaultMatrix() {
    for (mode, expected) in [
        (LayoutMode.standard, Set(LayoutRegion.allCases).subtracting([.review])),
        (LayoutMode.compact, Set(LayoutRegion.allCases).subtracting([.review, .filebar, .hosts, .activity, .audit, .creds, .gate])),
        (LayoutMode.focus, Set<LayoutRegion>())
    ] {
        let profile = LayoutProfile.defaults(for: mode)
        let open = Set(LayoutRegion.allCases.filter { profile.shown($0) })
        #expect(open == expected, "\(mode.title) 默认矩阵不符")
    }
    #expect(LayoutProfile.defaults(for: .standard).width == 246)
    #expect(LayoutProfile.defaults(for: .compact).width == 210)
    #expect(LayoutProfile.defaults(for: .standard).height == 0.43)
    #expect(LayoutProfile.defaults(for: .compact).height == 0.36)
}

@MainActor @Test func modeRoundTripReturnsToTheModeFocusWasEnteredFrom() {
    let prefs = preferences()
    #expect(prefs.mode == .standard)
    prefs.select(.compact)
    prefs.select(.focus)
    #expect(prefs.back == .compact)
    prefs.leaveFocus()
    #expect(prefs.mode == .compact)
    // A second standard → focus round trip must not keep the first source.
    prefs.select(.standard)
    prefs.select(.focus)
    #expect(prefs.back == .standard)
    prefs.leaveFocus()
    #expect(prefs.mode == .standard)
    // Leaving focus twice is a no-op rather than a jump.
    prefs.leaveFocus()
    #expect(prefs.mode == .standard)
}

@MainActor @Test func eachModeRemembersItsOwnSwitchesIndependently() {
    let prefs = preferences()
    prefs.set(.local, shown: false)
    prefs.setWidth(300)
    prefs.select(.compact)
    #expect(prefs.shown(.local))
    #expect(prefs.profile.width == 210)
    prefs.set(.tabs, shown: false)
    prefs.select(.focus)
    #expect(!prefs.shown(.local))
    prefs.select(.standard)
    #expect(!prefs.shown(.local), "标准模式的定制被紧凑模式改写")
    #expect(prefs.shown(.tabs), "紧凑模式的定制被标准模式改写")
    #expect(prefs.profile.width == 300)
}

@MainActor @Test func collapsingAParentKeepsTheChildPreference() {
    let prefs = preferences()
    prefs.set(.remote, shown: false)
    prefs.set(.files, shown: false)
    #expect(!prefs.visible(.remote))
    #expect(prefs.shown(.remote) == false)
    // Reopening the parent must not resurrect or clear the child's own value.
    prefs.set(.files, shown: true)
    #expect(!prefs.visible(.remote))
    prefs.set(.remote, shown: true)
    #expect(prefs.visible(.remote))
    // And a child left "on" while its parent is folded reports why.
    prefs.set(.files, shown: false)
    #expect(prefs.blockedByParent(.remote) == .files)
    prefs.set(.files, shown: true)
    #expect(prefs.blockedByParent(.remote) == nil)
}

@MainActor @Test func restoringDefaultsTouchesOnlyTheCurrentMode() {
    let prefs = preferences()
    prefs.set(.local, shown: false)
    prefs.setWidth(310)
    prefs.setFoldedGroups(["prod"])
    prefs.select(.compact)
    prefs.set(.tabs, shown: false)
    prefs.restoreDefaults()
    #expect(prefs.shown(.tabs))
    #expect(prefs.profile.width == 210)
    prefs.select(.standard)
    #expect(!prefs.shown(.local), "复位紧凑模式时改动了标准模式")
    #expect(prefs.profile.width == 310)
    #expect(prefs.profile.foldedGroups == ["prod"])
}

@MainActor @Test func sizesAreClampedAndSurviveARelaunch() {
    let storage = MemoryLayoutStorage()
    let prefs = preferences(storage)
    prefs.setWidth(9_000)
    #expect(prefs.profile.width == 320)
    prefs.setWidth(10)
    #expect(prefs.profile.width == 200)
    prefs.setHeight(0.9)
    #expect(prefs.profile.height == 0.60)
    prefs.setHeight(0.01)
    #expect(prefs.profile.height == 0.26)
    prefs.setHeight(0.51)
    prefs.select(.compact)
    prefs.select(.focus)
    prefs.set(.side, shown: true)

    let reopened = preferences(storage)
    #expect(reopened.mode == .focus)
    #expect(reopened.back == .compact)
    #expect(reopened.shown(.side))
    reopened.select(.standard)
    #expect(reopened.profile.height == 0.51)
    #expect(reopened.state == .saved)
}

@MainActor @Test func corruptAndPartialDocumentsFallBackWithoutLosingTheRest() throws {
    // Unreadable: back to a clean standard document.
    let broken = MemoryLayoutStorage(data: Data("not json".utf8))
    let brokenPrefs = preferences(broken)
    #expect(brokenPrefs.mode == .standard)
    #expect(brokenPrefs.state == .recovered, "解码失败必须标记为 .recovered")

    // Missing fields and unknown region ids are filled in or ignored.
    let partial = #"{"version":1,"mode":"compact","back":"standard","profiles":{"compact":{"shown":{"tabs":false,"nope":true},"width":9999,"height":0.1}}}"#
    let prefs = preferences(MemoryLayoutStorage(data: Data(partial.utf8)))
    #expect(prefs.mode == .compact)
    #expect(prefs.state == .saved)
    #expect(prefs.shown(.tabs) == false)
    #expect(prefs.shown(.files), "缺字段应按当前模式补默认")
    #expect(prefs.profile.width == 320, "越界尺寸应夹紧")
    #expect(prefs.profile.height == 0.26)
    prefs.select(.standard)
    #expect(prefs.shown(.files), "缺失的模式应补完整默认值")
    #expect(prefs.shown(.review) == false)

    // A newer document version is not guessed at.
    let future = #"{"version":99,"mode":"focus","back":"compact","profiles":{}}"#
    let futurePrefs = preferences(MemoryLayoutStorage(data: Data(future.utf8)))
    #expect(futurePrefs.mode == .standard)
    #expect(futurePrefs.state == .recovered, "版本超限必须标记为 .recovered")
}

@MainActor @Test func aReadOnlyStoreKeepsTheSessionAndSaysSo() {
    let storage = MemoryLayoutStorage()
    storage.readOnly = true
    let prefs = preferences(storage)
    prefs.set(.local, shown: false)
    #expect(prefs.shown(.local) == false, "写入失败时内存布局仍应生效")
    #expect(prefs.state == .sessionOnly)
    storage.readOnly = false
    prefs.set(.local, shown: true)
    #expect(prefs.state == .saved)
}

@MainActor @Test func theDocumentCarriesLayoutOnly() throws {
    let storage = MemoryLayoutStorage()
    let prefs = preferences(storage)
    prefs.setWidth(288)
    prefs.setFoldedGroups(["prod"])
    let data = try #require(storage.data)
    let text = String(decoding: data, as: UTF8.self)
    for region in LayoutRegion.allCases {
        #expect(text.contains("\"\(region.rawValue)\""), "缺少 \(region.rawValue)")
    }
    for mode in LayoutMode.allCases {
        #expect(text.contains("\"\(mode.rawValue)\""), "缺少模式 \(mode.rawValue)")
    }
    // The document is exactly this shape — a new key here means business state
    // started leaking into the layout file.
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(object.keys) == ["version", "mode", "back", "profiles"])
    let profiles = try #require(object["profiles"] as? [String: Any])
    #expect(Set(profiles.keys) == Set(LayoutMode.allCases.map(\.rawValue)))
    for profile in profiles.values {
        let fields = try #require(profile as? [String: Any])
        #expect(Set(fields.keys) == ["shown", "width", "height", "foldedGroups", "edgePreview"])
        let shown = try #require(fields["shown"] as? [String: Any])
        #expect(Set(shown.keys) == Set(LayoutRegion.allCases.map(\.rawValue)))
    }
    // Nothing that belongs to a host, a session or a credential may appear.
    for forbidden in ["password", "token", "secret", "passphrase", "@", "/Users/", "ssh-", "PRIVATE KEY"] {
        #expect(!text.contains(forbidden), "布局偏好写入了业务内容：\(forbidden)")
    }
}

@MainActor @Test func paneHeaderOverridesLastForTheModeLifetimeAndClearOnGlobalChange() {
    let prefs = preferences()
    let pane = UUID()
    prefs.setPaneHeader(pane, shown: false)
    #expect(prefs.headerShown(for: pane) == false)
    #expect(prefs.headerShown(for: UUID()), "单格例外不应影响其他格")
    // Switching modes and coming back keeps it.
    prefs.select(.compact)
    prefs.select(.standard)
    #expect(prefs.headerShown(for: pane) == false)
    // Changing the global default clears it.
    prefs.set(.headers, shown: false)
    #expect(prefs.headerShown(for: pane) == false)
    prefs.setPaneHeader(pane, shown: true)
    #expect(prefs.headerShown(for: pane))
    prefs.set(.headers, shown: true)
    #expect(prefs.headerShown(for: pane))
    prefs.setPaneHeader(pane, shown: false)
    prefs.forgetPane(pane)
    #expect(prefs.headerShown(for: pane))
}

@MainActor @Test func everyRegionRoundTripsThroughItsOwnSwitch() {
    let prefs = preferences()
    for region in LayoutRegion.allCases {
        let initial = prefs.shown(region)
        prefs.toggle(region)
        #expect(prefs.shown(region) != initial, "\(region.rawValue) 开关无效")
        prefs.toggle(region)
        #expect(prefs.shown(region) == initial)
    }
    #expect(LayoutRegion.allCases.count == 17)
}
