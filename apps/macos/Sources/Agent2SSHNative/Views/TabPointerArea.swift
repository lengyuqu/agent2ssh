import AppKit
import SwiftUI

/// A plain SwiftUI Button tracks the mouse itself on macOS. Keep the button
/// for AX and keyboard access, and handle pointer tracking on its label only.
/// The close control and the context menu keep their normal event handling.
struct TabPointerArea: NSViewRepresentable {
    let tabID: UUID
    let strip: TerminalTabDrag
    let instance: UUID
    @Binding var hover: UUID?
    let select: () -> Void
    let move: (Data, UUID) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView(frame: .zero) }
    func updateNSView(_ view: TrackingView, context: Context) { view.area = self }

    final class TrackingView: NSView {
        var area: TabPointerArea?
        private var start: CGPoint?
        private var token: Data?

        override func hitTest(_ point: NSPoint) -> NSView? {
            if NSApp.currentEvent?.type == .rightMouseDown || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
                return nil
            }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
            token = nil
        }

        private func destination(_ event: NSEvent) -> UUID? {
            guard let window, let root = window.contentView, let area,
                  let parent = root.superview else { return nil }
            let point = parent.convert(event.locationInWindow, from: nil)
            guard let target = root.hitTest(point) as? TrackingView, let other = target.area,
                  other.strip === area.strip, other.instance == area.instance else { return nil }
            return other.tabID
        }

        override func mouseDragged(with event: NSEvent) {
            guard let area, let start else { return }
            let point = event.locationInWindow
            if token == nil {
                guard hypot(point.x - start.x, point.y - start.y) >= 5 else { return }
                token = area.strip.begin(area.tabID, instance: area.instance)
            }
            area.hover = destination(event)
        }

        override func mouseUp(with event: NSEvent) {
            guard let area, start != nil else { return }
            defer {
                start = nil
                token = nil
                area.hover = nil
                area.strip.cancel()
            }
            if let token {
                if let target = destination(event) { area.move(token, target) }
            } else if visibleRect.contains(convert(event.locationInWindow, from: nil)) {
                area.select()
            }
        }
    }
}
