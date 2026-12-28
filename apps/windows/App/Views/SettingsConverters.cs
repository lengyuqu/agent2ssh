using System;
using System.Collections.Generic;
using System.Globalization;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

namespace Agent2SSHNative.Views;

/// <summary>
/// Converts hex color strings (#RGB, #RRGGBB, #AARRGGBB) to cached <see cref="SolidColorBrush"/>
/// instances for XAML bindings such as macOS-style colored sidebar icon tiles and highlight dots.
/// </summary>
public sealed class HexToBrushConverter : IValueConverter
{
    private static readonly SolidColorBrush FallbackBrush = new(Color.FromArgb(0xFF, 0x64, 0x74, 0x8B));
    private static readonly Dictionary<string, SolidColorBrush> Cache = new(StringComparer.OrdinalIgnoreCase);
    private static readonly object Gate = new();

    public static SolidColorBrush Parse(string? hex)
    {
        if (string.IsNullOrWhiteSpace(hex)) return FallbackBrush;
        string normalized = hex.Trim();
        lock (Gate)
        {
            if (Cache.TryGetValue(normalized, out var cached)) return cached;
        }
        if (!TryParseColor(normalized, out var color)) return FallbackBrush;
        var brush = new SolidColorBrush(color);
        lock (Gate)
        {
            Cache[normalized] = brush;
        }
        return brush;
    }

    public object Convert(object value, Type targetType, object parameter, string language) =>
        Parse(value as string);

    public object ConvertBack(object value, Type targetType, object parameter, string language) =>
        throw new NotSupportedException();

    private static bool TryParseColor(string input, out Color color)
    {
        color = default;
        string hex = input.StartsWith('#') ? input[1..] : input;
        byte a = 0xFF, r, g, b;
        if (hex.Length == 3)
        {
            if (!TryHexNibble(hex[0], out r) || !TryHexNibble(hex[1], out g) || !TryHexNibble(hex[2], out b))
                return false;
            r = (byte)(r * 17);
            g = (byte)(g * 17);
            b = (byte)(b * 17);
            color = Color.FromArgb(a, r, g, b);
            return true;
        }
        if (hex.Length == 6)
        {
            if (!byte.TryParse(hex[..2], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out r) ||
                !byte.TryParse(hex[2..4], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out g) ||
                !byte.TryParse(hex[4..6], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out b))
                return false;
            color = Color.FromArgb(a, r, g, b);
            return true;
        }
        if (hex.Length == 8)
        {
            if (!byte.TryParse(hex[..2], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out a) ||
                !byte.TryParse(hex[2..4], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out r) ||
                !byte.TryParse(hex[4..6], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out g) ||
                !byte.TryParse(hex[6..8], NumberStyles.HexNumber, CultureInfo.InvariantCulture, out b))
                return false;
            color = Color.FromArgb(a, r, g, b);
            return true;
        }
        return false;
    }

    private static bool TryHexNibble(char c, out byte value)
    {
        if (c is >= '0' and <= '9') { value = (byte)(c - '0'); return true; }
        if (c is >= 'a' and <= 'f') { value = (byte)(c - 'a' + 10); return true; }
        if (c is >= 'A' and <= 'F') { value = (byte)(c - 'A' + 10); return true; }
        value = 0;
        return false;
    }
}
