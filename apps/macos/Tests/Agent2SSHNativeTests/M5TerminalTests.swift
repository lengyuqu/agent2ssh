import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@MainActor @Suite
struct M5TerminalLayoutTests {
    private let host = Host(name: "layout", host: "192.0.2.1")

    @Test func presetsProtectFocusAndTheFreeTree() throws {
        let tabs = TerminalTabs()
        tabs.viewport = CGSize(width: 900, height: 540)
        let first = tabs.insert(host)
        let second = try #require(tabs.split(host, direction: .right))
        let third = try #require(tabs.split(host, direction: .below))
        let tab = try #require(tabs.currentTab)
        guard case .split(let freeSplit) = tab.layout else { throw CocoaError(.coderInvalidValue) }
        freeSplit.fraction = 0.67
        let originalViews = tab.sessions.map(\.view)

        tabs.selectLayout(.grid, in: tab)
        #expect(tab.slots.map { $0?.id } == [first.id, second.id, third.id, nil])
        #expect(tab.active === third && third.visible)
        #expect(!tabs.canSplit(.right))
        #expect(tabs.assign(first, to: 2, in: tab))
        #expect(tab.slots.map { $0?.id } == [third.id, second.id, first.id, nil])

        tabs.selectLayout(.single, in: tab)
        #expect(tab.visibleSessions.map(\.id) == [first.id])
        #expect(tab.hiddenSessions.map(\.id) == [second.id, third.id])
        #expect(tabs.live.count == 3 && tabs.paneNeighbor(1) === first)
        #expect(!tabs.focusFromView(second))
        tabs.activate(second)
        #expect(second.visible && !first.visible)
        #expect(tab.slots.first?.map(\.id) == second.id)
        #expect(second.files === tab.active.files)

        tabs.selectLayout(nil, in: tab)
        #expect(tab.visibleSessions.map(\.id) == [first.id, second.id, third.id])
        #expect(zip(tab.sessions.map(\.view), originalViews).allSatisfy { $0.0 === $0.1 })
        #expect(tabs.current === second && second.visible)
        guard case .split(let restored) = tab.layout else { throw CocoaError(.coderInvalidValue) }
        #expect(restored === freeSplit && restored.fraction == 0.67)
        #expect(tabs.canSplit(.below))
    }

    @Test func movesOneViewBetweenTabsAndPutsAnExistingSessionBackWhenNeeded() throws {
        let tabs = TerminalTabs()
        let source = tabs.insert(host)
        let destination = tabs.insert(host)
        let tab = try #require(tabs.currentTab)
        let sourceTab = try #require(tabs.containing(source))
        let files = source.files
        tabs.selectLayout(.sideBySide, in: tab)
        tabs.displayed = false
        #expect(!tabs.assign(source, to: 1, in: tab))
        tabs.displayed = true
        #expect(tabs.assign(source, to: 1, in: tab))
        #expect(tabs.tabs.count == 1 && tabs.containing(source) === tab)
        #expect(sourceTab !== tab && source.files === files && !source.isClosed)
        #expect(tabs.current === source && source.visible && !destination.visible)
        #expect(tabs.assign(nil, to: 1, in: tab))
        #expect(!source.visible && !source.isClosed && tabs.current === destination)
        #expect(!tabs.assign(nil, to: 0, in: tab))
        tabs.remove(destination)
        #expect(tabs.current === source && source.visible && source.files === files)
        #expect(tab.slots.compactMap { $0 }.map(\.id) == [source.id])
        source.close()
        let replacement = tabs.insert(host, reopening: source)
        #expect(tabs.currentTab === tab && tabs.current === replacement)
        #expect(tab.slots.compactMap { $0 }.map(\.id) == [replacement.id])
        #expect(replacement !== source && replacement.title == source.title)
    }

    @Test func fixedGridKeepsAlignedDividersAndCompressesInSmallWindows() throws {
        let tabs = TerminalTabs()
        let first = tabs.insert(host)
        let tab = try #require(tabs.currentTab)
        tabs.viewport = CGSize(width: 200, height: 199)
        tabs.selectLayout(.grid, in: tab)
        #expect(tab.preset == nil && tabs.current === first)
        tabs.viewport = CGSize(width: 500, height: 350)
        tabs.selectLayout(.grid, in: tab)
        func place(_ size: CGSize) -> TerminalPlacement {
            var placement = TerminalPlacement()
            tab.displayLayout.place(in: CGRect(origin: .zero, size: size), slots: tab.slots, into: &placement)
            return placement
        }
        let initial = place(tabs.viewport)
        #expect(initial.panes.first?.slot == 0 && initial.emptySlots.map(\.id) == [1, 2, 3])
        #expect(initial.dividers.count == 3)
        try #require(initial.dividers.first { $0.split.direction == .right }).move(to: 320)
        let adjusted = place(tabs.viewport)
        #expect(adjusted.emptySlots[0].frame.minX == adjusted.emptySlots[2].frame.minX)
        #expect(adjusted.panes[0].frame.width == 320)
        tabs.selectLayout(.stacked, in: tab)
        #expect(place(tabs.viewport).emptySlots[0].frame.minY > 0)
        tabs.selectLayout(.grid, in: tab)
        #expect(place(tabs.viewport).panes[0].frame.width == 320)
        let narrow = CGSize(width: 98, height: 120)
        let compressed = place(narrow)
        #expect(tab.preset == .grid && tabs.current === first)
        #expect(compressed.dividers.allSatisfy { $0.length >= 0 && $0.limits.contains($0.position) })
        #expect(compressed.panes.map(\.frame).allSatisfy { CGRect(origin: .zero, size: narrow).contains($0) })
        #expect(compressed.emptySlots.allSatisfy { CGRect(origin: .zero, size: narrow).contains($0.frame) })
    }
}

@MainActor @Suite
struct M5TerminalAppearanceTests {
    @Test func matchesEachAppThemeAndKeepsTheOldSystemChoice() {
        let choices: [(AppearanceTheme, TerminalPalette)] = [
            (.light, .solarizedLight), (.dark, .githubDark), (.midnightOps, .midnightOps),
            (.dracula, .dracula), (.nord, .nord), (.solarizedLight, .solarizedLight)
        ]
        for (theme, palette) in choices {
            for dark in [false, true] {
                #expect(TerminalPalette.resolve(.app, systemIsDark: dark, appTheme: theme) == palette)
                #expect(TerminalPalette.resolve(.system, systemIsDark: dark, appTheme: theme) == (dark ? .dark : .light))
                #expect(TerminalPalette.resolve(.amber, systemIsDark: dark, appTheme: theme) == .amber)
            }
        }
        #expect(TerminalPalette.resolve(.app, systemIsDark: false) == .solarizedLight)
        #expect(TerminalPalette.resolve(.app, systemIsDark: true) == .githubDark)
        #expect(TerminalPalette.midnightOps.background == TerminalPalette.rgb(0x0a0f18))
        #expect(TerminalPalette.midnightOps.ansi.count == 16)
    }

    @Test func keepsVersionOnePreferencesAndPersistsEveryPointSize() throws {
        let suite = "m5-appearance-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"version":1,"language":"en","theme":"nord","terminalPalette":"system","terminalFontSize":15}"#.utf8),
                     forKey: "appearance")
        let prefs = AppearancePreferences(defaults: defaults)
        #expect(prefs.terminalPalette == .system && prefs.terminalFontSize == 15)
        prefs.setTerminalPalette(.app)
        for size in 11...32 {
            #expect(prefs.setTerminalFontSize(size) == size)
            let reloaded = AppearancePreferences(defaults: defaults)
            #expect(reloaded.terminalFontSize == size && reloaded.terminalPalette == .app)
            #expect(reloaded.language == .en && reloaded.palette(systemIsDark: false) == .nord)
        }
    }

    @Test func rendersTheLiveAndReplayPalettesWithoutLosingTextSelectionOrPreedit() throws {
        _ = NSApplication.shared
        let prefs = AppearancePreferences.shared
        let saved = (prefs.theme, prefs.terminalPalette, prefs.terminalFontID, prefs.terminalFontSize)
        defer {
            prefs.setTheme(saved.0)
            prefs.setTerminalPalette(saved.1)
            prefs.setTerminalFontID(saved.2)
            prefs.setTerminalFontSize(saved.3)
        }
        prefs.setTerminalPalette(.app)
        prefs.setTerminalFontID(nil)
        prefs.setTerminalFontSize(11)
        prefs.setTheme(.nord)
        let frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        let live = TerminalInputView(frame: frame)
        let replay = ReplayTerminalView(cols: 28, rows: 5)
        replay.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = live
        defer { window.contentView = nil; window.close() }
        live.layoutSubtreeIfNeeded()
        let text = Data("\u{1b}[31m中文 e\u{301} 🙂\u{1b}[0m\r\nplain text".utf8)
        live.feed(text)
        replay.feed(text)
        live.selectAll(nil)
        let selection = try #require(live.terminal.copySelection())
        #expect(selection.contains("中文 é 🙂"))
        let recorded = replay.visibleText
        let originalGrid = live.terminalDimensions
        live.setMarkedText("输入", selectedRange: NSRange(location: 0, length: 2),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let originalCandidateHeight = live.firstRect(forCharacterRange: live.markedRange(), actualRange: nil).height

        try checkBackground(live, .nord)
        try checkBackground(replay, .nord)
        prefs.setTheme(.midnightOps)
        try checkBackground(live, .midnightOps)
        try checkBackground(replay, .midnightOps)
        #expect(live.terminalDimensions == originalGrid)
        prefs.setTerminalFontSize(32)
        try checkBackground(live, .midnightOps)
        try checkBackground(replay, .midnightOps)
        #expect(live.terminalDimensions.cols < originalGrid.cols && live.terminalDimensions.rows < originalGrid.rows)
        #expect(live.terminal.copySelection() == selection)
        #expect(live.hasMarkedText())
        #expect(live.firstRect(forCharacterRange: live.markedRange(), actualRange: nil).height > originalCandidateHeight)
        #expect(replay.visibleText == recorded && replay.dimensions == (28, 5) && !replay.acceptsFirstResponder)
        prefs.setTerminalFontSize(11)
        #expect(live.terminalDimensions == originalGrid && live.terminal.copySelection() == selection)
    }

    private func checkBackground(_ view: NSView, _ expected: TerminalPalette) throws {
        let width = Int(view.bounds.width)
        let height = Int(view.bounds.height)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: image, flipped: view.isFlipped)
        view.draw(view.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let data = try #require(image.data).assumingMemoryBound(to: UInt8.self)
        let pixel = 4 * ((height / 2) * width + width - 3)
        #expect(data[pixel] == expected.background.r)
        #expect(data[pixel + 1] == expected.background.g)
        #expect(data[pixel + 2] == expected.background.b)
    }
}

@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["AGENT2SSH_M5_LAYOUT_ROOT"] != nil,
                           "Requires a temporary loopback OpenSSH and daemon profile"))
struct M5TerminalLayoutLiveTests {
    @Test func retainsRealShellsAcrossPresetsMovesAndFontChanges() async throws {
        let env = ProcessInfo.processInfo.environment
        let root = try #require(env["AGENT2SSH_M5_LAYOUT_ROOT"])
        try #require(root.hasPrefix("/private/tmp/a2s-m5-03-"))
        try #require(env["HOME"] == root + "/home")
        try #require(env["AGENT2SSH_CONFIG_DIR"] == root + "/profile")
        _ = NSApplication.shared
        let prefs = AppearancePreferences.shared
        let saved = (prefs.theme, prefs.terminalPalette, prefs.terminalFontSize)
        let workspace = Workspace()
        workspace.start()
        defer {
            workspace.stop()
            prefs.setTheme(saved.0)
            prefs.setTerminalPalette(saved.1)
            prefs.setTerminalFontSize(saved.2)
        }
        try await wait("fixture hosts") { workspace.available && workspace.hosts.count >= 2 }
        prefs.setTerminalPalette(.app)
        prefs.setTheme(.nord)
        prefs.setTerminalFontSize(11)

        workspace.openTerminal(for: "poc-b")
        let second = try #require(workspace.terminal)
        workspace.openTerminal(for: "poc", newTab: true)
        let first = try #require(workspace.terminal)
        let tab = try #require(workspace.tabs.currentTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: TerminalSplitView(
            tab: tab, workspace: workspace, layout: testLayoutPreferences()))
        window.contentView = hosting
        defer { window.contentView = nil; window.close() }
        try await wait("attached shells and laid-out first pane") {
            hosting.layoutSubtreeIfNeeded()
            return first.commandInputReady && second.commandInputReady && first.view.bounds.width > 900
        }

        let firstID = try #require(first.terminalId)
        let secondID = try #require(second.terminalId)
        let firstPID = try await shellPID(first, marker: "M5A", workspace: workspace)
        workspace.tabs.selectLayout(.sideBySide, in: tab)
        try #require(workspace.tabs.assign(second, to: 1, in: tab))
        try await wait("moved pane mounted at half width") {
            hosting.layoutSubtreeIfNeeded()
            return second.view.window === window && (450...600).contains(second.view.bounds.width)
        }
        let secondPID = try await shellPID(second, marker: "M5B", workspace: workspace)
        #expect(firstPID != secondPID && workspace.tabs.tabs.count == 1)

        workspace.tabs.selectLayout(.single, in: tab)
        try await wait("first pane parked") {
            hosting.layoutSubtreeIfNeeded()
            return first.view.window == nil && second.view.bounds.width > 900
        }
        #expect(first.isAttached && !first.visible)
        workspace.tabs.selectLayout(.stacked, in: tab)
        try await wait("stacked layout") {
            hosting.layoutSubtreeIfNeeded()
            return first.view.window === window && first.view.bounds.width > 900 && first.view.bounds.height < 300
        }
        prefs.setTheme(.midnightOps)
        prefs.setTerminalFontSize(32)
        workspace.tabs.selectLayout(.grid, in: tab)
        try await wait("four-pane layout") {
            hosting.layoutSubtreeIfNeeded()
            return first.view.bounds.width < 600 && first.view.bounds.height < 300
        }
        #expect(tab.slots.filter { $0 == nil }.count == 2)
        let files = first.files
        try #require(workspace.tabs.assign(first, to: 3, in: tab))
        try await wait("existing first shell moved to the bottom") {
            hosting.layoutSubtreeIfNeeded()
            let moved = first.view.convert(first.view.bounds, to: nil).midY
            let upper = second.view.convert(second.view.bounds, to: nil).midY
            return moved < upper
        }
        let movedFirstPID = try await shellPID(first, marker: "M5C", workspace: workspace)
        let movedSecondPID = try await shellPID(second, marker: "M5D", workspace: workspace)
        #expect(movedFirstPID == firstPID && movedSecondPID == secondPID)
        #expect(first.terminalId == firstID && second.terminalId == secondID && first.files === files)
        #expect(first.isAttached && second.isAttached)
        if let evidence = env["AGENT2SSH_M5_LAYOUT_EVIDENCE"] {
            let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: evidence))
        }
        print("M5-03 live PTYs: two stable terminal IDs and shell PIDs, stty matched at 11 and 32 pt")
    }

    private func wait(_ label: String, _ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !check() {
            guard ContinuousClock.now < deadline else { throw DaemonError(message: "Timed out: " + label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func shellPID(_ session: TerminalSession, marker: String, workspace: Workspace) async throws -> Int {
        workspace.selectTerminal(session)
        let size = session.view.terminalDimensions
        session.view.insertText("echo \(marker)$$; stty size\r",
                                replacementRange: NSRange(location: NSNotFound, length: 0))
        func lines() -> [String] {
            session.view.visibleText().split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func candidate() -> Int? {
            lines().lazy.filter { $0.hasPrefix(marker) }.compactMap { Int($0.dropFirst(marker.count)) }.first
        }
        try await wait("shell and grid \(marker)") {
            candidate() != nil && lines().contains("\(size.rows) \(size.cols)")
        }
        return try #require(candidate())
    }
}
