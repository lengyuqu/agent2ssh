import AppKit
import GhosttyVt

/// Font metrics for a terminal view, derived from the chosen point size.
/// Cell dimensions scale from the established 13 pt baseline (8 × 18) and are
/// recomputed whenever the appearance preference changes, so the grid, mouse
/// mapping, cursor and IME candidate rectangle all use the same numbers.
struct TerminalMetrics: Equatable {
    static let baselineSize = 13
    static let baselineCellWidth: CGFloat = 8
    static let baselineCellHeight: CGFloat = 18

    let size: Int
    let regular: NSFont
    let bold: NSFont
    let cellWidth: CGFloat
    let cellHeight: CGFloat

    init(size: Int) {
        let clamped = AppearanceLimits.clampFontSize(size)
        self.size = clamped
        regular = NSFont.monospacedSystemFont(ofSize: CGFloat(clamped), weight: .regular)
        bold = NSFont.monospacedSystemFont(ofSize: CGFloat(clamped), weight: .bold)
        let ratio = CGFloat(clamped) / CGFloat(Self.baselineSize)
        cellWidth = (Self.baselineCellWidth * ratio).rounded(.up)
        cellHeight = (Self.baselineCellHeight * ratio).rounded(.up)
    }

    func italic(_ base: NSFont) -> NSFont {
        NSFontManager.shared.convert(base, toHaveTrait: .italicFontMask)
    }
}

extension NSColor {
    convenience init(paletteRGB rgb: (r: UInt8, g: UInt8, b: UInt8), alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(rgb.r) / 255, green: CGFloat(rgb.g) / 255,
                  blue: CGFloat(rgb.b) / 255, alpha: alpha)
    }
}

extension TerminalPalette {
    var backgroundNSColor: NSColor { NSColor(paletteRGB: background) }
    var foregroundNSColor: NSColor { NSColor(paletteRGB: foreground) }
    var cursorNSColor: NSColor { NSColor(paletteRGB: cursor) }
    var selectionBackgroundNSColor: NSColor { NSColor(paletteRGB: selectionBackground) }
    var selectionForegroundNSColor: NSColor { NSColor(paletteRGB: selectionForeground) }

    var isHighContrast: Bool {
        self == .highContrastDark || self == .highContrastLight
    }

    /// Keeps explicit cell colors (ANSI, 256-color, true color) readable on the
    /// chosen background. Colors that already have enough contrast are left
    /// untouched; only unreadably low-contrast foregrounds are blended toward
    /// black or white. Display-only: never written back to the terminal.
    func adjustedForeground(_ color: NSColor, against background: NSColor) -> NSColor {
        let fg = color.usingColorSpace(.sRGB) ?? color
        let bg = background.usingColorSpace(.sRGB) ?? background
        let ratio = Self.contrast(fg, bg)
        let floor: CGFloat = isHighContrast ? 7.0 : 3.0
        guard ratio < floor else { return color }
        let target: NSColor = Self.relativeLuminance(bg) < 0.5 ? .white : .black
        return Self.blend(fg, toward: target, ratio: floor, background: bg)
    }

    private static func blend(_ start: NSColor, toward target: NSColor, ratio: CGFloat,
                              background: NSColor) -> NSColor {
        let source = start.usingColorSpace(.sRGB) ?? start
        let goal = target.usingColorSpace(.sRGB) ?? target
        var low: CGFloat = 0
        var high: CGFloat = 1
        var best = goal
        for _ in 0..<10 {
            let mid = (low + high) / 2
            let candidate = NSColor(
                srgbRed: source.redComponent + (goal.redComponent - source.redComponent) * mid,
                green: source.greenComponent + (goal.greenComponent - source.greenComponent) * mid,
                blue: source.blueComponent + (goal.blueComponent - source.blueComponent) * mid,
                alpha: source.alphaComponent)
            if contrast(candidate, background) >= ratio {
                best = candidate
                high = mid
            } else {
                low = mid
            }
        }
        return best
    }

    static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
        let la = relativeLuminance(a)
        let lb = relativeLuminance(b)
        let bright = max(la, lb)
        let dark = min(la, lb)
        return (bright + 0.05) / (dark + 0.05)
    }

    static func relativeLuminance(_ color: NSColor) -> CGFloat {
        func channel(_ value: CGFloat) -> CGFloat {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        return 0.2126 * channel(srgb.redComponent) + 0.7152 * channel(srgb.greenComponent)
            + 0.0722 * channel(srgb.blueComponent)
    }
}

extension TerminalPalette {
    var ghosttyBackground: GhosttyColorRgb { GhosttyColorRgb(r: background.r, g: background.g, b: background.b) }
    var ghosttyForeground: GhosttyColorRgb { GhosttyColorRgb(r: foreground.r, g: foreground.g, b: foreground.b) }
}
