import AppKit
import GhosttyVt

/// Shared by the interactive terminal, replay, settings sample and command
/// image. Ghostty owns grapheme boundaries and column spans. Core Text shapes
/// one complete grapheme with the installed font's fallback cascade.
struct TerminalRenderer {
    let metrics: TerminalMetrics
    let palette: TerminalPalette
    let origin: NSPoint

    func box(x: Int, y: Int) -> NSRect {
        NSRect(x: origin.x + CGFloat(x) * metrics.cellWidth,
               y: origin.y + CGFloat(y) * metrics.cellHeight,
               width: metrics.cellWidth, height: metrics.cellHeight)
    }

    func draw(_ frame: TerminalFrame, in damage: NSRect, highlights: [CompiledHighlightRule] = []) {
        let background = palette.backgroundNSColor
        let foreground = palette.foregroundNSColor
        for (y, row) in frame.grid.enumerated() {
            let line = box(x: 0, y: y)
            guard line.minY < damage.maxY, line.maxY > damage.minY else { continue }
            let matches = TerminalHighlightMatcher.colors(cells: row, compiled: highlights)
            for (x, cell) in row.enumerated() {
                // A wide glyph and its trailing cell form a single painted
                // rectangle. Filling the tail separately can cover the glyph.
                guard cell.width != GHOSTTY_CELL_WIDE_SPACER_TAIL else { continue }
                let wide = cell.width == GHOSTTY_CELL_WIDE_WIDE
                let selected = cell.selected || (wide && x + 1 < row.count && row[x + 1].selected)
                let inverse = cell.style & (1 << 4) != 0
                let highlight = matches[x]
                guard !cell.text.isEmpty || selected || inverse || cell.background != nil || highlight != nil
                else { continue }
                var rect = box(x: x, y: y)
                if wide { rect.size.width *= 2 }
                var fg = cell.foreground.map(NSColor.init(terminalRGB:)) ?? foreground
                var bg = cell.background.map(NSColor.init(terminalRGB:)) ?? background
                if inverse { swap(&fg, &bg) }
                if selected {
                    fg = palette.selectionForegroundNSColor
                    bg = palette.selectionBackgroundNSColor
                } else if let highlight {
                    let tint = NSColor(srgbRed: highlight.red, green: highlight.green, blue: highlight.blue, alpha: 1)
                    bg = bg.blended(withFraction: 0.42, of: tint) ?? bg
                }
                if selected || inverse || cell.background != nil || highlight != nil {
                    bg.setFill()
                    rect.fill()
                }
                guard !cell.text.isEmpty, cell.style & (1 << 5) == 0 else { continue }
                if cell.style & (1 << 2) != 0, !selected {
                    fg = bg.blended(withFraction: 0.6, of: fg) ?? fg
                }
                drawGlyph(cell.text, style: cell.style, color: palette.adjustedForeground(fg, against: bg), in: rect)
            }
        }
    }

    /// Connect the common single-line box glyphs at the cell edges. Font
    /// line spacing otherwise leaves gaps between vertically adjacent glyphs.
    private func drawBoxLine(_ text: String, color: NSColor, in rect: NSRect) -> Bool {
        let edges: (left: Bool, right: Bool, top: Bool, bottom: Bool)
        switch text {
        case "─": edges = (true, true, false, false)
        case "│": edges = (false, false, true, true)
        case "┌": edges = (false, true, false, true)
        case "┐": edges = (true, false, false, true)
        case "└": edges = (false, true, true, false)
        case "┘": edges = (true, false, true, false)
        case "├": edges = (false, true, true, true)
        case "┤": edges = (true, false, true, true)
        case "┬": edges = (true, true, false, true)
        case "┴": edges = (true, true, true, false)
        case "┼": edges = (true, true, true, true)
        default: return false
        }
        let x = ((rect.midX - 0.5) * metrics.scale).rounded() / metrics.scale
        let y = ((rect.midY - 0.5) * metrics.scale).rounded() / metrics.scale
        color.setFill()
        if edges.left || edges.right {
            let left = edges.left ? rect.minX : x
            let right = edges.right ? rect.maxX : x + 1
            NSRect(x: left, y: y, width: right - left, height: 1).fill()
        }
        if edges.top || edges.bottom {
            let top = edges.top ? rect.minY : y
            let bottom = edges.bottom ? rect.maxY : y + 1
            NSRect(x: x, y: top, width: 1, height: bottom - top).fill()
        }
        return true
    }

    private func drawGlyph(_ text: String, style: GhosttyStyleFlags, color: NSColor, in rect: NSRect) {
        if style >> 6 == 0, drawBoxLine(text, color: color, in: rect) { return }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let face = metrics.face(style: style)
        let string = NSAttributedString(string: text, attributes: [.font: face, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(string)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let advance = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        // A fallback CJK or emoji face can be wider than its two cells. Fit
        // the glyph rather than cutting off the last pixels of the character.
        let factor = min(1, rect.width / max(1, advance), rect.height / max(1, ascent + descent))
        let x = rect.minX + ((rect.width - advance * factor) * metrics.scale / 2).rounded() / metrics.scale
        let baseline = min(rect.maxY - descent * factor, max(rect.minY + ascent * factor, rect.minY + metrics.baseline))
        context.saveGState()
        context.clip(to: rect)
        context.translateBy(x: x, y: (baseline * metrics.scale).rounded() / metrics.scale)
        context.scaleBy(x: factor, y: -factor)
        context.textMatrix = .identity
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()

        color.setFill()
        func rule(_ y: CGFloat) {
            NSRect(x: rect.minX, y: y, width: rect.width, height: 1).fill()
        }
        let underline = (style >> 8) & 7
        if underline != 0 { rule(rect.maxY - 2) }
        if underline == 2 { rule(rect.maxY - 4) }
        if style & (1 << 6) != 0 { rule(rect.minY + metrics.baseline - face.xHeight / 2) }
        if style & (1 << 7) != 0 { rule(rect.minY + 1) }
    }
}
