import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@MainActor @Suite("Native app themes")
struct NativeAppThemeTests {
    private let presets: [AppearanceTheme] = [.midnightOps, .dracula, .nord, .solarizedLight]

    @Test func semanticLayersAreDistinctAndReadable() throws {
        let palettes = try presets.map { try #require($0.appPalette) }
        #expect(Set(palettes.map(\.canvas)).count == 4)
        #expect(Set(palettes.map(\.accent)).count == 4)
        for palette in palettes {
            #expect(Set([palette.canvas, palette.sidebar, palette.card]).count == 3)
            for surface in [palette.canvas, palette.card, palette.raised] {
                #expect(contrast(palette.text, surface) >= 4.5)
                #expect(contrast(palette.muted, surface) >= 4.5)
                #expect(contrast(palette.accent, surface) >= 4.5)
            }
            #expect(contrast(palette.sidebarText, palette.sidebar) >= 4.5)
            #expect(contrast(palette.sidebarText, palette.selection) >= 4.5)
            #expect(contrast(palette.sidebarAccent, palette.sidebar) >= 4.5)
        }
        #expect(AppearanceTheme.system.nsAppearance == nil)
        #expect(AppearanceTheme.light.appPalette == nil)
        #expect(AppearanceTheme.dark.appPalette == nil)
        #expect(AppearanceTheme.solarizedLight.nsAppearance?.name == .aqua)
        #expect(AppearanceTheme.nord.nsAppearance?.name == .darkAqua)
    }

    @Test func hierarchicalBadgeFillsRemainTranslucentOnEverySurface() throws {
        for theme in presets {
            let palette = try #require(theme.appPalette)
            for ink in [palette.text, palette.sidebarText] {
                let badge = Rectangle().fill(.quaternary).frame(width: 12, height: 12)
                    .nativeThemeForeground(NativeAppPalette.color(ink))
                let image = try #require(ImageRenderer(content: badge).cgImage)
                let sample = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 6, y: 6))
                #expect(sample.alphaComponent > 0)
                #expect(sample.alphaComponent < 0.5)
            }
        }
    }

    @Test func namedChoicesRoundTripIndependentOfTheTerminalAndLegacyPreference() throws {
        let storage = Storage()
        for theme in presets {
            let preference = AppearanceDocument(version: 1, language: .en, theme: theme,
                                                terminalPalette: .tokyoNight, terminalFontSize: 15)
            try storage.write(JSONEncoder().encode(preference))
            let restored = AppearancePreferences(storage: storage)
            #expect(restored.theme == theme)
            #expect(restored.terminalFontSize == 15)
            #expect(restored.palette(systemIsDark: false) == .tokyoNight)
            #expect(restored.palette(systemIsDark: true) == .tokyoNight)
        }
        for legacy in ["system", "light", "dark", "unknown"] {
            try storage.write(Data(#"{"version":1,"language":"en","theme":"\#(legacy)","terminalPalette":"nord","terminalFontSize":14}"#.utf8))
            let restored = AppearancePreferences(storage: storage)
            #expect(restored.theme == (AppearanceTheme(rawValue: legacy) ?? .system))
            #expect(restored.terminalPalette == .nord)
        }
    }

    @Test func rendersThemePreviewComparisonOffscreen() throws {
        let view = HStack(spacing: 12) {
            ForEach(presets) { theme in
                if let palette = theme.appPalette {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(theme.title).font(.callout.weight(.semibold)).foregroundStyle(.black)
                        NativeThemePreview(palette: palette).frame(width: 220, height: 84)
                    }
                }
            }
        }
        .padding(16)
        .background(.white)
        let renderer = ImageRenderer(content: view)
        renderer.isOpaque = true
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        #expect(image.width > 1_800)
        #expect(image.height > 210)
        if let path = ProcessInfo.processInfo.environment["AGENT2SSH_M4_THEME_EVIDENCE"] {
            let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ value: UInt32) -> Double {
            let rgb = TerminalPalette.rgb(value)
            func linear(_ sample: UInt8) -> Double {
                let value = Double(sample) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.r) + 0.7152 * linear(rgb.g) + 0.0722 * linear(rgb.b)
        }
        let a = luminance(first)
        let b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private final class Storage: AppearanceStorage {
        private var value: Data?
        func read() -> Data? { value }
        func write(_ data: Data) throws { value = data }
    }
}
