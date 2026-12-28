import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
private func preferences(_ storage: MemoryLayoutStorage = MemoryLayoutStorage()) -> LayoutPreferences {
    LayoutPreferences(storage: storage)
}

@MainActor
@Test func threeModesHaveTheirDocumentedDefaultMatrix() {
    let alwaysVisible = Set(LayoutRegion.allCases.filter { !$0.isCollapsible })
    #expect(LayoutRegion.collapsibleCases == [.side, .headers, .files, .queue, .review])
    for (mode, expected) in [
        (LayoutMode.standard, alwaysVisible.union([.side, .headers, .queue])),
        (LayoutMode.compact, alwaysVisible),
        (LayoutMode.focus, alwaysVisible)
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
    prefs.set(.headers, shown: false)
    prefs.set(.files, shown: true)
    prefs.setWidth(300)
    prefs.select(.compact)
    #expect(!prefs.shown(.headers) && !prefs.shown(.files))
    #expect(prefs.profile.width == 210)
    prefs.set(.headers, shown: true)
    prefs.select(.focus)
    #expect(!prefs.shown(.headers))
    #expect(!prefs.shown(.files))
    #expect(prefs.shown(.tabs) && prefs.shown(.tools) && prefs.shown(.nav) && prefs.shown(.foot))
    prefs.select(.standard)
    #expect(!prefs.shown(.headers), "标准模式的定制被紧凑模式改写")
    #expect(prefs.shown(.files), "标准模式的定制被紧凑模式改写")
    #expect(prefs.profile.width == 300)
    prefs.select(.compact)
    #expect(prefs.shown(.headers), "紧凑模式的定制被标准模式改写")
}

@MainActor @Test func nonCollapsibleToolbarsStayVisibleEvenWhenRequestedOffOrLoadedLegacy() {
    let legacy = #"{"version":1,"mode":"compact","back":"standard","profiles":{"compact":{"shown":{"tabs":false,"tools":false,"nav":false,"foot":false,"hosts":false,"filebar":false,"local":false,"remote":false,"gate":false,"activity":false,"audit":false,"creds":false,"files":false},"width":9999,"height":0.1}}}"#
    let prefs = preferences(MemoryLayoutStorage(data: Data(legacy.utf8)))
    for region in LayoutRegion.allCases where !region.isCollapsible {
        #expect(prefs.shown(region), "旧偏好中的 \(region.rawValue)=false 必须归一化为常驻显示")
        prefs.set(region, shown: false)
        #expect(prefs.shown(region), "\(region.rawValue) 不得被收起")
        prefs.toggle(region)
        #expect(prefs.shown(region), "\(region.rawValue) toggle 不得将其收起")
    }
    #expect(!prefs.shown(.files), "大面板仍应保留用户的折叠偏好")
}

@MainActor @Test func collapsingAParentKeepsTheChildPreference() {
    let prefs = preferences()
    prefs.set(.files, shown: true)
    prefs.set(.files, shown: false)
    // Toolbars inside the file panel stay configured as shown; visibility follows their parent.
    #expect(!prefs.visible(.remote))
    #expect(prefs.shown(.remote))
    #expect(prefs.blockedByParent(.remote) == .files)
    prefs.set(.files, shown: true)
    #expect(prefs.visible(.remote))
    #expect(prefs.blockedByParent(.remote) == nil)
    // Review panel stays independently collapsible with its gate toolbar intact.
    prefs.set(.review, shown: false)
    #expect(!prefs.visible(.gate))
    #expect(prefs.shown(.gate))
    #expect(prefs.blockedByParent(.gate) == .review)
    prefs.set(.review, shown: true)
    #expect(prefs.visible(.gate))
    #expect(prefs.blockedByParent(.gate) == nil)
}

@MainActor @Test func restoringDefaultsTouchesOnlyTheCurrentMode() {
    let prefs = preferences()
    prefs.set(.headers, shown: false)
    prefs.set(.files, shown: true)
    prefs.set(.review, shown: true)
    prefs.setWidth(310)
    prefs.setFoldedGroups(["prod"])
    prefs.select(.compact)
    prefs.set(.files, shown: true)
    prefs.set(.review, shown: true)
    prefs.setWidth(300)
    prefs.restoreDefaults()
    #expect(!prefs.shown(.files) && !prefs.shown(.review))
    #expect(prefs.profile.width == 210)
    prefs.select(.standard)
    #expect(!prefs.shown(.headers), "复位紧凑模式时改动了标准模式")
    #expect(prefs.shown(.files) && prefs.shown(.review))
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
    let partial = #"{"version":1,"mode":"compact","back":"standard","profiles":{"compact":{"shown":{"files":false,"nope":true},"width":9999,"height":0.1}}}"#
    let prefs = preferences(MemoryLayoutStorage(data: Data(partial.utf8)))
    #expect(prefs.mode == .compact)
    #expect(prefs.state == .saved)
    #expect(prefs.shown(.files) == false)
    #expect(prefs.shown(.tabs), "常驻区域应保持显示")
    #expect(!prefs.shown(.side), "缺字段应按紧凑模式补默认")
    #expect(prefs.profile.width == 320, "越界尺寸应夹紧")
    #expect(prefs.profile.height == 0.26)
    prefs.select(.standard)
    #expect(prefs.shown(.side), "缺失的标准模式应补完整默认值")
    #expect(!prefs.shown(.files) && !prefs.shown(.review))

    // A newer document version is not guessed at.
    let future = #"{"version":99,"mode":"focus","back":"compact","profiles":{}}"#
    let futurePrefs = preferences(MemoryLayoutStorage(data: Data(future.utf8)))
    #expect(futurePrefs.mode == .standard)
    #expect(futurePrefs.state == .recovered, "版本超限必须标记为 .recovered")
}

@MainActor @Test func damagedFieldsKeepOtherExplicitLayoutChoices() {
    let damaged = """
        {"version":1,"mode":"unknown","back":"focus","profiles":{
          "standard":{"shown":{"side":false,"files":true,"review":true,"headers":"bad"},"width":"bad"},
          "compact":{"shown":{"review":true},"foldedGroups":["prod"]},
          "focus":false
        }}
        """
    let bytes = Data(damaged.utf8)
    let storage = MemoryLayoutStorage(data: bytes)
    let prefs = preferences(storage)
    #expect(prefs.mode == .standard && prefs.back == .standard)
    #expect(!prefs.shown(.side) && prefs.shown(.files) && prefs.shown(.review))
    #expect(prefs.shown(.headers) && prefs.profile.width == 246)
    #expect(storage.data == bytes, "仅启动不可写回损坏文档")
    prefs.select(.compact)
    #expect(!prefs.shown(.side) && !prefs.shown(.files) && prefs.shown(.review))
    #expect(prefs.profile.width == 210 && prefs.profile.height == 0.36)
    #expect(prefs.profile.foldedGroups == ["prod"])
    prefs.toggleFocus()
    #expect(LayoutRegion.collapsibleCases.allSatisfy { !prefs.shown($0) })
}

@MainActor @Test func aReadOnlyStoreKeepsTheSessionAndSaysSo() {
    let storage = MemoryLayoutStorage()
    storage.readOnly = true
    let prefs = preferences(storage)
    prefs.set(.files, shown: true)
    #expect(prefs.shown(.files), "写入失败时内存布局仍应生效")
    #expect(prefs.state == .sessionOnly)
    storage.readOnly = false
    prefs.set(.files, shown: false)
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
    for region in LayoutRegion.collapsibleCases {
        let initial = prefs.shown(region)
        prefs.toggle(region)
        #expect(prefs.shown(region) != initial, "\(region.rawValue) 开关无效")
        prefs.toggle(region)
        #expect(prefs.shown(region) == initial)
    }
    for region in LayoutRegion.allCases where !region.isCollapsible {
        prefs.toggle(region)
        #expect(prefs.shown(region), "\(region.rawValue) 应保持常驻显示")
    }
    #expect(LayoutRegion.allCases.count == 17)
    #expect(LayoutRegion.collapsibleCases.count == 5)
}
