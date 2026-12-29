import AppKit
import Testing
@testable import Agent2SSHNative

@Suite @MainActor
struct M07702WindowPlacementTests {
    private let primary = CGRect(x: 0, y: 30, width: 1440, height: 870)
    private let left = CGRect(x: -1200, y: 80, width: 1200, height: 740)
    private let below = CGRect(x: 0, y: -760, width: 1000, height: 760)
    private let fallback = CGRect(x: 0, y: 0, width: 800, height: 600)

    @Test func keepsNegativeOriginsAndUsesTheDisplayWithMostOverlap() {
        let onLeft = CGRect(x: -1070, y: 100, width: 800, height: 600)
        let onBelow = CGRect(x: 50, y: -700, width: 800, height: 600)
        let straddling = CGRect(x: -500, y: 100, width: 800, height: 500)
        let screens = [primary, left, below]

        #expect(AuxiliaryWindowPlacement.restoredFrame(onLeft, fallback: fallback, minimum: .zero,
                                                       on: screens) == onLeft)
        #expect(AuxiliaryWindowPlacement.restoredFrame(onBelow, fallback: fallback, minimum: .zero,
                                                       on: screens) == onBelow)
        #expect(AuxiliaryWindowPlacement.restoredFrame(straddling, fallback: fallback, minimum: .zero,
                                                       on: screens) == CGRect(x: -800, y: 100, width: 800, height: 500))
    }

    @Test func recoversMissingDisplaysAndMalformedFrames() {
        let detached = CGRect(x: -2200, y: -1200, width: 1000, height: 570)
        let malformed = [
            CGRect(x: CGFloat.infinity, y: 0, width: 800, height: 600),
            CGRect(x: 0, y: 0, width: -CGFloat.infinity, height: 600),
            CGRect(x: 0, y: 0, width: -800, height: 600),
            CGRect(x: 0, y: 0, width: 0, height: 600)
        ]

        #expect(AuxiliaryWindowPlacement.restoredFrame(detached, fallback: fallback, minimum: .zero,
                                                       on: [primary]) == CGRect(x: 220, y: 180, width: 1000, height: 570))
        for frame in malformed {
            #expect(AuxiliaryWindowPlacement.restoredFrame(frame, fallback: fallback, minimum: .zero,
                                                           on: [primary]) == CGRect(x: 320, y: 165, width: 800, height: 600))
        }
        #expect(AuxiliaryWindowPlacement.restoredFrame(detached, fallback: fallback, minimum: .zero,
                                                       on: []) == nil)
    }

    @Test func fitsTheVisibleFrameAndKeepsControlsReachableWhenTheMinimumExceedsIt() {
        let oversized = CGRect(x: -70, y: -100, width: 1800, height: 1000)
        let tiny = CGRect(x: -640, y: 20, width: 640, height: 400)
        let minimum = CGSize(width: 820, height: 470)

        #expect(AuxiliaryWindowPlacement.restoredFrame(oversized, fallback: fallback, minimum: minimum,
                                                       on: [primary]) == primary)
        #expect(AuxiliaryWindowPlacement.restoredFrame(nil, fallback: fallback, minimum: minimum,
                                                       on: [tiny]) == CGRect(x: -640, y: -50, width: 820, height: 470))
    }

    @Test func windowFramesAreRememberedByKindAndRestoreWithoutReplacingTheDelegate() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first?.visibleFrame)
        let suite = "M07702.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = NotificationCenter()
        let kinds = AuxiliaryWindowPlacement.Kind.allCases

        let expected = screen.insetBy(dx: (screen.width / 4).rounded(), dy: (screen.height / 4).rounded())
        for (offset, kind) in kinds.enumerated() {
            let window = makeWindow()
            let delegate = PlacementTestDelegate()
            window.delegate = delegate
            let placement = AuxiliaryWindowPlacement(window: window, kind: kind, defaults: defaults,
                                                     notifications: notifications, visibleFrames: { [screen] })
            let frame = expected.offsetBy(dx: CGFloat(offset * 12), dy: 0)
            window.setFrame(frame, display: false)
            #expect(window.delegate === delegate)
            notifications.post(name: NSWindow.didResizeNotification, object: window)
            #expect(defaults.array(forKey: kind.preferenceKey) as? [Double] == numbers(window.frame))
            placement.close()
            window.close()
        }

        #expect(Set(defaults.persistentDomain(forName: suite)?.keys.map { $0 } ?? []) == Set(kinds.map(\.preferenceKey)))
        for (offset, kind) in kinds.enumerated() {
            let window = makeWindow()
            let placement = AuxiliaryWindowPlacement(window: window, kind: kind, defaults: defaults,
                                                     notifications: notifications, visibleFrames: { [screen] })
            #expect(window.frame == expected.offsetBy(dx: CGFloat(offset * 12), dy: 0))
            placement.close()
            window.close()
        }
    }

    @Test func ignoresPresentationFramesAndDefersRecoveryUntilTheWindowIsNormal() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first?.visibleFrame)
        let suite = "M07702.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = NotificationCenter()
        let window = makeWindow()
        defer { window.close() }
        var screens = [screen]
        let kind = AuxiliaryWindowPlacement.Kind.topology
        let placement = AuxiliaryWindowPlacement(window: window, kind: kind, defaults: defaults,
                                                 notifications: notifications, visibleFrames: { screens })
        let normal = window.frame

        notifications.post(name: NSWindow.willEnterFullScreenNotification, object: window)
        window.setFrame(screen, display: false)
        notifications.post(name: NSWindow.didResizeNotification, object: window)
        #expect(defaults.array(forKey: kind.preferenceKey) as? [Double] == numbers(normal))

        window.setFrame(normal, display: false)
        placement.finishFullScreenTransition() // AppKit's delegate callback for cancellation.
        let moved = normal.offsetBy(dx: 20, dy: 0)
        window.setFrame(moved, display: false)
        notifications.post(name: NSWindow.didMoveNotification, object: window)
        #expect(defaults.array(forKey: kind.preferenceKey) as? [Double] == numbers(moved))

        notifications.post(name: NSWindow.willMiniaturizeNotification, object: window)
        screens = [screen.insetBy(dx: (screen.width / 6).rounded(), dy: (screen.height / 6).rounded())]
        window.setFrame(screen, display: false)
        notifications.post(name: NSWindow.didMoveNotification, object: window)
        notifications.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(window.frame == screen)
        #expect(defaults.array(forKey: kind.preferenceKey) as? [Double] == numbers(moved))

        notifications.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        #expect(window.frame == screens.first)
        placement.close()
        #expect(defaults.array(forKey: kind.preferenceKey) as? [Double] == numbers(window.frame))
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: fallback, styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = CGSize(width: 300, height: 200)
        window.isReleasedWhenClosed = false
        return window
    }

    private func numbers(_ frame: CGRect) -> [Double] {
        [Double(frame.origin.x), Double(frame.origin.y), Double(frame.width), Double(frame.height)]
    }
}

@MainActor
private final class PlacementTestDelegate: NSObject, NSWindowDelegate {}
