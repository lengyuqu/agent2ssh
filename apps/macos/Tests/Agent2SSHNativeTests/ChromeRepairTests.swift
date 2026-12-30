import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Agent2SSHNative

/// One test per MF card, each written to fail against the pre-repair build.
/// The assertions deliberately target the *behaviour* the card names — the
/// drag arithmetic, the two width thresholds, the peek timings — rather than
/// restating the implementation.

// MARK: - MF01 顶部导航与工具栏常驻（不再折叠）

@MainActor @Test func mf01TheNavigationRowStaysAlwaysVisible() throws {
    let layout = testLayoutPreferences()
    #expect(layout.shown(.nav))
    layout.toggle(.nav)
    #expect(layout.shown(.nav), "顶部导航必须常驻显示，不得收起")
    for region in LayoutRegion.allCases where region != .nav {
        #expect(layout.shown(region) == LayoutProfile.defaults(for: .standard).shown(region),
                "尝试收起导航不应改动 \(region.rawValue)")
    }
}

/// The identifier is what the automation and screen-reader assertions look for.
@MainActor @Test func mf01TheFoldIdentifierIsTheRegionRawValue() {
    for region in LayoutRegion.allCases {
        #expect(region.rawValue == "\(region)", "fold-\(region.rawValue) 必须稳定")
    }
    let ids = Set(LayoutRegion.collapsibleCases.map { "fold-\($0.rawValue)" })
    #expect(ids.count == 5)
}

@MainActor @Test func mf01TopChromeAlwaysMountsNavigationWithoutFoldButton() throws {
    let source = try repairSource("Views/TopChrome.swift")
    #expect(!source.contains("RegionFoldButton(region: .nav"),
            "TopChrome 顶部导航改为常驻后不应挂载折叠按钮")
    let main = try repairSource("Agent2SSHNative.swift")
    let rail = try repairSource("Views/WorkbenchRail.swift")
    #expect(main.contains("WorkbenchRail(page:"))
    #expect(main.contains("TopChrome(workspace: workspace"))
    #expect(rail.contains("open-settings"))
    #expect(rail.contains("page-"))
    #expect(!source.contains("open-settings"))
    #expect(!source.contains("accessibilityIdentifier(\"page-"))
}

// MARK: - MF02 窄窗双面板挤压终端

/// Before the repair `approvalVisible` used a single 1010 pt threshold, so at
/// 1100–1250 pt the sidebar and the approval panel docked together and left the
/// terminal about 490 pt wide. The two documented thresholds are now explicit.
@MainActor @Test func mf02TheApprovalPanelStopsDockingAtTheDocumentedWidths() {
    // Wide: both dock.
    #expect(LayoutWindowPolicy(width: 1440)
        .approvalDocked(preference: true, sidebarDocked: true))
    #expect(LayoutWindowPolicy(width: 1_260)
        .approvalDocked(preference: true, sidebarDocked: true))
    // Sidebar open and below 1250: overlay, not a column.
    #expect(!LayoutWindowPolicy(width: 1_249)
        .approvalDocked(preference: true, sidebarDocked: true))
    #expect(LayoutWindowPolicy(width: 1_100)
        .approvalOverlay(preference: true, sidebarDocked: true))
    // Sidebar folded and below 990: overlay as well.
    #expect(LayoutWindowPolicy(width: 989)
        .approvalOverlay(preference: true, sidebarDocked: false))
    #expect(LayoutWindowPolicy(width: 990)
        .approvalDocked(preference: true, sidebarDocked: false))
    // A folded approval preference never produces an overlay on its own.
    #expect(!LayoutWindowPolicy(width: 950)
        .approvalOverlay(preference: false, sidebarDocked: false))
}

/// The terminal must keep a readable width at every reachable window size. This
/// is the arithmetic behind the card's "终端宽度不得低于 600 pt".
@MainActor @Test func mf02TheTerminalKeepsAtLeast600PointsAtEveryReachableWidth() {
    let approvalDockWidth = 260.0
    let divider = 5.0
    for width in [950.0, 1_100, 1_240, 1_250, 1_260, 1_440] {
        let policy = LayoutWindowPolicy(width: width)
        let sidebar = policy.sidebarVisible(preference: true)
        let docked = policy.approvalDocked(preference: true, sidebarDocked: sidebar)
        let sidebarWidth = sidebar ? LayoutLimits.sidebarWidth.lowerBound : 0
        let occupied = sidebarWidth + (docked ? approvalDockWidth : 0) + (sidebar ? divider : 0)
        #expect(width - occupied >= 600,
                "宽 \(width) 时终端只剩 \(width - occupied) pt")
    }
}

/// A width-driven fold is a rendering decision, so it must not rewrite the
/// stored preference — the same rule the sidebar already followed.
@MainActor @Test func mf02TheWidthPolicyNeverWritesThePreference() {
    let layout = testLayoutPreferences()
    layout.setWidth(288)
    for width in [950.0, 1_100, 1_440] {
        let policy = LayoutWindowPolicy(width: width)
        _ = policy.sidebarVisible(preference: layout.shown(.side))
        _ = policy.approvalOverlay(preference: layout.shown(.review), sidebarDocked: false)
        #expect(layout.profile.width == 288, "宽 \(width) 时改写了宽度")
        #expect(layout.shown(.review) == false, "宽 \(width) 时改写了审批偏好")
    }
}

// MARK: - MF03 边缘预览无延迟与关闭宽限

/// Before the repair `onHover` assigned the peek directly: a sweep across an
/// edge flashed the panel and moving toward it dismissed it. The four timings
/// the card lists are now pinned.
@MainActor @Test func mf03APeekWaitsBeforeShowingAndHasAGracePeriodBeforeClosing() async throws {
    let controller = PeekController()
    // A quick sweep: enter and leave inside the reveal delay shows nothing.
    controller.enter(.leading)
    #expect(controller.phase == .pending)
    #expect(!controller.isShown, "快速划过不应显示浮层")
    controller.leave()
    try await Task.sleep(for: PeekTiming.revealDelay + .milliseconds(60))
    #expect(!controller.isShown, "离开后延时到点也不应再显示")

    // Resting past the delay shows it.
    let entered = ContinuousClock.now
    controller.enter(.leading)
    #expect(controller.phase == .pending)
    try await waitForTestState { controller.isShown }
    #expect(ContinuousClock.now - entered >= PeekTiming.revealDelay)
    #expect(controller.isShown, "停留超过 \(PeekTiming.revealDelay) 应显示")

    // Leaving starts a grace period, not an immediate close.
    controller.leave()
    #expect(controller.phase == .closing)
    #expect(controller.isShown == false)
    // Reaching the panel during the grace cancels the close.
    controller.hold()
    #expect(controller.phase == .shown, "移入浮层不应关闭")
    try await Task.sleep(for: PeekTiming.closeGrace + .milliseconds(60))
    #expect(controller.isShown, "进入浮层后不应被宽限计时关掉")

    // Leaving for good closes it after the grace.
    let left = ContinuousClock.now
    controller.leave()
    try await waitForTestState { controller.phase == nil }
    #expect(ContinuousClock.now - left >= PeekTiming.closeGrace)
    #expect(controller.phase == nil, "离开 \(PeekTiming.closeGrace) 后应关闭")
    #expect(controller.edge == nil)
}

/// Pinning commits the region and ends the peek, so a pinned panel cannot be
/// closed by the pointer leaving the trigger area.
@MainActor @Test func mf03PinningEndsThePeekInsteadOfLeavingItPending() async throws {
    let controller = PeekController()
    controller.enter(.trailing)
    // Let the controller’s MainActor task arm its clock before timing the reveal.
    await Task.yield()
    try await Task.sleep(for: PeekTiming.revealDelay + .milliseconds(80))
    #expect(controller.isShown)
    controller.pinned()
    #expect(controller.phase == nil)
    try await Task.sleep(for: PeekTiming.closeGrace + .milliseconds(60))
    #expect(controller.phase == nil, "固定后不应再被计时器拉起或关闭")
}

/// Re-entering the same edge must not stack timers or restart the countdown,
/// which is what made the old boolean flicker under a jittery pointer.
@MainActor @Test func mf03ReenteringTheSameEdgeDoesNotRestartTheCountdown() async throws {
    let controller = PeekController()
    controller.enter(.bottom)
    try await Task.sleep(for: .milliseconds(120))
    controller.enter(.bottom)
    try await Task.sleep(for: PeekTiming.revealDelay + .milliseconds(60))
    #expect(controller.isShown, "重复进入同一边不应重置倒计时")
    // A different edge replaces the pending one instead of racing it.
    controller.enter(.top)
    #expect(controller.edge == .top)
    // Let the controller’s MainActor task arm its clock before timing the reveal.
    await Task.yield()
    try await Task.sleep(for: PeekTiming.revealDelay + .milliseconds(80))
    #expect(controller.edge == .top && controller.isShown)
    controller.hide()
}

/// A width-driven fold is a display decision, so the edge handle must treat it
/// as hidden — otherwise the leading handle vanishes at a narrow window, which
/// is exactly where a folded sidebar needs its way back.
@MainActor @Test func mf03AWidthFoldedSidebarStillHasItsEdgeHandle() throws {
    let source = try repairSource("Views/EdgePeek.swift")
    #expect(source.contains("foldedForDisplay"))
    #expect(source.contains("!layout.visible($0) || foldedForDisplay.contains($0)"))
    // The window passes the width fold in, so the handle is not guessing.
    let window = try repairSource("Agent2SSHNative.swift")
    #expect(window.contains("foldedForDisplay: foldedForDisplay"))
    #expect(window.contains("layout.shown(.side) && !sidebarVisible"))
    // And the preference itself is untouched by that fold.
    let layout = testLayoutPreferences()
    layout.set(.side, shown: true)
    _ = LayoutWindowPolicy(width: 950).sidebarVisible(preference: layout.shown(.side))
    #expect(layout.shown(.side), "临时收起不应写回偏好")
}

/// Pinning the sidebar from a peek at a narrow width must actually show it.
/// Setting only the preference left the window's own fold in place, so "固定"
/// appeared to do nothing.
@MainActor @Test func mf03PinningAtANarrowWidthOpensTheSidebarAsAnOverlay() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    let layoutSource = try repairSource("LayoutPreferences.swift")
    #expect(source.contains("sidebar-overlay"), "缺少窄窗侧栏浮层")
    #expect(source.contains("close-sidebar-overlay"), "浮层没有独立关闭入口")
    #expect(source.contains("revealSidebarForNavigation()"),
            "固定后没有调用统一侧栏展开入口")
    #expect(layoutSource.contains("sidebarOverlayRequested = narrow"),
            "固定后没有按宽度决定浮层")
    #expect(source.contains("windowPolicy.sidebarOverlay(preference: layout.visible(.side)"))
    #expect(source.contains("requested: overlays.sidebarOverlayRequested, navigating: navigationHosts"))
    let narrow = LayoutWindowPolicy(width: 950)
    #expect(narrow.sidebarOverlay(preference: true, requested: true, navigating: false))
    #expect(!narrow.sidebarOverlay(preference: true, requested: false, navigating: false))
    #expect(narrow.sidebarOverlay(preference: false, requested: true, navigating: false))
    #expect(narrow.sidebarOverlay(preference: false, requested: false, navigating: true))
    #expect(!LayoutWindowPolicy(width: 1440).sidebarOverlay(preference: true, requested: true, navigating: true))
    // The overlay is a container so the host rows inside keep their own ids.
    let overlay = try #require(source.range(of: "private var sidebarOverlay: some View"))
    #expect(source[overlay.lowerBound...].prefix(1_200)
        .contains(".accessibilityElement(children: .contain)"))
    // A wide window still docks the sidebar; the overlay is narrow-only.
    #expect(!LayoutWindowPolicy(width: 1_440).narrow)
    #expect(LayoutWindowPolicy(width: 950).narrow)
}

// MARK: - MF04 单格标题例外在窗格销毁后残留

/// Before the repair `forgetPane` existed but was never called from the pane
/// destruction path, so the dictionary grew with every closed pane. The prune
/// covers all modes, not just the current one.
@MainActor @Test func mf04AClosedPaneTakesItsHeaderExceptionWithIt() {
    let layout = testLayoutPreferences()
    let closed = UUID()
    let live = UUID()
    layout.setPaneHeader(closed, shown: false)
    layout.setPaneHeader(live, shown: false)
    #expect(layout.headerShown(for: closed) == false)
    // Switching modes keeps it, which is why pruning must sweep every mode.
    layout.select(.compact)
    layout.select(.standard)

    layout.prunePaneHeaders(keeping: [live])
    #expect(layout.headerShown(for: closed), "窗格销毁后例外应回落全局值")
    #expect(layout.headerShown(for: live) == false, "仍在的窗格例外不应被清掉")
}

/// The same pane id closed while another mode was selected must not survive
/// there either: the dictionaries are per mode and were previously never swept.
@MainActor @Test func mf04PruningSweepsEveryModeNotJustTheCurrentOne() {
    let layout = testLayoutPreferences()
    let pane = UUID()
    layout.setPaneHeader(pane, shown: false)
    layout.select(.compact)
    layout.setPaneHeader(pane, shown: false)
    layout.select(.standard)

    layout.prunePaneHeaders(keeping: [])
    for mode in LayoutMode.allCases {
        layout.select(mode)
        // Back to that mode's own global default, which is what "the pane is
        // gone" means — focus legitimately folds headers by default.
        #expect(layout.headerShown(for: pane) == layout.shown(.headers),
                "\(mode.title) 仍残留已销毁窗格的例外")
    }
}

/// Pruning an unchanged pane set must be a no-op, so the view can call it on
/// every layout pass without clearing live exceptions.
@MainActor @Test func mf04PruningWithTheSamePaneSetChangesNothing() {
    let layout = testLayoutPreferences()
    let pane = UUID()
    layout.setPaneHeader(pane, shown: false)
    for _ in 0..<3 { layout.prunePaneHeaders(keeping: [pane]) }
    #expect(layout.headerShown(for: pane) == false)
}

// MARK: - MF05 侧栏宽度拖动既不生效也不持久化

/// The card's root cause was that the drag result never reached `setWidth`, and
/// `.idealWidth` pulled the width back every frame. The arithmetic is now a
/// pure function with the drag path covered.
@MainActor @Test func mf05ADragCommitsTheClampedWidthOnDrop() {
    // A rightward drag widens, a leftward drag narrows.
    #expect(SidebarResize.width(base: 246, translation: 30) == 276)
    #expect(SidebarResize.width(base: 246, translation: -30) == 216)
    // The documented 200–320 range is enforced at the drag boundary.
    #expect(SidebarResize.width(base: 246, translation: 400) == 320)
    #expect(SidebarResize.width(base: 246, translation: -400) == 200)
}

@MainActor @Test func mf05ADragSurvivesARelaunch() throws {
    let storage = MemoryLayoutStorage()
    let layout = LayoutPreferences(storage: storage)
    let dropped = SidebarResize.width(base: layout.profile.width, translation: 42)
    layout.setWidth(dropped)
    #expect(layout.profile.width == 288)

    let reopened = LayoutPreferences(storage: storage)
    #expect(reopened.profile.width == 288, "拖动后的宽度没有写入偏好")
    let text = String(decoding: try #require(storage.data), as: UTF8.self)
    #expect(text.contains("\"width\":288"), "偏好文件缺少拖动后的宽度")
}

/// Dragging in one mode must not move the sidebar in another: the width is
/// stored per profile.
@MainActor @Test func mf05ADragIsScopedToTheModeItHappenedIn() {
    let layout = testLayoutPreferences()
    layout.setWidth(SidebarResize.width(base: layout.profile.width, translation: 60))
    #expect(layout.profile.width == 306)
    layout.select(.compact)
    #expect(layout.profile.width == 210, "标准模式的拖动改写了紧凑模式")
}

/// The original defect survived because only `setWidth` was tested, never the
/// drag. These assertions pin the wiring the user actually touches: a real
/// divider with a drag gesture that commits on drop, and no `idealWidth` that
/// would pull the width back on the next frame.
@MainActor @Test func mf05TheRealDragPathIsWiredToTheStore() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    #expect(source.contains("sidebar-divider"), "缺少可拖动的侧栏分隔线")
    #expect(source.contains("DragGesture"), "侧栏分隔线没有拖动手势")
    #expect(source.contains("SidebarResize.width("), "拖动结果没有经过夹紧计算")
    #expect(source.contains("layout.setWidth("), "拖动松手没有写入偏好")
    // The sidebar's own frame is the dragged value. `idealWidth` anywhere on
    // that view — `sidebarWidth`, `layout.profile.width` or a literal — is what
    // made SwiftUI restore the stored width on every frame.
    let sidebar = try #require(source.range(of: "HostSidebar(workspace: workspace"))
    // Up to the end of that view's frame modifiers — wide enough to include the
    // explanatory comment between the view and its `.frame`.
    let sidebarBlock = source[sidebar.lowerBound...].prefix(800)
    #expect(sidebarBlock.contains(".frame(width: sidebarDrag ?? layout.profile.width)"),
            "侧栏宽度没有接上拖动值")
    #expect(!sidebarBlock.contains(".frame(minWidth: LayoutLimits.sidebarWidth"), "二次弹性布局不能在已选宽度外占据额外空间")
    #expect(!sidebarBlock.contains(".frame(idealWidth:"), "侧栏仍被 idealWidth 钉住")
    #expect(!sidebarBlock.contains("idealWidth:"), "侧栏仍被 idealWidth 钉住")
    #expect(!source.contains("@State private var sidebarWidth"), "仍保留未接线的宽度状态")
}

/// A drag must be committed once, on drop — not on every frame, which would
/// write the store dozens of times per gesture.
@MainActor @Test func mf05TheDragCommitsOnDropOnly() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    let gesture = try #require(source.range(of: "private var sidebarDivider"))
    let body = source[gesture.lowerBound...].prefix(1_400)
    #expect(body.contains(".updating($sidebarDrag)"), "拖动预览应走手势状态")
    #expect(body.contains(".onEnded"), "缺少松手提交")
    // `setWidth` appears inside `onEnded`, not inside `updating`.
    let updating = try #require(body.range(of: ".updating($sidebarDrag)"))
    let ended = try #require(body.range(of: ".onEnded"))
    #expect(updating.lowerBound < ended.lowerBound)
    let between = body[updating.lowerBound..<ended.lowerBound]
    #expect(!between.contains("setWidth"), "拖动过程中不应逐帧写入偏好")
}

/// The width policy has to be the one the window actually uses.
@MainActor @Test func mf02TheWindowUsesThePolicyInsteadOfAnAdHocThreshold() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    #expect(source.contains("LayoutWindowPolicy(width: max(0, windowWidth - railWidth))"))
    #expect(source.contains("WorkbenchRail.width(for: railMode)"))
    #expect(source.contains("approvalDocked"), "缺少停靠判定")
    #expect(source.contains("approvalOverlay"), "缺少覆盖层判定")
    #expect(source.contains("approval-overlay"), "覆盖层没有可识别标识")
    // The old single-threshold expression is gone.
    #expect(!source.contains("narrowOverride && layout.shown(.side)"),
            "仍在使用旧的单阈值判断")
}

// MARK: - MF06 底栏主机名丢失 terminal-host

/// Before the repair only `return-terminal` remained, so any external assertion
/// on `terminal-host` failed. Both ids must exist, on different elements.
@MainActor @Test func mf06BothFooterIdentifiersArePresent() throws {
    let source = try repairSource("Views/FootChrome.swift")
    #expect(source.contains("accessibilityIdentifier(\"terminal-host\")"),
            "底栏主机名缺少 terminal-host")
    #expect(source.contains("accessibilityIdentifier(\"return-terminal\")"),
            "底栏按钮缺少 return-terminal")
    // They are on different elements: the label carries the old id, the button
    // keeps the new one, so neither assertion replaces the other.
    let hostLine = try #require(source.split(separator: "\n")
        .firstIndex { $0.contains("accessibilityIdentifier(\"terminal-host\")") })
    let buttonLine = try #require(source.split(separator: "\n")
        .firstIndex { $0.contains("accessibilityIdentifier(\"return-terminal\")") })
    #expect(hostLine != buttonLine)
}

/// An identifier inside a `Button`'s label is flattened away: the live
/// accessibility tree exposed only the button, so `terminal-host` was present in
/// the source and absent from the app. The row must therefore not wrap the
/// labelled text in a button label.
@MainActor @Test func mf06TheHostLabelIsNotFlattenedIntoAButtonLabel() throws {
    let source = try repairSource("Views/FootChrome.swift")
    let target = try #require(source.range(of: "private var target"))
    let block = source[target.lowerBound...].prefix(2_400)
    // The host name is not the label of the button: the row itself carries the
    // tap, and the return control is a separate small button.
    let title = try #require(block.range(of: "Text(session.title).fontWeight(.semibold)"))
    let hostId = try #require(block.range(of: "accessibilityIdentifier(\"terminal-host\")"))
    #expect(title.lowerBound < hostId.lowerBound)
    #expect(!block[title.lowerBound..<hostId.upperBound].contains("Button"),
            "主机名仍被包在 Button 标签里，无障碍树会把它合并掉")
    // The row stays clickable, and the return affordance is its own element so
    // its id lands on one node instead of being inherited by the row.
    #expect(block.contains(".onTapGesture(perform: openTerminal)"))
    #expect(block.contains("Button(action: openTerminal)"))
    #expect(block.contains("accessibilityIdentifier(\"terminal-address\")"))
}

/// The strip's own identifier used to be applied to a plain stack, so every
/// child inherited it and their own ids vanished from the live tree — the footer
/// read `foot-chrome` seven times and `terminal-host` nowhere. A container
/// declaration is what keeps the group id on the group.
@MainActor @Test func mf06TheFooterAndHeaderAreAccessibilityContainers() throws {
    for (file, id) in [("Views/FootChrome.swift", "foot-chrome"),
                       ("Views/TopChrome.swift", "top-chrome")] {
        let source = try repairSource(file)
        let marker = try #require(source.range(of: ".accessibilityIdentifier(\"\(id)\")"),
                                  "\(file) 缺少 \(id)")
        let before = source[..<marker.lowerBound].suffix(400)
        #expect(before.contains(".accessibilityElement(children: .contain)"),
                "\(id) 没有声明为可访问容器，子元素标识会被覆盖")
    }
}

// MARK: - MF07 布局弹层固定高度导致底部内容裁切

/// Before the repair the palette was pinned to `.frame(height: 620)`, which is
/// shorter than its natural content, so the last switch was clipped with no
/// scroll hint. The frame is now bounded rather than fixed.
@MainActor @Test func mf07ThePaletteHeightFollowsItsContentWithinBounds() throws {
    let source = try repairSource("Views/LayoutPalette.swift")
    #expect(!source.contains("height: 620"), "弹层仍是固定 620 高度")
    #expect(source.contains("minHeight: 420"), "缺少最小高度")
    #expect(source.contains("maxHeight: 680"), "缺少最大高度")
    #expect(source.contains("ScrollView"), "弹层中部必须可滚动")
    // Title, mode row, reset and done live outside the scroll view so they are
    // always reachable no matter how tall the content is.
    let scrollRange = try #require(source.range(of: "ScrollView {"))
    let footerRange = try #require(source.range(of: "private var footer"))
    #expect(scrollRange.lowerBound < footerRange.lowerBound)
    #expect(source.contains("accessibilityIdentifier(\"layout-reset\")"))
    #expect(source.contains("accessibilityIdentifier(\"layout-done\")"))
}

// MARK: - MF08 布局弹层无障碍树为空

/// The popover's content was not declared as an accessibility container, so the
/// tree came back empty while the main window read fine.
@MainActor @Test func mf08ThePaletteIsAnAccessibilityContainerWithIdentifiedChildren() throws {
    let source = try repairSource("Views/LayoutPalette.swift")
    #expect(source.contains(".accessibilityElement(children: .contain)"),
            "弹层未声明为可访问容器")
    #expect(source.contains("accessibilityIdentifier(\"layout-palette\")"))
    for id in ["layout-mode-", "layout-switch-", "layout-reset", "layout-done",
               "layout-width", "layout-height", "layout-edge-preview"] {
        #expect(source.contains(id), "弹层缺少 \(id)")
    }
    // Every collapsible region gets a switch id in the palette.
    let layout = testLayoutPreferences()
    for region in LayoutRegion.collapsibleCases {
        layout.toggle(region)
        #expect(layout.shown(region) != LayoutProfile.defaults(for: .standard).shown(region))
        layout.toggle(region)
    }
}

// MARK: - MF09 远端文件读取失败时错误重复展示

/// Before the repair a policy refusal rendered twice — once as the raw
/// `HTTP 400 … 追踪 ID …` banner and once as "无法读取此目录 / 重试" — and the
/// trace id was in the user's face.
@MainActor @Test func mf09APolicyRefusalIsExplainedOnceAndOffersNoRetry() throws {
    let refusal = DaemonError(message: "host is restricted to human operators: '仅人工-生产库'",
                              status: 400, traceId: "46DC5C79-0000-0000-0000-000000000000", kind: .response)
    #expect(refusal.isPolicyRefusal)
    let explanation = try #require(refusal.policyExplanation)
    #expect(explanation.contains("仅允许人工操作"))
    #expect(!explanation.contains("追踪 ID"), "用户文案不应包含 trace id")
    #expect(!explanation.contains("HTTP 400"), "用户文案不应包含原始状态码")
    // The raw detail is still available, for the tooltip only.
    #expect(refusal.localizedDescription.contains("追踪 ID"))
}

/// An ordinary I/O failure is not a policy refusal and keeps its retryable
/// banner, which is what the card requires the repair not to break.
@MainActor @Test func mf09AnOrdinaryFailureKeepsItsRetryableBanner() {
    for error in [DaemonError(message: "permission denied", status: 500, kind: .response),
                  DaemonError(message: "connection reset", status: nil, kind: .diagnostic),
                  DaemonError(message: "no such file", status: 404, kind: .response)] {
        #expect(!error.isPolicyRefusal, "\(error.message) 不应被判为策略拒绝")
        #expect(error.policyExplanation == nil)
    }
}

/// The view must branch on the structured flag, not on message text, and the
/// banner must be suppressed exactly when the policy explanation is used.
@MainActor @Test func mf09TheBannerAndTheEmptyStateAreMutuallyExclusive() throws {
    let source = try repairSource("Views/TerminalFilesView.swift")
    #expect(source.contains("browser.failure?.policyExplanation == nil"))
    #expect(source.contains("policy == nil"))
    #expect(source.contains("policy ?? L(\"无法读取此目录\")") || source.contains("policy ?? \"无法读取此目录\""))
}

// MARK: - MF10 主机行读屏文本重复 5 次

/// Attach a single spoken label and hint to the text block. Combining the
/// enclosing HStack would hide its independently actionable menu.
@MainActor @Test func mf10RowHintAppliesOnceWithoutAbsorbingTheMenu() throws {
    let source = try repairSource("Views/HostSidebar.swift")
    let start = try #require(source.range(of: "private func hostRow(")?.lowerBound)
    let end = try #require(source[start...].range(of: "private func rowStatus(")?.lowerBound)
    let row = source[start..<end]
    let group = try #require(row.range(of: ".accessibilityElement(children: .ignore)"))
    let label = try #require(row.range(of: ".accessibilityLabel(presentation.details"))
    let hint = try #require(row.range(of: ".accessibilityHint("))
    let menu = try #require(row.range(of: "host-more-"))
    #expect(group.lowerBound < label.lowerBound && label.lowerBound < hint.lowerBound)
    #expect(hint.lowerBound < menu.lowerBound)
    #expect(!row[menu.upperBound...].contains(".accessibilityElement(children:"))
}

/// One description, not five: the combined label names the alias, the address
/// and the states that are otherwise only colour or an icon.
@MainActor @Test func mf10TheCombinedLabelDescribesTheRowOnce() throws {
    let host = Agent2SSHNative.Host(name: "build-host", host: "192.0.2.17", user: "tester",
                                   port: 2222, aiAllowed: false)
    let row = HostSidebarRowPresentation(
        host: host, display: .none, selected: true, batchSelection: nil,
        terminalCount: 2, terminalDisconnected: false, currentInput: true, retained: .connected)
    for label in [host.name, host.address, L("仅人工操作"), L("已打开 \(2) 个终端"),
                  L("当前终端输入目标"), L("已保持连接"), L("已选中")] {
        #expect(row.details.filter { $0 == label }.count == 1)
    }
}

// MARK: - MF11 分屏标题栏未显示工作目录

/// `session.cwd` was already parsed from OSC 7 but only used by the file panel.
/// The header now shows it, and shows nothing when the shell never reported it.
@MainActor @Test func mf11ThePaneHeaderShowsTheReportedWorkingDirectory() async throws {
    let session = TerminalSession(profile: Host(name: "p", host: "192.0.2.1"), number: 1)
    #expect(session.displayCwd == nil, "没有 OSC 7 时不应显示占位路径")

    // Feed a real OSC 7 sequence through the parser the session uses.
    var parser = TerminalDirectoryParser()
    let reported = parser.consume(Data("\u{1b}]7;file://host/srv/api\u{7}".utf8))
    #expect(reported == "/srv/api")
    // The view path is what turns that into the header text.
    #expect(TerminalSession.displayCwd(path: reported) == "/srv/api")
    // A malformed or non-absolute report yields nothing rather than a guess.
    #expect(TerminalSession.displayCwd(path: "srv/api") == nil)
    #expect(TerminalSession.displayCwd(path: nil) == nil)
}

/// The header must be the only new consumer, and it must not probe the shell.
@MainActor @Test func mf11TheHeaderUsesOnlyTheReportedPath() throws {
    let source = try repairSource("Views/TerminalSplitView.swift")
    #expect(source.contains("session.displayCwd"))
    #expect(source.contains("pane-cwd-"))
    // No probing: the split header never sends a command to learn a path.
    #expect(!source.contains("pwd"))
    #expect(!source.contains("sendUserInput"))
}

// MARK: - MF12 文件列表缺少类型与修改时间列，传输进度未常驻

/// The columns were simply omitted. They are now chosen from the width the file
/// area actually has, at the thresholds the spec states.
@MainActor @Test func mf12ColumnsFollowTheFileAreaWidth() {
    #expect(FileColumnBudget(width: 1_200).showsType)
    #expect(FileColumnBudget(width: 1_200).showsModified)
    #expect(FileColumnBudget(width: 1_200).showsSize)
    // 900: type hidden, modification time still shown.
    #expect(!FileColumnBudget(width: 900).showsType)
    #expect(FileColumnBudget(width: 900).showsModified)
    // 700: modification time hidden too, size kept.
    #expect(!FileColumnBudget(width: 700).showsType)
    #expect(!FileColumnBudget(width: 700).showsModified)
    #expect(FileColumnBudget(width: 700).showsSize)
    // Below 550 only the name and icon remain.
    #expect(!FileColumnBudget(width: 540).showsSize)
    // The exact boundaries the spec names.
    #expect(FileColumnBudget(width: 960).showsType == false)
    #expect(FileColumnBudget(width: 961).showsType)
    #expect(FileColumnBudget(width: 760).showsModified == false)
    #expect(FileColumnBudget(width: 761).showsModified)
}

/// The thresholds are about the file area, not one side of it. Measuring per
/// side would drop the size column at the default window width, where the
/// design shows all four columns on both sides.
@MainActor @Test func mf12TheBudgetComesFromTheFileAreaNotOneSide() throws {
    let source = try repairSource("Views/TerminalFilesView.swift")
    // One measurement, taken around the split, passed to both sides.
    let geometry = try #require(source.range(of: "let columns = FileColumnBudget(width: geometry.size.width)"))
    let local = try #require(source.range(of: "pane(.local, columns: columns)"))
    let remote = try #require(source.range(of: "pane(.remote, columns: columns)"))
    #expect(geometry.lowerBound < local.lowerBound)
    #expect(local.lowerBound < remote.lowerBound)
    // The default 1190 pt window keeps every column on both sides.
    let budget = FileColumnBudget(width: 1_190)
    #expect(budget.showsSize && budget.showsType && budget.showsModified)
    // Each column has a heading that appears with it.
    #expect(source.contains("columnHeader(side, columns: columns)"))
    for label in ["\"名称\"", "\"大小\"", "\"类型\"", "\"修改时间\""] {
        #expect(source.contains(label), "缺少列表头 \(label)")
    }
}

/// The transfer strip is resident whenever the pane has a task: folding `queue`
/// collapses it to a summary rather than removing it, and never cancels.
@MainActor @Test func mf12TheTransferStripStaysResidentWhenFolded() throws {
    let source = try repairSource("Views/TerminalFilesView.swift")
    #expect(source.contains("foldedQueueBar"), "缺少折叠后的常驻传输条")
    #expect(source.contains("queue-bar-folded"))
    #expect(source.contains("file-cancel-transfer-folded"), "折叠后仍须能取消")
    // The strip renders for any task, folded or not, so progress never
    // disappears with the list. The old code required `layout.shown(.queue)`
    // for the bar and dropped to a status line otherwise.
    #expect(source.contains("if let task = files.task, layout.shown(.queue)"))
    #expect(source.contains("} else if let task = files.task {"))
    // Folding and cancelling are different controls, never the same gesture.
    let folded = try #require(source.range(of: "private func foldedQueueBar"))
    let actions = try #require(source[folded.upperBound...].range(of: "private func foldedQueueActions"))
    let end = try #require(source[actions.upperBound...].range(of: "private func locateTransfer"))
    let foldedBody = source[folded.lowerBound..<actions.lowerBound]
    let actionBody = source[actions.lowerBound..<end.lowerBound]
    #expect(foldedBody.contains("foldedQueueActions(task)"))
    #expect(foldedBody.contains("foldedQueueActions(task, includeFold: false)"))
    #expect(actionBody.contains("file-cancel-transfer-folded"))
    #expect(actionBody.contains("if files.task?.id == task.id { files.cancelTransfer() }"))
    for body in [foldedBody, actionBody] {
        #expect(body.contains("RegionFoldButton(region: .queue, shown: false) { layout.set(.queue, shown: true) }"))
        #expect(!body.contains(".onTapGesture"), "折叠区不应把点击当成取消或收起")
    }
}

/// The file list must render the three columns and never invent a timestamp the
/// server did not send.
@MainActor @Test func mf12TheListRendersTypeAndModificationWithoutInventingThem() throws {
    let source = try repairSource("Views/TerminalFilesView.swift")
    for id in ["file-\\(side.rawValue)-size-", "file-\\(side.rawValue)-type-",
               "file-\\(side.rawValue)-modified-"] {
        #expect(source.contains(id), "缺少列 \(id)")
    }
    // A missing timestamp is an em dash, not a fabricated date.
    let unknown = FileEntry(name: "untimed", kind: .regular, size: 0, modifiedUnix: nil)
    #expect(FileRowPresentation(entry: unknown).modified == nil)
    #expect(source.contains("Text(presentation.modified ?? \"—\")"))
}

// MARK: - Helper

/// Reads a product source file relative to the package root. Used only for the
/// assertions that pin *placement* (which line carries an identifier, which
/// modifier comes first), which no runtime API can observe.
func repairSource(_ relative: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()      // Agent2SSHNativeTests
        .deletingLastPathComponent()      // Tests
        .deletingLastPathComponent()      // apps/macos
        .appending(path: "Sources/Agent2SSHNative", directoryHint: .isDirectory)
    return try String(contentsOf: root.appending(path: relative), encoding: .utf8)
}

// MARK: - MAC-FIX-02 审批浮层 / 窄窗侧栏 / 边缘预览

@MainActor @Test func newApprovalsOnlySignalUntilTheUserChoosesTheInspector() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    #expect(!source.contains("overlays.handleNewApprovals("))
    #expect(source.contains("approvalNotificationBanner"))
    #expect(source.components(separatedBy: "WorkbenchInspector(workspace:").count == 2,
            "停靠与覆盖须保留同一个检查器视图，避免销毁确认窗口")
}

@MainActor @Test func macFix02TransientApprovalOverlayDoesNotOverwriteDockPreferences() {
    for preference in [false, true] {
        let layout = testLayoutPreferences()
        layout.set(.review, shown: preference)
        var overlays = ChromeOverlayState()
        overlays.toggleApprovals(layout: layout, canDockApproval: false,
                                 approvalOverlayShown: false, approvalDocked: false)
        #expect(!overlays.overlayDismissed && overlays.approvalOverlayForced)
        #expect(layout.shown(.review) == preference)
        overlays.toggleApprovals(layout: layout, canDockApproval: false,
                                 approvalOverlayShown: true, approvalDocked: false)
        #expect(overlays.overlayDismissed && !overlays.approvalOverlayForced)
        #expect(layout.shown(.review) == preference)
        overlays.handleDockThresholdChange(canDockApproval: true)
        #expect(!overlays.overlayDismissed && !overlays.approvalOverlayForced)
        #expect(layout.shown(.review) == preference)
    }
}

@MainActor @Test func macFix02NarrowSidebarAndApprovalOverlaysAreMutuallyExclusive() {
    let layout = testLayoutPreferences()
    var overlays = ChromeOverlayState()

    layout.set(.review, shown: true)
    overlays.revealSidebarForNavigation(layout: layout, narrow: true)
    #expect(layout.shown(.side))
    #expect(overlays.sidebarOverlayRequested)
    #expect(overlays.overlayDismissed, "窄窗打开侧栏覆盖层时必须关闭审批浮层")

    overlays.toggleApprovals(layout: layout, canDockApproval: false,
                             approvalOverlayShown: false, approvalDocked: false)
    #expect(!overlays.overlayDismissed)
    #expect(!overlays.sidebarOverlayRequested, "窄窗打开审批浮层时必须关闭侧栏覆盖层")
}

@MainActor @Test func macFix02RemovesDeadNarrowOverrideAndKeepsEdgeHandleClickable() async throws {
    let windowSource = try repairSource("Agent2SSHNative.swift")
    #expect(!windowSource.contains("narrowOverride"), "死变量 narrowOverride 必须删除")
    #expect(!windowSource.contains("updateNarrow"), "死方法 updateNarrow 必须删除")
    #expect(windowSource.contains("revealSidebarForNavigation("))
    #expect(!windowSource.contains("if approvalOverlayShown || (autoOpened && !approvalDocked)"))

    let peekSource = try repairSource("Views/EdgePeek.swift")
    #expect(peekSource.contains("if !hiddenRegions.isEmpty"), "edgePreview 关闭时仍须渲染握柄")
    #expect(peekSource.contains("guard layout.profile.edgePreview else { return }"))
    #expect(peekSource.contains(".onTapGesture"))
    #expect(peekSource.contains("controller.openNow(edge)"))

    let controller = PeekController()
    controller.openNow(.trailing)
    #expect(controller.isShown && controller.edge == .trailing)
    controller.hide()
}

// MARK: - MAC-FIX-06 SettingsView 分栏导航

@MainActor @Test func settingsChromeSurvivesFrameRestorationAndDetachesFromClosedWindows() {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 640),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    window.title = "Settings"
    window.toolbarStyle = .preference
    let anchor = SettingsWindowChrome.Anchor()
    window.contentView?.addSubview(anchor)
    let center = NotificationCenter.default
    center.post(name: NSWindow.didUpdateNotification, object: window)
    #expect(window.toolbarStyle == .unifiedCompact)
    #expect(window.titleVisibility == .hidden && window.title == "Settings")
    #expect(window.styleMask.contains([.closable, .miniaturizable, .resizable]))

    window.styleMask.remove(.resizable)
    center.post(name: NSWindow.didUpdateNotification, object: window)
    #expect(window.styleMask.contains(.resizable))

    anchor.removeFromSuperview()
    window.styleMask.remove(.resizable)
    center.post(name: NSWindow.didUpdateNotification, object: window)
    #expect(!window.styleMask.contains(.resizable))
}

@MainActor @Test func macFix06SettingsViewUsesFourGroupSplitNavigationCoveringAllSections() throws {
    let source = try repairSource("Agent2SSHNative.swift")
    let settingsRange = try #require(source.range(of: "struct SettingsView: View"))
    let settingsBody = String(source[settingsRange.lowerBound...])
    #expect(settingsBody.contains("NavigationSplitView"), "SettingsView 必须使用 NavigationSplitView")
    #expect(!settingsBody.contains("TabView(selection:"), "SettingsView 不应再使用 17 个平级 TabView")
    #expect(settingsBody.contains(".frame(minWidth: 780, minHeight: 640)"))
    #expect(settingsBody.contains(".toolbar { SettingsWindowToolbar(workspace: workspace) }"))
    #expect(settingsBody.contains(".background(SettingsWindowChrome())"))

    let grouped = SettingsGroup.allCases.flatMap(\.sections)
    #expect(SettingsGroup.allCases.count == 4)
    #expect(Set(grouped) == Set(SettingsSection.allCases), "4 个分组必须完整覆盖全部 SettingsSection")
    #expect(grouped.count == SettingsSection.allCases.count, "SettingsSection 不应重复出现在多个分组")

    // Capability degradation: offline workspace keeps only always-available sections.
    let offline = Workspace()
    #expect(SettingsView.isSectionAvailable(.appearance, for: offline))
    #expect(SettingsView.isSectionAvailable(.diagnostics, for: offline))
    #expect(SettingsView.isSectionAvailable(.snippets, for: offline))
    #expect(SettingsView.isSectionAvailable(.about, for: offline))
    #expect(!SettingsView.isSectionAvailable(.keys, for: offline))
    #expect(!SettingsView.isSectionAvailable(.netcatty, for: offline))
}
