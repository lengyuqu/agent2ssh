import AppKit
import SwiftUI
import Testing
@testable import Agent2SSHNative

@MainActor @Suite("M078-01 Theme presentation")
struct M07801ThemePresentationTests {
    private let presets: [AppearanceTheme] = [.midnightOps, .dracula, .nord, .solarizedLight]

    @Test func namedThemePreviewRendersItsCanvasAndSidebar() throws {
        for theme in presets {
            let palette = try #require(theme.appPalette)
            let preview = NativeThemePreview(theme: theme).frame(width: 320, height: 70)
            let image = try #require(ImageRenderer(content: preview).cgImage)
            // Sample explicit sRGB pixels. AppKit's bitmap colorAt can
            // otherwise convert through the display's generic RGB profile.
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            try expectPixel(context, x: 86, y: 8, matches: palette.sidebar)
            try expectPixel(context, x: 310, y: 8, matches: palette.canvas)
        }
    }

    @Test func increasedContrastStrengthensCustomDividersAndSecondaryLabels() throws {
        let environment = EnvironmentValues()
        for theme in presets {
            let palette = try #require(theme.appPalette)
            let standard = NativeThemePresentation(palette: palette, increasedContrast: false, reduceTransparency: false)
            let increased = NativeThemePresentation(palette: palette, increasedContrast: true, reduceTransparency: true)
            let canvas = standard.canvas.resolve(in: environment)
            let sidebar = NativeAppPalette.color(palette.sidebar).resolve(in: environment)
            #expect(increased.canvas.resolve(in: environment) == canvas)
            #expect(increased.accent.resolve(in: environment) == standard.accent.resolve(in: environment))
            #expect(increased.sidebarSelection.resolve(in: environment) == standard.sidebarSelection.resolve(in: environment))
            #expect(contrast(increased.line.resolve(in: environment), canvas) >
                    contrast(standard.line.resolve(in: environment), canvas))
            #expect(contrast(increased.sidebarLine.resolve(in: environment), sidebar) >
                    contrast(standard.sidebarLine.resolve(in: environment), sidebar))
            #expect(increased.muted.resolve(in: environment) != standard.muted.resolve(in: environment))
            #expect(increased.sidebarMuted.resolve(in: environment).opacity >
                    standard.sidebarMuted.resolve(in: environment).opacity)
        }
    }

    @Test func reducedTransparencyMakesBothSystemSidebarsOpaque() throws {
        var samples: [NSColor] = []
        for scheme in [ColorScheme.light, .dark] {
            let colors = NativeThemePresentation(palette: nil, increasedContrast: false, reduceTransparency: true)
            let sidebar = Rectangle().fill(colors.sidebar).frame(width: 20, height: 20)
                .environment(\.colorScheme, scheme)
            let bitmap = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: sidebar).cgImage))
            let sample = try #require(bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB))
            #expect(sample.alphaComponent == 1)
            samples.append(sample)
        }
        #expect(samples[0].redComponent > samples[1].redComponent)
    }

    @Test func themeForegroundKeepsQuaternaryControlFillsTranslucent() throws {
        for theme in presets {
            let colors = NativeThemePresentation(
                palette: theme.appPalette, increasedContrast: true, reduceTransparency: true
            )
            for (text, muted) in [(colors.text, colors.muted), (colors.sidebarText, colors.sidebarMuted)] {
                let fill = Rectangle().fill(.quaternary).frame(width: 12, height: 12)
                    .nativeThemeForeground(text, muted: muted)
                let bitmap = NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: fill).cgImage))
                let sample = try #require(bitmap.colorAt(x: 6, y: 6))
                #expect(sample.alphaComponent > 0 && sample.alphaComponent < 0.5)
            }
        }
    }

    private func expectPixel(_ context: CGContext, x: Int, y: Int, matches hex: UInt32) throws {
        try #require(context.width > x && context.height > y)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let offset = y * context.bytesPerRow + x * 4
        let expected = TerminalPalette.rgb(hex)
        for (i, channel) in [expected.r, expected.g, expected.b].enumerated() {
            let actual = Int(pixels[offset + i])
            #expect(abs(actual - Int(channel)) <= 2, "Channel \(i) at (\(x), \(y)): \(actual) vs \(channel)")
        }
        #expect(pixels[offset + 3] == 255)
    }

    private func contrast(_ first: Color.Resolved, _ second: Color.Resolved) -> Float {
        func luminance(_ color: Color.Resolved) -> Float {
            0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
        }
        let a = luminance(first)
        let b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}
