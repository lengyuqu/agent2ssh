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

/// Shared by the window, sidebar and Appearance preview.
struct NativeThemePresentation {
    let palette: NativeAppPalette?
    let increasedContrast: Bool
    let reduceTransparency: Bool

    var canvas: Color { color(\.canvas, fallback: Color(nsColor: .windowBackgroundColor)) }
    var card: Color { color(\.card, fallback: .primary.opacity(0.035)) }
    var text: Color { color(\.text, fallback: .primary) }
    var muted: Color {
        if increasedContrast { return text.opacity(0.92) }
        return color(\.muted, fallback: .secondary)
    }
    var accent: Color { color(\.accent, fallback: .accentColor) }
    var sidebarText: Color { color(\.sidebarText, fallback: .primary) }
    var sidebarMuted: Color {
        if increasedContrast { return sidebarText.opacity(0.92) }
        return palette == nil ? .secondary : sidebarText.opacity(0.80)
    }
    var sidebarAccent: Color { color(\.sidebarAccent, fallback: .accentColor) }
    var sidebarSelection: Color {
        color(\.selection, fallback: Color(nsColor: Self.systemSelection(increasedContrast: increasedContrast)))
    }

    var sidebar: AnyShapeStyle {
        if let palette { return AnyShapeStyle(NativeAppPalette.color(palette.sidebar)) }
        if reduceTransparency || increasedContrast {
            return AnyShapeStyle(OpaqueSystemColor(color: Color(nsColor: .underPageBackgroundColor)))
        }
        return AnyShapeStyle(.bar)
    }

    var sidebarLine: Color {
        Color(nsColor: Self.lineColor(palette, increasedContrast: increasedContrast, sidebar: true))
    }

    var line: Color {
        Color(nsColor: Self.lineColor(palette, increasedContrast: increasedContrast))
    }

    static func systemSelection(increasedContrast: Bool) -> NSColor {
        NSColor.controlAccentColor.withAlphaComponent(increasedContrast ? 0.28 : 0.16)
    }

    static func lineColor(
        _ palette: NativeAppPalette?,
        increasedContrast: Bool,
        sidebar: Bool = false
    ) -> NSColor {
        guard let palette else {
            return increasedContrast ? NSColor.labelColor.withAlphaComponent(0.55) : .separatorColor
        }
        let line = NativeAppPalette.nativeColor(palette.line)
        let text = NativeAppPalette.nativeColor(sidebar ? palette.sidebarText : palette.text)
        return line.blended(withFraction: increasedContrast ? 0.48 : 0.14, of: text) ?? line
    }

    func color(_ field: KeyPath<NativeAppPalette, UInt32>, fallback: Color) -> Color {
        palette.map { NativeAppPalette.color($0[keyPath: field]) } ?? fallback
    }
}

@MainActor
enum NativeAppColors {
    static var palette: NativeAppPalette? { AppearancePreferences.shared.theme.appPalette }

    static var chrome: AnyShapeStyle {
        palette.map { AnyShapeStyle(NativeAppPalette.color($0.card)) }
            ?? AnyShapeStyle(NativeOpaqueMaterial(floating: false))
    }

    static var canvas: Color { color(\.canvas, fallback: Color(nsColor: .windowBackgroundColor)) }
    static var card: Color { color(\.card, fallback: .primary.opacity(0.035)) }
    static var floating: AnyShapeStyle {
        palette.map { AnyShapeStyle(NativeAppPalette.color($0.raised)) }
            ?? AnyShapeStyle(NativeOpaqueMaterial(floating: true))
    }
    static var raised: Color { color(\.raised, fallback: Color(nsColor: .windowBackgroundColor)) }
    static var line: Color {
        let palette = palette
        return Color(nsColor: NSColor(name: nil) { appearance in
            NativeThemePresentation.lineColor(palette, increasedContrast: appearance.nativeIncreasedContrast)
        })
    }
    static var accent: Color { color(\.accent, fallback: .accentColor) }
    static var sidebarAccent: Color { color(\.sidebarAccent, fallback: .accentColor) }
    static var sidebarSelection: Color {
        color(\.selection, fallback: Color(nsColor: NSColor(name: nil) { appearance in
            NativeThemePresentation.systemSelection(increasedContrast: appearance.nativeIncreasedContrast)
        }))
    }
    static func selected(fallback: Color) -> Color {
        palette.map { NativeAppPalette.color($0.accent).opacity(0.19) } ?? fallback
    }

    static func color(_ field: KeyPath<NativeAppPalette, UInt32>, fallback: Color) -> Color {
        palette.map { NativeAppPalette.color($0[keyPath: field]) } ?? fallback
    }
}

private extension NSAppearance {
    var nativeIncreasedContrast: Bool {
        let match = bestMatch(from: [
            .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua, .aqua, .darkAqua,
        ])
        return match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
    }
}

// Some SDKs resolve underPageBackgroundColor with partial alpha. Preserve
// the current light/dark system color, then enforce the accessibility setting.
private struct OpaqueSystemColor: ShapeStyle {
    let color: Color

    func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        var resolved = color.resolve(in: environment)
        resolved.opacity = 1
        return resolved
    }
}

private struct NativeOpaqueMaterial: ShapeStyle {
    let floating: Bool

    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        if environment.accessibilityReduceTransparency {
            let color = Color(nsColor: floating ? .windowBackgroundColor : .underPageBackgroundColor)
            return AnyShapeStyle(OpaqueSystemColor(color: color))
        }
        return floating ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.bar)
    }
}

private struct NativeThemeRoot: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let palette = NativeAppColors.palette
        let colors = NativeThemePresentation(
            palette: palette, increasedContrast: contrast == .increased, reduceTransparency: reduceTransparency
        )
        content
            .nativeThemeForeground(colors.text, muted: colors.muted)
            .backgroundStyle(colors.canvas)
            .tint(palette.map { NativeAppPalette.color($0.accent) })
            .background(colors.canvas)
            .background(NativeThemeWindowColor(color: palette.map { NativeAppPalette.nativeColor($0.canvas) }))
    }
}

private struct NativeThemeSidebar: ViewModifier {
    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let palette = NativeAppColors.palette
        let colors = NativeThemePresentation(
            palette: palette, increasedContrast: contrast == .increased, reduceTransparency: reduceTransparency
        )
        content
            .nativeThemeForeground(colors.sidebarText, muted: colors.sidebarMuted)
            .tint(palette.map { NativeAppPalette.color($0.sidebarAccent) })
            .environment(\.colorScheme, palette == nil ? inheritedScheme : .dark)
            .background(colors.sidebar)
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(colors.sidebarLine)
                    .frame(width: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

extension View {
    func nativeThemeForeground(_ text: Color) -> some View { foregroundStyle(text) }

    func nativeThemeForeground(_ text: Color, muted: Color) -> some View {
        // Tertiary and quaternary are also used as control fills.
        foregroundStyle(text, muted, text.opacity(0.32))
    }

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

/// The picker draws the same semantic surfaces used by the workbench.
struct NativeThemePreview: View {
    private let theme: AppearanceTheme
    private let palette: NativeAppPalette?
    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let density = LayoutDensity.compact

    init(theme: AppearanceTheme) {
        self.theme = theme
        palette = theme.appPalette
    }

    init(palette: NativeAppPalette) {
        theme = palette == .solarizedLight ? .light : .dark
        self.palette = palette
    }

    var body: some View {
        let colors = NativeThemePresentation(
            palette: palette, increasedContrast: contrast == .increased, reduceTransparency: reduceTransparency
        )
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Label(L("侧栏"), systemImage: "sidebar.left")
                    .foregroundStyle(colors.sidebarMuted)
                Label(L("已选中"), systemImage: "checkmark")
                    .foregroundStyle(colors.sidebarText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                    .background(colors.sidebarSelection, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(8)
            .frame(width: 112)
            .frame(maxHeight: .infinity, alignment: .center)
            .background(colors.sidebar)
            .overlay(alignment: .trailing) {
                Rectangle().fill(colors.sidebarLine).frame(width: 1)
            }
            .environment(\.colorScheme, colors.palette == nil ? previewScheme : .dark)

            VStack(alignment: .leading, spacing: 4) {
                Text(L("主区")).foregroundStyle(colors.text)
                HStack(spacing: 8) {
                    Text(L("次要文字")).foregroundStyle(colors.muted)
                    Spacer(minLength: 4)
                    ViewThatFits(in: .horizontal) {
                        Label(L("强调色"), systemImage: "circle.fill")
                            .foregroundStyle(colors.text)
                            .labelStyle(AccentPreviewLabelStyle(accent: colors.accent))
                            .fixedSize()
                        Image(systemName: "circle.fill")
                            .foregroundStyle(colors.accent)
                            .accessibilityLabel(L("强调色"))
                    }
                }
                .padding(4)
                .background(colors.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .font(.system(size: density.fontSize))
        .background(colors.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(colors.line))
        .environment(\.colorScheme, previewScheme)
    }

    private var previewScheme: ColorScheme {
        switch theme {
        case .system: inheritedScheme
        case .light, .solarizedLight: .light
        case .dark, .midnightOps, .dracula, .nord: .dark
        }
    }
}

private struct AccentPreviewLabelStyle: LabelStyle {
    let accent: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(accent)
            configuration.title
        }
    }
}
