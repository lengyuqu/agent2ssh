import AppKit

enum TerminalZoomAction {
    case increase
    case decrease
    case reset

    init?(keyEvent event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let modifiers = event.modifierFlags.intersection(NativeKeyboardInput.editingModifiers)
        switch (event.charactersIgnoringModifiers, modifiers) {
        case ("+", .command), ("+", [.command, .shift]), ("=", .command):
            self = .increase
        case ("-", .command), ("−", .command):
            self = .decrease
        case ("0", .command):
            self = .reset
        default:
            return nil
        }
    }
}

struct TerminalMagnification {
    // AppKit reports cumulative magnification. Each 8 percentage points of
    // movement adjusts the font by one point, preserving any partial step.
    private static let magnificationPerPoint: CGFloat = 0.08
    private var previous: CGFloat?
    private var remainder: CGFloat = 0

    mutating func fontSize(for value: CGFloat, state: NSGestureRecognizer.State, currentSize: Int) -> Int? {
        switch state {
        case .began:
            previous = 0
            remainder = 0
        case .changed, .ended:
            break
        default:
            self = Self()
            return nil
        }

        defer { if state == .ended { self = Self() } }
        guard let previous, value.isFinite else { return nil }
        self.previous = value
        let limits = AppearanceLimits.fontSizes
        let offset = remainder + (value - previous) / Self.magnificationPerPoint
        // Drop overshoot so reversing at a limit takes one ordinary step.
        let bounded = min(CGFloat(limits.upperBound - currentSize),
                          max(CGFloat(limits.lowerBound - currentSize), offset))
        let step = Int(bounded)
        remainder = bounded - CGFloat(step)
        guard step != 0 else { return nil }
        return currentSize + step
    }
}
