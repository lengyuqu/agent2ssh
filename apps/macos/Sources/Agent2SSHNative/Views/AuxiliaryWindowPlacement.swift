import AppKit

/// Stores window frames in screen coordinates, independently of the window's contents.
@MainActor
final class AuxiliaryWindowPlacement: NSObject {
    enum Kind: String, CaseIterable {
        case files, execution, playbooks, topology

        var preferenceKey: String { "agent2ssh.auxiliaryWindowFrame.\(rawValue)" }
    }

    private weak var window: NSWindow?
    private let key: String
    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private let visibleFrames: () -> [CGRect]
    private var savedFrame: CGRect?
    private var fullScreenTransition = false
    private var miniaturizing = false
    private var needsScreenRecovery = false

    init(window: NSWindow, kind: Kind, defaults: UserDefaults = .standard,
         notifications: NotificationCenter = .default,
         visibleFrames: @escaping () -> [CGRect] = { NSScreen.screens.map(\.visibleFrame) }) {
        self.window = window
        self.key = kind.preferenceKey
        self.defaults = defaults
        self.notifications = notifications
        self.visibleFrames = visibleFrames
        if let values = defaults.array(forKey: kind.preferenceKey) as? [Double], values.count == 4 {
            let frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
            if Self.isUsable(frame) { savedFrame = frame }
        }
        super.init()

        if let frame = Self.restoredFrame(savedFrame, fallback: window.frame,
                                          minimum: window.minSize, on: visibleFrames()) {
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }

        observe([NSWindow.didMoveNotification, NSWindow.didResizeNotification],
                action: #selector(saveFrame))
        observe([NSWindow.willEnterFullScreenNotification, NSWindow.willExitFullScreenNotification],
                action: #selector(beginFullScreenTransition))
        observe([NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification],
                action: #selector(finishFullScreenTransition))
        observe([NSWindow.willMiniaturizeNotification], action: #selector(beginMiniaturizing))
        observe([NSWindow.didDeminiaturizeNotification], action: #selector(finishMiniaturizing))
        notifications.addObserver(self, selector: #selector(screenParametersChanged),
                                  name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    deinit { notifications.removeObserver(self) }

    func close() {
        saveFrame()
        notifications.removeObserver(self)
    }

    private func observe(_ names: [Notification.Name], action: Selector) {
        for name in names {
            notifications.addObserver(self, selector: action, name: name, object: window)
        }
    }

    private var normalWindow: NSWindow? {
        guard let window, !fullScreenTransition, !miniaturizing,
              !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return nil }
        return window
    }

    @objc private func saveFrame(_ notification: Notification? = nil) {
        guard let frame = normalWindow?.frame, Self.isUsable(frame), frame != savedFrame,
              visibleFrames().contains(where: { Self.overlap(frame, $0) > 0 }) else { return }
        defaults.set([Double(frame.origin.x), Double(frame.origin.y),
                      Double(frame.size.width), Double(frame.size.height)], forKey: key)
        savedFrame = frame
    }

    @objc private func beginFullScreenTransition(_ notification: Notification) {
        saveFrame()
        fullScreenTransition = true
    }

    // Also called by the window delegate if AppKit cancels the transition.
    @objc func finishFullScreenTransition(_ notification: Notification? = nil) {
        fullScreenTransition = false
        recoverAfterScreenChange()
    }

    @objc private func beginMiniaturizing(_ notification: Notification) {
        saveFrame()
        miniaturizing = true
    }

    @objc private func finishMiniaturizing(_ notification: Notification) {
        miniaturizing = false
        recoverAfterScreenChange()
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        needsScreenRecovery = true
        recoverAfterScreenChange()
    }

    private func recoverAfterScreenChange() {
        guard needsScreenRecovery, let window = normalWindow,
              let frame = Self.restoredFrame(window.frame, fallback: window.frame,
                                             minimum: window.minSize, on: visibleFrames()) else { return }
        needsScreenRecovery = false
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    static func restoredFrame(_ saved: CGRect?, fallback: CGRect, minimum: CGSize,
                              on visibleFrames: [CGRect]) -> CGRect? {
        let screens = visibleFrames.filter(isUsable)
        guard let primary = screens.first else { return nil }
        let saved = saved.flatMap { isUsable($0) ? $0 : nil }
        let frame = saved ?? fallback
        guard isUsable(frame) else { return nil }

        // Use the screen with the most of the original window. The primary
        // screen is the fallback when the original display is gone.
        let bestScreen = saved.flatMap { saved in
            screens.max { overlap(saved, $0) < overlap(saved, $1) }
        }
        let overlappingScreen = bestScreen.flatMap { overlap(frame, $0) > 0 ? $0 : nil }
        let screen = overlappingScreen ?? primary
        let width = max(minimum.width, min(frame.width, screen.width))
        let height = max(minimum.height, min(frame.height, screen.height))
        let x = overlappingScreen == nil ? screen.midX - width / 2 : frame.minX
        let y = overlappingScreen == nil ? screen.midY - height / 2 : frame.minY

        // If the minimum is larger than the screen, keep the top left
        // reachable, including the window controls and title bar.
        return CGRect(x: max(screen.minX, min(x, screen.maxX - width)),
                      y: min(screen.maxY - height, max(y, screen.minY)),
                      width: width, height: height)
    }

    private static func isUsable(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.width > 0
            && frame.size.height.isFinite && frame.size.height > 0
            && frame.maxX.isFinite && frame.maxY.isFinite
    }

    private static func overlap(_ frame: CGRect, _ screen: CGRect) -> CGFloat {
        let intersection = frame.intersection(screen)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }
}
