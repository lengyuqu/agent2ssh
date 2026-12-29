import SwiftUI

enum ChromeMetrics {
    // Use one traffic-light row across layout modes so switching modes
    // leaves window controls, tabs and tools on the same baseline.
    static let titleBarHeight: CGFloat = 30
    static let windowButtonsWidth: CGFloat = 66
    static let toolbarControl: CGFloat = 24
    static let footerControl: CGFloat = 18
    static let countLimit = 99

    static func displayedCount(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > countLimit ? "\(countLimit)+" : count.formatted()
    }
}

struct ChromeSymbol: View {
    let name: String
    var size: CGFloat = 13
    var weight: Font.Weight = .medium

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size, weight: weight))
            .frame(width: size + 2)
            .accessibilityHidden(true)
    }
}

struct ChromeButtonStyle: ButtonStyle {
    var selected = false
    var cornerRadius: CGFloat = 5

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(ChromeInteraction(
                selected: selected, pressed: configuration.isPressed, cornerRadius: cornerRadius
            ))
    }
}

struct ChromeInteraction: ViewModifier {
    let selected: Bool
    let pressed: Bool
    let cornerRadius: CGFloat
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    init(selected: Bool = false, pressed: Bool = false, cornerRadius: CGFloat = 5) {
        self.selected = selected
        self.pressed = pressed
        self.cornerRadius = cornerRadius
    }

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        content
            .background {
                if selected {
                    shape.fill(NativeAppColors.selected(fallback: .accentColor.opacity(0.16)))
                }
            }
            .overlay {
                if enabled && (pressed || hovered) {
                    shape.fill(.primary.opacity(pressed ? 0.17 : 0.08))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if selected {
                    shape.strokeBorder(NativeAppColors.accent.opacity(0.6))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovered = $0 }
    }
}
