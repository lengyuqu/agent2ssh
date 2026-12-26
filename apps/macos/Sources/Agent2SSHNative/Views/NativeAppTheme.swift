import AppKit
import SwiftUI

/// Interface colors taken from the corresponding semantic layers of src/index.css.
struct NativeAppPalette: Equatable, Sendable {
    let canvas: UInt32
    let sidebar: UInt32
    let card: UInt32
    let raised: UInt32
    let line: UInt32
    let text: UInt32
    let muted: UInt32
    let sidebarText: UInt32
    let accent: UInt32
    let sidebarAccent: UInt32
    let selection: UInt32

    static let midnightOps = Self(canvas: 0x0e1420, sidebar: 0x0a0f18, card: 0x131a28,
                                  raised: 0x1a2334, line: 0x33405a, text: 0xe6edf3,
                                  muted: 0xa3afc0, sidebarText: 0xe6edf3, accent: 0x2dd4bf,
                                  sidebarAccent: 0x2dd4bf, selection: 0x254148)
    static let dracula = Self(canvas: 0x272936, sidebar: 0x21222c, card: 0x303241,
                              raised: 0x363848, line: 0x4a4d63, text: 0xf8f8f2,
                              muted: 0xb5b9d1, sidebarText: 0xf8f8f2, accent: 0xbd93f9,
                              sidebarAccent: 0xbd93f9, selection: 0x4b3f66)
    static let nord = Self(canvas: 0x2b313c, sidebar: 0x252b35, card: 0x343b49,
                           raised: 0x3b4252, line: 0x485366, text: 0xe5e9f0,
                           muted: 0xb2bdcf, sidebarText: 0xd8dee9, accent: 0x88c0d0,
                           sidebarAccent: 0x88c0d0, selection: 0x42576a)
    static let solarizedLight = Self(canvas: 0xf4eedc, sidebar: 0x0b3540, card: 0xfff8e7,
                                     raised: 0xfff8e7, line: 0xd9cfb7, text: 0x354b52,
                                     muted: 0x52676d, sidebarText: 0xd5e2e0, accent: 0x236896,
                                     sidebarAccent: 0x87cfc1, selection: 0x265460)

    static func color(_ hex: UInt32) -> Color {
        Color(nsColor: nativeColor(hex))
    }

    static func nativeColor(_ hex: UInt32) -> NSColor {
        let rgb = TerminalPalette.rgb(hex)
        return NSColor(srgbRed: Double(rgb.r) / 255, green: Double(rgb.g) / 255,
                       blue: Double(rgb.b) / 255, alpha: 1)
    }
}

extension AppearanceTheme {
    var appPalette: NativeAppPalette? {
        switch self {
        case .system, .light, .dark: nil
        case .midnightOps: .midnightOps
        case .dracula: .dracula
        case .nord: .nord
        case .solarizedLight: .solarizedLight
        }
    }
}

@MainActor
enum NativeAppColors {
    static var palette: NativeAppPalette? { AppearancePreferences.shared.theme.appPalette }

    static var chrome: AnyShapeStyle {
        palette.map { AnyShapeStyle(NativeAppPalette.color($0.card)) } ?? AnyShapeStyle(.bar)
    }

    static var canvas: Color { color(\.canvas, fallback: Color(nsColor: .windowBackgroundColor)) }
    static var card: Color { color(\.card, fallback: .primary.opacity(0.035)) }
    static var floating: AnyShapeStyle {
        palette.map { AnyShapeStyle(NativeAppPalette.color($0.raised)) } ?? AnyShapeStyle(.regularMaterial)
    }
    static var raised: Color { color(\.raised, fallback: Color(nsColor: .windowBackgroundColor)) }
    static var line: Color { color(\.line, fallback: .primary.opacity(0.08)) }
    static var accent: Color { color(\.accent, fallback: .accentColor) }
    static var sidebarAccent: Color { color(\.sidebarAccent, fallback: .accentColor) }
    static var sidebarSelection: Color { color(\.selection, fallback: .accentColor.opacity(0.16)) }
    static func selected(fallback: Color) -> Color {
        palette.map { NativeAppPalette.color($0.accent).opacity(0.19) } ?? fallback
    }

    static func color(_ field: KeyPath<NativeAppPalette, UInt32>, fallback: Color) -> Color {
        palette.map { NativeAppPalette.color($0[keyPath: field]) } ?? fallback
    }
}

private struct NativeThemeRoot: ViewModifier {
    func body(content: Content) -> some View {
        let palette = NativeAppColors.palette
        let canvas = NativeAppColors.canvas
        let foreground = palette.map { NativeAppPalette.color($0.text) } ?? Color.primary
        content
            .nativeThemeForeground(foreground)
            .backgroundStyle(canvas)
            .tint(palette.map { NativeAppPalette.color($0.accent) })
            .background(canvas)
            .background(NativeThemeWindowColor(color: palette.map { NativeAppPalette.nativeColor($0.canvas) }))
    }
}

private struct NativeThemeSidebar: ViewModifier {
    @Environment(\.colorScheme) private var inheritedScheme

    func body(content: Content) -> some View {
        let palette = NativeAppColors.palette
        let text = palette.map { NativeAppPalette.color($0.sidebarText) } ?? Color.primary
        content
            .nativeThemeForeground(text)
            .tint(palette.map { NativeAppPalette.color($0.sidebarAccent) })
            .environment(\.colorScheme, palette == nil ? inheritedScheme : .dark)
            .background(palette.map { AnyShapeStyle(NativeAppPalette.color($0.sidebar)) } ?? AnyShapeStyle(.bar))
    }
}

extension View {
    // SwiftUI also resolves quaternary fills through this hierarchy. An
    // opaque last style turns badges and text fields into solid blocks.
    func nativeThemeForeground(_ text: Color) -> some View { foregroundStyle(text) }

    func nativeAppTheme() -> some View { modifier(NativeThemeRoot()) }
    func nativeSidebarTheme() -> some View { modifier(NativeThemeSidebar()) }
}

private struct NativeThemeWindowColor: NSViewRepresentable {
    let color: NSColor?

    func makeNSView(context: Context) -> Surface {
        let surface = Surface()
        surface.color = color
        return surface
    }

    func updateNSView(_ nsView: Surface, context: Context) {
        nsView.color = color
    }

    final class Surface: NSView {
        var color: NSColor? {
            didSet { if oldValue != color { apply() } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        private func apply() {
            window?.backgroundColor = color ?? .windowBackgroundColor
        }
    }
}

/// The picker renders the same canvas, sidebar, card and selection used in the app.
struct NativeThemePreview: View {
    let palette: NativeAppPalette

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                bar(palette.sidebarText, width: 38)
                RoundedRectangle(cornerRadius: 3)
                    .fill(NativeAppPalette.color(palette.selection))
                    .frame(width: 54, height: 12)
                    .overlay(alignment: .leading) {
                        bar(palette.sidebarAccent, width: 22).padding(.leading, 5)
                    }
                bar(palette.sidebarText, width: 28)
            }
            .padding(9)
            .frame(maxHeight: .infinity)
            .background(NativeAppPalette.color(palette.sidebar))
            VStack(alignment: .leading, spacing: 6) {
                bar(palette.text, width: 48)
                HStack {
                    bar(palette.muted, width: 38)
                    Spacer(minLength: 4)
                    bar(palette.accent, width: 18)
                }
                .padding(7)
                .background(NativeAppPalette.color(palette.card), in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(NativeAppPalette.color(palette.line)))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(9)
            .background(NativeAppPalette.color(palette.canvas))
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func bar(_ color: UInt32, width: CGFloat) -> some View {
        Capsule().fill(NativeAppPalette.color(color)).frame(width: width, height: 3)
    }
}
