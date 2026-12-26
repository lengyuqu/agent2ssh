import AppKit
import SwiftUI

/// SwiftUI can keep an entire window's view tree alive when AppKit orders it
/// out, minimizes it, hides the app, or moves it to another Space.
struct OverviewWindowVisibility: NSViewRepresentable {
    let report: (Bool) -> Void

    func makeNSView(context: Context) -> Monitor {
        let view = Monitor()
        view.report = report
        return view
    }

    func updateNSView(_ nsView: Monitor, context: Context) {
        nsView.report = report
    }

    static func dismantleNSView(_ nsView: Monitor, coordinator: ()) {
        nsView.report = nil
        NotificationCenter.default.removeObserver(nsView)
    }

    final class Monitor: NSView {
        var report: ((Bool) -> Void)?
        private var last: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self)
            if let window {
                for event in [NSWindow.didChangeOcclusionStateNotification,
                              NSWindow.didMiniaturizeNotification,
                              NSWindow.didDeminiaturizeNotification] {
                    notifications.addObserver(self, selector: #selector(update), name: event, object: window)
                }
                for event in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    notifications.addObserver(self, selector: #selector(update), name: event, object: NSApp)
                }
            }
            Task { @MainActor [weak self] in self?.update() }
        }

        @objc private func update() {
            let visible = window.map {
                $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) && NSApp?.isHidden != true
            } ?? false
            guard visible != last else { return }
            last = visible
            report?(visible)
        }
    }
}
