using System;
using System.Globalization;

namespace Agent2SSHNative;

internal static class TerminalColors
{
    internal static ArgbColor Resolve(string? value, ArgbColor fallback, TerminalPalette palette)
    {
        if (value == null) return fallback;
        if (value[0] == '#') return ArgbColor.FromRgb(uint.Parse(value.AsSpan(1), NumberStyles.HexNumber));
        int index = int.Parse(value.AsSpan(6), CultureInfo.InvariantCulture);
        if (index < 16) return palette.AnsiColor(index);
        if (index >= 232) return ArgbColor.FromRgb((uint)(8 + (index - 232) * 10) * 0x010101);
        static byte Channel(int i) => (byte)(i == 0 ? 0 : 55 + i * 40);
        int n = index - 16;
        return new ArgbColor(255, Channel(n / 36), Channel(n / 6 % 6), Channel(n % 6));
    }

    internal static (ArgbColor Ink, ArgbColor Paper) Cell(TerminalPalette palette, VtStyle style, bool selected)
    {
        if (selected) return (palette.SelectionForeground, palette.SelectionBackground);
        var ink = Resolve(style.Foreground, palette.Foreground, palette);
        var paper = Resolve(style.Background, palette.Background, palette);
        if ((style.Flags & 16) != 0) (ink, paper) = (paper, ink);
        if (style.Foreground != null || style.Background != null || (style.Flags & 16) != 0)
            ink = palette.AdjustedForeground(ink, paper);
        if ((style.Flags & 4) != 0 && !palette.IsHighContrast) ink = ink with { A = 145 };
        return (ink, paper);
    }

    // The selection is inclusive and uses unfolded scrollback coordinates.
    internal static (int Left, int End) Selection(VtFrame frame, int row, (int Start, int End) range)
    {
        int raw = frame.RawRows != null && row < frame.RawRows.Length ? frame.RawRows[row] : frame.Offset + row;
        int first = raw * frame.Columns;
        int left = Math.Max(0, range.Start - first);
        int end = Math.Min(frame.Columns, range.End - first + 1);
        if (left >= end) return default;
        var cells = frame.Rows[row];
        if (left > 0 && cells[left - 1].Width == CellWidth.Wide) left--;
        if (end < cells.Length && cells[end - 1].Width == CellWidth.Wide) end++;
        return (left, end);
    }
}
