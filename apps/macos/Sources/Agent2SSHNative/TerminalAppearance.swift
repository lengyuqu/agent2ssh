import AppKit
import GhosttyVt

/// Store the face's PostScript name. AppKit supplies the localized family
/// label for the picker, which can change with the user's language.
struct TerminalFont: Identifiable {
    let id: String
    let name: String

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query) || id.localizedStandardContains(query)
    }

    static func installed() -> [TerminalFont] {
        let manager = NSFontManager.shared
        var families: [String: NSFont] = [:]
        for id in manager.availableFonts where !id.hasPrefix(".") {
            guard let font = resolve(id, size: 13), let family = font.familyName,
                  !manager.traits(of: font).contains(.italicFontMask) else { continue }
            if let previous = families[family],
               abs(manager.weight(of: previous) - 5) <= abs(manager.weight(of: font) - 5) { continue }
            families[family] = font
        }
        return families.map { family, font in
            TerminalFont(id: font.fontName, name: manager.localizedName(forFamily: family, face: nil))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func resolve(_ id: String?, size: CGFloat) -> NSFont? {
        guard let id, !id.hasPrefix("."), let font = NSFont(name: id, size: size),
              font.fontName == id, font.isFixedPitch else { return nil }
        // Some fixed-pitch faces only cover symbols or use proportional Latin
        // glyphs. Verify their actual advances before putting them on a grid.
        let ascii = Array(" !0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz|".utf16)
        var glyphs = [CGGlyph](repeating: 0, count: ascii.count)
        guard CTFontGetGlyphsForCharacters(font, ascii, &glyphs, ascii.count) else { return nil }
        var advances = [CGSize](repeating: .zero, count: ascii.count)
        _ = CTFontGetAdvancesForGlyphs(font, .horizontal, glyphs, &advances, glyphs.count)
        let width = advances[0].width
        guard width > 0, advances.allSatisfy({ abs($0.width - width) < 0.01 }) else { return nil }
        return font
    }
}

/// All grid coordinates are in points, snapped once to the backing pixel
/// grid. Ghostty's pixel reports and mouse encoder use the same integer sizes.
struct TerminalMetrics: Equatable {
    let size: Int
    let fontID: String?
    let scale: CGFloat
    let regular: NSFont
    let bold: NSFont
    let italic: NSFont
    let boldItalic: NSFont
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let baseline: CGFloat

    init(size: Int, fontID: String? = nil, scale: CGFloat = 1) {
        self.size = AppearanceLimits.clampFontSize(size)
        self.fontID = fontID
        self.scale = max(1, scale)
        let points = CGFloat(self.size)
        let manager = NSFontManager.shared
        if let face = TerminalFont.resolve(fontID, size: points) {
            regular = face
            bold = manager.convert(face, toHaveTrait: .boldFontMask)
        } else {
            regular = NSFont.monospacedSystemFont(ofSize: points, weight: .regular)
            bold = NSFont.monospacedSystemFont(ofSize: points, weight: .bold)
        }
        italic = manager.convert(regular, toHaveTrait: .italicFontMask)
        boldItalic = manager.convert(bold, toHaveTrait: .italicFontMask)
        let advance = ("M" as NSString).size(withAttributes: [.font: regular]).width
        cellWidth = max(1, (advance * self.scale).rounded() / self.scale)
        let line = max(regular.ascender - regular.descender + regular.leading,
                       NSLayoutManager().defaultLineHeight(for: regular))
        cellHeight = ((line + 2) * self.scale).rounded(.up) / self.scale
        let center = (cellHeight + regular.ascender + regular.descender) / 2
        baseline = (center * self.scale).rounded() / self.scale
    }

    var pixelWidth: UInt32 { UInt32((cellWidth * scale).rounded()) }
    var pixelHeight: UInt32 { UInt32((cellHeight * scale).rounded()) }

    func face(style: GhosttyStyleFlags) -> NSFont {
        switch style & 3 {
        case 1: bold
        case 2: italic
        case 3: boldItalic
        default: regular
        }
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
        let target: NSColor = Self.relativeLuminance(bg) < 0.179 ? .white : .black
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

extension NSColor {
    convenience init(terminalRGB: GhosttyColorRgb) {
        self.init(paletteRGB: (terminalRGB.r, terminalRGB.g, terminalRGB.b))
    }
}
