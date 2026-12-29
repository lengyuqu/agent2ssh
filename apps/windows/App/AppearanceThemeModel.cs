using System;

namespace Agent2SSHNative;

internal readonly record struct ArgbColor(byte A, byte R, byte G, byte B)
{
    internal static ArgbColor FromArgb(uint argb) => new(
        (byte)(argb >> 24),
        (byte)(argb >> 16),
        (byte)(argb >> 8),
        (byte)argb);

    internal static ArgbColor FromRgb(uint rgb) => new(
        0xFF,
        (byte)(rgb >> 16),
        (byte)(rgb >> 8),
        (byte)rgb);

    internal static ArgbColor WithAlpha(uint rgb, byte alpha) => new(
        alpha,
        (byte)(rgb >> 16),
        (byte)(rgb >> 8),
        (byte)rgb);

    internal uint ToRgb() => ((uint)R << 16) | ((uint)G << 8) | B;
}

internal enum AppearanceTheme
{
    System,
    Light,
    Dark,
    MidnightOps,
    Dracula,
    Nord,
    SolarizedLight
}

internal static class AppearanceThemeExtensions
{
    internal static AppearanceTheme[] All { get; } = Enum.GetValues<AppearanceTheme>();

    internal static string Id(this AppearanceTheme theme) => theme switch
    {
        AppearanceTheme.System => "system",
        AppearanceTheme.Light => "light",
        AppearanceTheme.Dark => "dark",
        AppearanceTheme.MidnightOps => "midnight-ops",
        AppearanceTheme.Dracula => "dracula",
        AppearanceTheme.Nord => "nord",
        AppearanceTheme.SolarizedLight => "solarized-light",
        _ => "system"
    };

    internal static string Title(this AppearanceTheme theme) => theme switch
    {
        AppearanceTheme.System => "跟随系统",
        AppearanceTheme.Light => "浅色",
        AppearanceTheme.Dark => "深色",
        AppearanceTheme.MidnightOps => "午夜指挥舱",
        AppearanceTheme.Dracula => "Dracula",
        AppearanceTheme.Nord => "Nord",
        AppearanceTheme.SolarizedLight => "Solarized 浅色",
        _ => "跟随系统"
    };

    internal static bool IsLight(this AppearanceTheme theme, bool systemIsDark) => theme switch
    {
        AppearanceTheme.System => !systemIsDark,
        AppearanceTheme.Light => true,
        AppearanceTheme.SolarizedLight => true,
        _ => false
    };

    internal static bool TryParse(string? raw, out AppearanceTheme theme)
    {
        theme = AppearanceTheme.System;
        if (string.IsNullOrWhiteSpace(raw)) return false;
        switch (raw.Trim().ToLowerInvariant())
        {
            case "system": theme = AppearanceTheme.System; return true;
            case "light": theme = AppearanceTheme.Light; return true;
            case "dark": theme = AppearanceTheme.Dark; return true;
            case "midnight-ops":
            case "midnightops": theme = AppearanceTheme.MidnightOps; return true;
            case "dracula": theme = AppearanceTheme.Dracula; return true;
            case "nord": theme = AppearanceTheme.Nord; return true;
            case "solarized-light":
            case "solarizedlight": theme = AppearanceTheme.SolarizedLight; return true;
            default: return false;
        }
    }
}

internal enum TerminalPaletteChoice
{
    System,
    App,
    Dark,
    Light,
    HighContrast,
    GithubDark,
    TokyoNight,
    Dracula,
    Nord,
    SolarizedLight,
    Amber
}

internal static class TerminalPaletteChoiceExtensions
{
    internal static TerminalPaletteChoice[] All { get; } = Enum.GetValues<TerminalPaletteChoice>();

    internal static string Id(this TerminalPaletteChoice choice) => choice switch
    {
        TerminalPaletteChoice.System => "system",
        TerminalPaletteChoice.App => "app",
        TerminalPaletteChoice.Dark => "dark",
        TerminalPaletteChoice.Light => "light",
        TerminalPaletteChoice.HighContrast => "high-contrast",
        TerminalPaletteChoice.GithubDark => "github-dark",
        TerminalPaletteChoice.TokyoNight => "tokyo-night",
        TerminalPaletteChoice.Dracula => "dracula",
        TerminalPaletteChoice.Nord => "nord",
        TerminalPaletteChoice.SolarizedLight => "solarized-light",
        TerminalPaletteChoice.Amber => "amber",
        _ => "system"
    };

    internal static string Title(this TerminalPaletteChoice choice) => choice switch
    {
        TerminalPaletteChoice.System => "跟随系统",
        TerminalPaletteChoice.App => "跟随应用",
        TerminalPaletteChoice.Dark => "深色",
        TerminalPaletteChoice.Light => "浅色",
        TerminalPaletteChoice.HighContrast => "高对比",
        TerminalPaletteChoice.GithubDark => "GitHub Dark",
        TerminalPaletteChoice.TokyoNight => "Tokyo Night",
        TerminalPaletteChoice.Dracula => "Dracula",
        TerminalPaletteChoice.Nord => "Nord",
        TerminalPaletteChoice.SolarizedLight => "Solarized Light",
        TerminalPaletteChoice.Amber => "Amber",
        _ => "跟随系统"
    };

    internal static bool TryParse(string? raw, out TerminalPaletteChoice choice)
    {
        choice = TerminalPaletteChoice.System;
        if (string.IsNullOrWhiteSpace(raw)) return false;
        switch (raw.Trim().ToLowerInvariant())
        {
            case "system": choice = TerminalPaletteChoice.System; return true;
            case "app": choice = TerminalPaletteChoice.App; return true;
            case "dark": choice = TerminalPaletteChoice.Dark; return true;
            case "light": choice = TerminalPaletteChoice.Light; return true;
            case "high-contrast":
            case "highcontrast": choice = TerminalPaletteChoice.HighContrast; return true;
            case "github-dark":
            case "githubdark": choice = TerminalPaletteChoice.GithubDark; return true;
            case "tokyo-night":
            case "tokyonight": choice = TerminalPaletteChoice.TokyoNight; return true;
            case "dracula": choice = TerminalPaletteChoice.Dracula; return true;
            case "nord": choice = TerminalPaletteChoice.Nord; return true;
            case "solarized-light":
            case "solarizedlight": choice = TerminalPaletteChoice.SolarizedLight; return true;
            case "amber": choice = TerminalPaletteChoice.Amber; return true;
            default: return false;
        }
    }
}

internal static class ColorContrast
{
    internal static double RelativeLuminance(ArgbColor color)
    {
        static double Channel(byte value)
        {
            double s = value / 255.0;
            return s <= 0.03928 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4);
        }

        return 0.2126 * Channel(color.R) + 0.7152 * Channel(color.G) + 0.0722 * Channel(color.B);
    }

    internal static double ContrastRatio(ArgbColor a, ArgbColor b)
    {
        double la = RelativeLuminance(a);
        double lb = RelativeLuminance(b);
        double bright = Math.Max(la, lb);
        double dark = Math.Min(la, lb);
        return (bright + 0.05) / (dark + 0.05);
    }

    internal static ArgbColor Blend(ArgbColor source, ArgbColor target, double t)
    {
        byte Lerp(byte a, byte b) => (byte)Math.Clamp(Math.Round(a + (b - a) * t), 0, 255);
        return new ArgbColor(source.A, Lerp(source.R, target.R), Lerp(source.G, target.G), Lerp(source.B, target.B));
    }

    internal static ArgbColor EnsureContrast(ArgbColor fg, ArgbColor bg, double floor)
    {
        if (ContrastRatio(fg, bg) >= floor) return fg;
        ArgbColor target = RelativeLuminance(bg) < 0.179 ? ArgbColor.FromRgb(0xFFFFFF) : ArgbColor.FromRgb(0x000000);
        double low = 0.0, high = 1.0;
        ArgbColor best = target;
        for (int i = 0; i < 12; i++)
        {
            double mid = (low + high) / 2.0;
            ArgbColor candidate = Blend(fg, target, mid);
            if (ContrastRatio(candidate, bg) >= floor)
            {
                best = candidate;
                high = mid;
            }
            else
            {
                low = mid;
            }
        }
        return best;
    }
}

internal sealed record AppThemePalette(
    bool IsLight,
    bool UseMicaBackdrop,
    // Surfaces
    ArgbColor Canvas0,
    ArgbColor Canvas0Mica,
    ArgbColor Canvas1,
    ArgbColor Canvas2,
    ArgbColor Canvas3,
    ArgbColor CanvasHover,
    ArgbColor CanvasPressed,
    ArgbColor Sidebar,
    ArgbColor TabStrip,
    ArgbColor Toolbar,
    ArgbColor FootBar,
    ArgbColor SurfaceOverlay,
    ArgbColor SettingsSidebar,
    ArgbColor SettingsCanvas,
    ArgbColor SettingsCard,
    ArgbColor SettingsCardHover,
    ArgbColor SettingsCardBorder,
    ArgbColor SettingsCardTopHighlight,
    ArgbColor SettingsInsetSurface,
    ArgbColor SettingsDivider,
    ArgbColor SettingsRowSelected,
    ArgbColor SettingsBadgeBg,
    ArgbColor SettingsBadgeBorder,
    ArgbColor SettingsNavActiveBg,
    ArgbColor SettingsNavHoverBg,
    // Controls & Inputs
    ArgbColor ControlFill,
    ArgbColor ControlHover,
    ArgbColor ControlPressed,
    ArgbColor ControlBorder,
    ArgbColor ControlBorderHover,
    ArgbColor ControlSubtleFill,
    ArgbColor ControlSubtleHover,
    ArgbColor InputBg,
    ArgbColor InputHover,
    ArgbColor InputFocus,
    ArgbColor FlyoutBg,
    ArgbColor FlyoutBorder,
    ArgbColor KeycapBg,
    ArgbColor KeycapBorder,
    ArgbColor OverlayScrim,
    // Text
    ArgbColor Text1,
    ArgbColor Text2,
    ArgbColor Text3,
    ArgbColor TextButton,
    ArgbColor TextHover,
    ArgbColor TextOnAccent,
    // Accent
    ArgbColor Action,
    ArgbColor ActionFill,
    ArgbColor ActionFillHover,
    ArgbColor ActionFillPressed,
    ArgbColor ActionSubtle,
    ArgbColor ActionSubtleHover,
    ArgbColor ActionBorder,
    ArgbColor ActionBorderHover,
    ArgbColor ActionText,
    ArgbColor ActionTextHover,
    // Lines & Rows
    ArgbColor Line,
    ArgbColor Edge,
    ArgbColor EdgeStrong,
    ArgbColor RowHover,
    ArgbColor RowPressed,
    ArgbColor RowSelected,
    ArgbColor RowSelectedHover,
    ArgbColor RowSelectedPressed,
    // Risk
    ArgbColor RiskLow,
    ArgbColor RiskMedium,
    ArgbColor RiskMediumBg,
    ArgbColor RiskMediumBorder,
    ArgbColor RiskHigh,
    ArgbColor RiskHighBg,
    ArgbColor RiskHighBorder,
    ArgbColor DangerText,
    ArgbColor DangerTextHover,
    // TitleBar captions
    ArgbColor CaptionFg,
    ArgbColor CaptionInactiveFg,
    ArgbColor CaptionHoverBg,
    ArgbColor CaptionHoverFg,
    ArgbColor CaptionPressedBg,
    ArgbColor CaptionPressedFg,
    // Preview swatches (matching macOS NativeThemePreview)
    ArgbColor PreviewSidebar,
    ArgbColor PreviewCanvas,
    ArgbColor PreviewCard,
    ArgbColor PreviewLine,
    ArgbColor PreviewText,
    ArgbColor PreviewMuted,
    ArgbColor PreviewAccent,
    ArgbColor PreviewSelection)
{
    private static ArgbColor A(uint argb) => ArgbColor.FromArgb(argb);
    private static ArgbColor R(uint rgb) => ArgbColor.FromRgb(rgb);

    internal static AppThemePalette Dark { get; } = new(
        IsLight: false,
        UseMicaBackdrop: true,
        Canvas0: R(0x090D15),
        Canvas0Mica: A(0x38080D16),
        Canvas1: A(0xD90D121C),
        Canvas2: A(0x0DFFFFFF),
        Canvas3: A(0x14FFFFFF),
        CanvasHover: A(0x1EFFFFFF),
        CanvasPressed: A(0x0EFFFFFF),
        Sidebar: A(0xEB0C111B),
        TabStrip: A(0x38080D16),
        Toolbar: A(0xCC0F1521),
        FootBar: A(0xCC080C14),
        SurfaceOverlay: A(0xF410151F),
        SettingsSidebar: A(0x38080D16),
        SettingsCanvas: A(0xD90D121C),
        SettingsCard: A(0x0DFFFFFF),
        SettingsCardHover: A(0x14FFFFFF),
        SettingsCardBorder: A(0x14FFFFFF),
        SettingsCardTopHighlight: A(0x1FFFFFFF),
        SettingsInsetSurface: A(0x3B05080F),
        SettingsDivider: A(0x10FFFFFF),
        SettingsRowSelected: A(0x1EFFFFFF),
        SettingsBadgeBg: A(0x12FFFFFF),
        SettingsBadgeBorder: A(0x18FFFFFF),
        SettingsNavActiveBg: A(0x20FFFFFF),
        SettingsNavHoverBg: A(0x12FFFFFF),
        ControlFill: A(0x12FFFFFF),
        ControlHover: A(0x1CFFFFFF),
        ControlPressed: A(0x0CFFFFFF),
        ControlBorder: A(0x1AFFFFFF),
        ControlBorderHover: A(0x2AFFFFFF),
        ControlSubtleFill: A(0x0DFFFFFF),
        ControlSubtleHover: A(0x18FFFFFF),
        InputBg: A(0x3B05080F),
        InputHover: A(0x4D070B14),
        InputFocus: A(0x5E080D16),
        FlyoutBg: A(0xF7111622),
        FlyoutBorder: A(0x24FFFFFF),
        KeycapBg: A(0x12FFFFFF),
        KeycapBorder: A(0x1AFFFFFF),
        OverlayScrim: A(0xA004070D),
        Text1: R(0xF1F5F9),
        Text2: R(0x94A3B8),
        Text3: R(0x64748B),
        TextButton: R(0xB8C5D8),
        TextHover: R(0xFFFFFF),
        TextOnAccent: R(0xFFFFFF),
        Action: R(0x2DD4BF),
        ActionFill: R(0x14B8A6),
        ActionFillHover: R(0x1CCBB7),
        ActionFillPressed: R(0x0F9F8F),
        ActionSubtle: A(0x1F14B8A6),
        ActionSubtleHover: A(0x2E14B8A6),
        ActionBorder: A(0x482DD4BF),
        ActionBorderHover: A(0x702DD4BF),
        ActionText: R(0x5EEAD4),
        ActionTextHover: R(0x99F6E4),
        Line: A(0x12FFFFFF),
        Edge: A(0x1BFFFFFF),
        EdgeStrong: A(0x2CFFFFFF),
        RowHover: A(0x0FFFFFFF),
        RowPressed: A(0x16FFFFFF),
        RowSelected: A(0x1AFFFFFF),
        RowSelectedHover: A(0x22FFFFFF),
        RowSelectedPressed: A(0x1EFFFFFF),
        RiskLow: R(0x34D399),
        RiskMedium: R(0xFFB224),
        RiskMediumBg: A(0x1CFFB224),
        RiskMediumBorder: A(0x48FFB224),
        RiskHigh: R(0xF25555),
        RiskHighBg: A(0x1CF25555),
        RiskHighBorder: A(0x40F25555),
        DangerText: R(0xFF9494),
        DangerTextHover: R(0xFFB8B8),
        CaptionFg: R(0xC8D5E8),
        CaptionInactiveFg: R(0x64748B),
        CaptionHoverBg: R(0x1E2636),
        CaptionHoverFg: R(0xFFFFFF),
        CaptionPressedBg: R(0x141A26),
        CaptionPressedFg: R(0xFFFFFF),
        PreviewSidebar: R(0x0A0F18),
        PreviewCanvas: R(0x0D121C),
        PreviewCard: R(0x141B29),
        PreviewLine: R(0x273244),
        PreviewText: R(0xF1F5F9),
        PreviewMuted: R(0x94A3B8),
        PreviewAccent: R(0x2DD4BF),
        PreviewSelection: R(0x1F3B47));

    internal static AppThemePalette Light { get; } = new(
        IsLight: true,
        UseMicaBackdrop: true,
        Canvas0: R(0xF1F4F9),
        Canvas0Mica: A(0xC8EDF1F7),
        Canvas1: A(0xE8F6F8FB),
        Canvas2: A(0xE0FFFFFF),
        Canvas3: A(0x100F172A),
        CanvasHover: A(0x160F172A),
        CanvasPressed: A(0x200F172A),
        Sidebar: A(0xEBEEF2F7),
        TabStrip: A(0xC8EDF1F7),
        Toolbar: A(0xE6F3F6FA),
        FootBar: A(0xEBEDF1F7),
        SurfaceOverlay: A(0xFAFFFFFF),
        SettingsSidebar: A(0xC8EDF1F7),
        SettingsCanvas: A(0xE8F6F8FB),
        SettingsCard: A(0xEBFFFFFF),
        SettingsCardHover: A(0xF5FFFFFF),
        SettingsCardBorder: A(0x160F172A),
        SettingsCardTopHighlight: A(0xB8FFFFFF),
        SettingsInsetSurface: A(0x0A0F172A),
        SettingsDivider: A(0x120F172A),
        SettingsRowSelected: A(0x140F172A),
        SettingsBadgeBg: A(0x0D0F172A),
        SettingsBadgeBorder: A(0x160F172A),
        SettingsNavActiveBg: A(0x140F172A),
        SettingsNavHoverBg: A(0x0A0F172A),
        ControlFill: A(0xC8FFFFFF),
        ControlHover: A(0x0A0F172A),
        ControlPressed: A(0x140F172A),
        ControlBorder: A(0x1C0F172A),
        ControlBorderHover: A(0x2E0F172A),
        ControlSubtleFill: A(0x090F172A),
        ControlSubtleHover: A(0x120F172A),
        InputBg: A(0xEEFFFFFF),
        InputHover: A(0xFFFFFFFF),
        InputFocus: A(0xFFFFFFFF),
        FlyoutBg: A(0xFCFFFFFF),
        FlyoutBorder: A(0x1E0F172A),
        KeycapBg: A(0x0C0F172A),
        KeycapBorder: A(0x180F172A),
        OverlayScrim: A(0x550F172A),
        Text1: R(0x0F172A),
        Text2: R(0x475569),
        Text3: R(0x64748B),
        TextButton: R(0x334155),
        TextHover: R(0x0F172A),
        TextOnAccent: R(0xFFFFFF),
        Action: R(0x0D9488),
        ActionFill: R(0x0D9488),
        ActionFillHover: R(0x0F766E),
        ActionFillPressed: R(0x115E59),
        ActionSubtle: A(0x1A0D9488),
        ActionSubtleHover: A(0x260D9488),
        ActionBorder: A(0x480D9488),
        ActionBorderHover: A(0x700D9488),
        ActionText: R(0x0F766E),
        ActionTextHover: R(0x115E59),
        Line: A(0x140F172A),
        Edge: A(0x1B0F172A),
        EdgeStrong: A(0x2A0F172A),
        RowHover: A(0x0A0F172A),
        RowPressed: A(0x140F172A),
        RowSelected: A(0x140D9488),
        RowSelectedHover: A(0x200D9488),
        RowSelectedPressed: A(0x1A0D9488),
        RiskLow: R(0x059669),
        RiskMedium: R(0xB45309),
        RiskMediumBg: A(0x1AF59E0B),
        RiskMediumBorder: A(0x48D97706),
        RiskHigh: R(0xDC2626),
        RiskHighBg: A(0x16DC2626),
        RiskHighBorder: A(0x38DC2626),
        DangerText: R(0xB91C1C),
        DangerTextHover: R(0x991B1B),
        CaptionFg: R(0x1E293B),
        CaptionInactiveFg: R(0x94A3B8),
        CaptionHoverBg: R(0xE2E8F0),
        CaptionHoverFg: R(0x0F172A),
        CaptionPressedBg: R(0xCBD5E1),
        CaptionPressedFg: R(0x0F172A),
        PreviewSidebar: R(0xE9EEF5),
        PreviewCanvas: R(0xF6F8FB),
        PreviewCard: R(0xFFFFFF),
        PreviewLine: R(0xCBD5E1),
        PreviewText: R(0x0F172A),
        PreviewMuted: R(0x475569),
        PreviewAccent: R(0x0D9488),
        PreviewSelection: R(0xCCFBF1));

    // Exact semantic hues from apps/macos/Sources/Agent2SSHNative/Views/NativeAppTheme.swift
    internal static AppThemePalette MidnightOps { get; } = Dark with
    {
        UseMicaBackdrop = false,
        Canvas0 = R(0x0A0F18),
        Canvas0Mica = R(0x0A0F18),
        Canvas1 = R(0x0E1420),
        Canvas2 = R(0x131A28),
        Canvas3 = R(0x1A2334),
        Sidebar = R(0x0A0F18),
        TabStrip = R(0x0A0F18),
        Toolbar = R(0x111826),
        FootBar = R(0x090E17),
        SurfaceOverlay = R(0x131A28),
        SettingsSidebar = R(0x0A0F18),
        SettingsCanvas = R(0x0E1420),
        SettingsCard = R(0x131A28),
        SettingsCardHover = R(0x1A2334),
        SettingsCardBorder = A(0x5533405A),
        SettingsInsetSurface = R(0x0B101A),
        SettingsDivider = A(0x3833405A),
        FlyoutBg = R(0x131A28),
        FlyoutBorder = R(0x33405A),
        Line = A(0x3833405A),
        Edge = A(0x6633405A),
        EdgeStrong = R(0x33405A),
        Text1 = R(0xE6EDF3),
        Text2 = R(0xA3AFC0),
        Text3 = R(0x738299),
        Action = R(0x2DD4BF),
        ActionFill = R(0x14B8A6),
        ActionFillHover = R(0x1CCBB7),
        ActionFillPressed = R(0x0F9F8F),
        ActionSubtle = A(0x242DD4BF),
        ActionSubtleHover = A(0x322DD4BF),
        ActionBorder = A(0x552DD4BF),
        ActionBorderHover = A(0x7A2DD4BF),
        ActionText = R(0x5EEAD4),
        ActionTextHover = R(0x99F6E4),
        PreviewSidebar = R(0x0A0F18),
        PreviewCanvas = R(0x0E1420),
        PreviewCard = R(0x131A28),
        PreviewLine = R(0x33405A),
        PreviewText = R(0xE6EDF3),
        PreviewMuted = R(0xA3AFC0),
        PreviewAccent = R(0x2DD4BF),
        PreviewSelection = R(0x254148)
    };

    internal static AppThemePalette Dracula { get; } = Dark with
    {
        UseMicaBackdrop = false,
        Canvas0 = R(0x21222C),
        Canvas0Mica = R(0x21222C),
        Canvas1 = R(0x272936),
        Canvas2 = R(0x303241),
        Canvas3 = R(0x363848),
        CanvasHover = A(0x18F8F8F2),
        CanvasPressed = A(0x0EF8F8F2),
        Sidebar = R(0x21222C),
        TabStrip = R(0x21222C),
        Toolbar = R(0x2B2D3B),
        FootBar = R(0x1E1F29),
        SurfaceOverlay = R(0x303241),
        SettingsSidebar = R(0x21222C),
        SettingsCanvas = R(0x272936),
        SettingsCard = R(0x303241),
        SettingsCardHover = R(0x363848),
        SettingsCardBorder = A(0x884A4D63),
        SettingsInsetSurface = R(0x1F202A),
        SettingsDivider = A(0x444A4D63),
        SettingsRowSelected = R(0x4B3F66),
        SettingsNavActiveBg = R(0x4B3F66),
        SettingsNavHoverBg = A(0x12F8F8F2),
        InputBg = R(0x1F202A),
        InputHover = R(0x242632),
        InputFocus = R(0x242632),
        FlyoutBg = R(0x303241),
        FlyoutBorder = R(0x4A4D63),
        Line = A(0x554A4D63),
        Edge = A(0x884A4D63),
        EdgeStrong = R(0x4A4D63),
        Text1 = R(0xF8F8F2),
        Text2 = R(0xB5B9D1),
        Text3 = R(0x8B90AC),
        TextButton = R(0xD8DAE8),
        TextHover = R(0xFFFFFF),
        Action = R(0xBD93F9),
        ActionFill = R(0x9C6CE8),
        ActionFillHover = R(0xAD82F3),
        ActionFillPressed = R(0x8858D6),
        ActionSubtle = A(0x2EBD93F9),
        ActionSubtleHover = A(0x3EBD93F9),
        ActionBorder = A(0x66BD93F9),
        ActionBorderHover = A(0x88BD93F9),
        ActionText = R(0xD6ACFF),
        ActionTextHover = R(0xE8D0FF),
        RowSelected = R(0x4B3F66),
        RowSelectedHover = R(0x564875),
        RowSelectedPressed = R(0x423759),
        CaptionHoverBg = R(0x383A4C),
        CaptionPressedBg = R(0x2A2C3A),
        PreviewSidebar = R(0x21222C),
        PreviewCanvas = R(0x272936),
        PreviewCard = R(0x303241),
        PreviewLine = R(0x4A4D63),
        PreviewText = R(0xF8F8F2),
        PreviewMuted = R(0xB5B9D1),
        PreviewAccent = R(0xBD93F9),
        PreviewSelection = R(0x4B3F66)
    };

    internal static AppThemePalette Nord { get; } = Dark with
    {
        UseMicaBackdrop = false,
        Canvas0 = R(0x252B35),
        Canvas0Mica = R(0x252B35),
        Canvas1 = R(0x2B313C),
        Canvas2 = R(0x343B49),
        Canvas3 = R(0x3B4252),
        CanvasHover = A(0x16ECEFF4),
        CanvasPressed = A(0x0EECEFF4),
        Sidebar = R(0x252B35),
        TabStrip = R(0x252B35),
        Toolbar = R(0x2F3643),
        FootBar = R(0x232832),
        SurfaceOverlay = R(0x343B49),
        SettingsSidebar = R(0x252B35),
        SettingsCanvas = R(0x2B313C),
        SettingsCard = R(0x343B49),
        SettingsCardHover = R(0x3B4252),
        SettingsCardBorder = A(0x88485366),
        SettingsInsetSurface = R(0x242A34),
        SettingsDivider = A(0x44485366),
        SettingsRowSelected = R(0x42576A),
        SettingsNavActiveBg = R(0x42576A),
        SettingsNavHoverBg = A(0x12ECEFF4),
        InputBg = R(0x242A34),
        InputHover = R(0x282E39),
        InputFocus = R(0x282E39),
        FlyoutBg = R(0x343B49),
        FlyoutBorder = R(0x485366),
        Line = A(0x55485366),
        Edge = A(0x88485366),
        EdgeStrong = R(0x485366),
        Text1 = R(0xE5E9F0),
        Text2 = R(0xB2BDCF),
        Text3 = R(0x8995A9),
        TextButton = R(0xD8DEE9),
        TextHover = R(0xFFFFFF),
        Action = R(0x88C0D0),
        ActionFill = R(0x5E81AC),
        ActionFillHover = R(0x6D91BD),
        ActionFillPressed = R(0x4C6C94),
        ActionSubtle = A(0x2888C0D0),
        ActionSubtleHover = A(0x3888C0D0),
        ActionBorder = A(0x5E88C0D0),
        ActionBorderHover = A(0x8588C0D0),
        ActionText = R(0x9ED0DE),
        ActionTextHover = R(0xBBE1EC),
        RowSelected = R(0x42576A),
        RowSelectedHover = R(0x4B6278),
        RowSelectedPressed = R(0x3A4C5E),
        CaptionHoverBg = R(0x3B4252),
        CaptionPressedBg = R(0x2E3440),
        PreviewSidebar = R(0x252B35),
        PreviewCanvas = R(0x2B313C),
        PreviewCard = R(0x343B49),
        PreviewLine = R(0x485366),
        PreviewText = R(0xE5E9F0),
        PreviewMuted = R(0xB2BDCF),
        PreviewAccent = R(0x88C0D0),
        PreviewSelection = R(0x42576A)
    };

    internal static AppThemePalette SolarizedLight { get; } = Light with
    {
        UseMicaBackdrop = false,
        Canvas0 = R(0xEAE2CC),
        Canvas0Mica = R(0xEAE2CC),
        Canvas1 = R(0xF4EEDC),
        Canvas2 = R(0xFFF8E7),
        Canvas3 = R(0xE5DCC3),
        CanvasHover = A(0x14073642),
        CanvasPressed = A(0x20073642),
        Sidebar = R(0xEDE6D1),
        TabStrip = R(0xEAE2CC),
        Toolbar = R(0xF1EBD7),
        FootBar = R(0xE7DFC8),
        SurfaceOverlay = R(0xFFF8E7),
        SettingsSidebar = R(0xEAE2CC),
        SettingsCanvas = R(0xF4EEDC),
        SettingsCard = R(0xFFF8E7),
        SettingsCardHover = R(0xFFFBF0),
        SettingsCardBorder = R(0xD9CFB7),
        SettingsCardTopHighlight = A(0xA0FFFFFF),
        SettingsInsetSurface = R(0xEEE6D1),
        SettingsDivider = R(0xE0D7C0),
        SettingsRowSelected = A(0x22236896),
        SettingsBadgeBg = R(0xEAE2CC),
        SettingsBadgeBorder = R(0xD9CFB7),
        SettingsNavActiveBg = A(0x1F236896),
        SettingsNavHoverBg = A(0x0D073642),
        ControlFill = R(0xFFFBF0),
        ControlHover = R(0xEFE8D5),
        ControlPressed = R(0xE3DAC2),
        ControlBorder = R(0xD4CAAF),
        ControlBorderHover = R(0xBFB498),
        ControlSubtleFill = R(0xEAE2CC),
        ControlSubtleHover = R(0xE0D7BE),
        InputBg = R(0xFFFBF0),
        InputHover = R(0xFFFFFF),
        InputFocus = R(0xFFFFFF),
        FlyoutBg = R(0xFFF8E7),
        FlyoutBorder = R(0xD4CAAF),
        KeycapBg = R(0xEAE2CC),
        KeycapBorder = R(0xD4CAAF),
        Text1 = R(0x354B52),
        Text2 = R(0x52676D),
        Text3 = R(0x6C8084),
        TextButton = R(0x354B52),
        TextHover = R(0x073642),
        Action = R(0x236896),
        ActionFill = R(0x236896),
        ActionFillHover = R(0x1D5880),
        ActionFillPressed = R(0x174768),
        ActionSubtle = A(0x1C236896),
        ActionSubtleHover = A(0x2A236896),
        ActionBorder = A(0x52236896),
        ActionBorderHover = A(0x7A236896),
        ActionText = R(0x1D5880),
        ActionTextHover = R(0x123B57),
        Line = R(0xDFD6BE),
        Edge = R(0xD9CFB7),
        EdgeStrong = R(0xC5BA9F),
        RowHover = A(0x0C073642),
        RowPressed = A(0x16073642),
        RowSelected = A(0x1C236896),
        RowSelectedHover = A(0x28236896),
        RowSelectedPressed = A(0x22236896),
        CaptionFg = R(0x354B52),
        CaptionInactiveFg = R(0x839496),
        CaptionHoverBg = R(0xE0D7BE),
        CaptionHoverFg = R(0x073642),
        CaptionPressedBg = R(0xD4CAAF),
        CaptionPressedFg = R(0x073642),
        PreviewSidebar = R(0x0B3540),
        PreviewCanvas = R(0xF4EEDC),
        PreviewCard = R(0xFFF8E7),
        PreviewLine = R(0xD9CFB7),
        PreviewText = R(0x354B52),
        PreviewMuted = R(0x52676D),
        PreviewAccent = R(0x236896),
        PreviewSelection = R(0x265460)
    };

    internal static AppThemePalette Resolve(AppearanceTheme theme, bool systemIsDark) => (theme switch
    {
        AppearanceTheme.System => systemIsDark ? Dark : Light,
        AppearanceTheme.Light => Light,
        AppearanceTheme.Dark => Dark,
        AppearanceTheme.MidnightOps => MidnightOps,
        AppearanceTheme.Dracula => Dracula,
        AppearanceTheme.Nord => Nord,
        AppearanceTheme.SolarizedLight => SolarizedLight,
        _ => systemIsDark ? Dark : Light
    }).WithReadableControls();

    internal AppThemePalette WithSystemContrast(ArgbColor paper, ArgbColor ink, ArgbColor highlight, ArgbColor onHighlight)
    {
        // Text in rich rows may have a local foreground. Keep their paper, mark selection by its rail
        // and reserve the full highlight pair for controls where both colors can change together.
        var tint = ColorContrast.Blend(paper, highlight, 0.18);
        var edge = ColorContrast.Blend(paper, ink, 0.70);
        var accent = ColorContrast.EnsureContrast(highlight, paper, 4.5);
        return this with
        {
            UseMicaBackdrop = false, IsLight = ColorContrast.RelativeLuminance(paper) > 0.179,
            Canvas0 = paper, Canvas0Mica = paper, Canvas1 = paper, Canvas2 = paper, Canvas3 = tint,
            CanvasHover = tint, CanvasPressed = tint, Sidebar = paper, TabStrip = paper, Toolbar = paper,
            FootBar = paper, SurfaceOverlay = paper, SettingsSidebar = paper, SettingsCanvas = paper,
            SettingsCard = paper, SettingsCardHover = tint, SettingsCardBorder = edge, SettingsCardTopHighlight = edge,
            SettingsInsetSurface = paper, SettingsDivider = edge, SettingsRowSelected = tint,
            SettingsBadgeBg = paper, SettingsBadgeBorder = edge, SettingsNavActiveBg = tint, SettingsNavHoverBg = tint,
            ControlFill = paper, ControlHover = tint, ControlPressed = tint, ControlBorder = ink, ControlBorderHover = accent,
            ControlSubtleFill = paper, ControlSubtleHover = tint, InputBg = paper, InputHover = paper, InputFocus = paper,
            FlyoutBg = paper, FlyoutBorder = ink, KeycapBg = paper, KeycapBorder = edge,
            Text1 = ink, Text2 = ink, Text3 = ink, TextButton = ink, TextHover = ink, TextOnAccent = onHighlight,
            Action = accent, ActionFill = highlight, ActionFillHover = highlight, ActionFillPressed = highlight,
            ActionSubtle = tint, ActionSubtleHover = tint, ActionBorder = accent, ActionBorderHover = ink,
            ActionText = ink, ActionTextHover = ink, Line = edge, Edge = edge, EdgeStrong = ink,
            RowHover = tint, RowPressed = tint, RowSelected = tint, RowSelectedHover = tint, RowSelectedPressed = tint,
            RiskLow = ink, RiskMedium = ink, RiskMediumBg = paper, RiskMediumBorder = ink, RiskHigh = ink,
            RiskHighBg = paper, RiskHighBorder = ink, DangerText = ink, DangerTextHover = ink, CaptionFg = ink,
            CaptionInactiveFg = edge, CaptionHoverBg = highlight, CaptionHoverFg = onHighlight,
            CaptionPressedBg = highlight, CaptionPressedFg = onHighlight
        };
    }

    private AppThemePalette WithReadableControls()
    {
        // One ink across all states avoids a light/dark flip when the pointer moves.
        var ink = ColorContrast.RelativeLuminance(ActionFill) > 0.179
            ? R(0x07151B) : R(0xFFFFFF);
        var surface = ColorContrast.Blend(Canvas0, Canvas1, Canvas1.A / 255.0);
        var card = ColorContrast.Blend(surface, SettingsCard, SettingsCard.A / 255.0);
        var muted = ColorContrast.EnsureContrast(Text3, surface, 4.5);
        return this with
        {
            Text3 = ColorContrast.EnsureContrast(muted, card, 4.5),
            TextOnAccent = ink,
            ActionFill = ColorContrast.EnsureContrast(ActionFill, ink, 4.5),
            ActionFillHover = ColorContrast.EnsureContrast(ActionFillHover, ink, 4.5),
            ActionFillPressed = ColorContrast.EnsureContrast(ActionFillPressed, ink, 4.5),
            RowSelected = ActionSubtle,
            RowSelectedHover = ActionSubtleHover
        };
    }
}

internal sealed record TerminalPalette(
    ArgbColor Background,
    ArgbColor Foreground,
    ArgbColor Cursor,
    ArgbColor SelectionBackground,
    ArgbColor SelectionForeground,
    uint[] Ansi,
    bool IsHighContrast)
{
    private static ArgbColor R(uint rgb) => ArgbColor.FromRgb(rgb);

    internal bool IsLightBackground => ColorContrast.RelativeLuminance(Background) >= 0.179;

    internal ArgbColor AnsiColor(int index) => R(Ansi[Math.Clamp(index, 0, Ansi.Length - 1)]);

    internal ArgbColor AdjustedForeground(ArgbColor fg, ArgbColor bg) =>
        ColorContrast.EnsureContrast(fg, bg, IsHighContrast ? 7.0 : 3.0);

    // Exact presets aligned with apps/macos/Sources/Agent2SSHNative/AppearancePreferences.swift
    internal static TerminalPalette Dark { get; } = new(
        R(0x0E1115), R(0xE0E6F0), R(0x6EC8FF), R(0x2E5C8C), R(0xFFFFFF),
        [
            0x1E2633, 0xE67383, 0x79D7A3, 0xEDBB68, 0x739CE8, 0xC396E4, 0x5BC6C9, 0xBCCADA,
            0x8393AA, 0xFF8594, 0x82E3A7, 0xF6C968, 0x87ACFF, 0xDBA4F3, 0x73E4C3, 0xF4F7FF
        ],
        IsHighContrast: false);

    internal static TerminalPalette Light { get; } = new(
        R(0xF8F9FA), R(0x1C2026), R(0x145CAA), R(0xB4D2F5), R(0x0C1016),
        [
            0x24292F, 0xCF222E, 0x116329, 0x9A6700, 0x0969DA, 0x8250DF, 0x1B7C83, 0x57606A,
            0x6E7781, 0xA40E26, 0x1A7F37, 0x7D4E00, 0x0550AE, 0x6639BA, 0x0E6B72, 0x1C2026
        ],
        IsHighContrast: false);

    internal static TerminalPalette HighContrastDark { get; } = new(
        R(0x000000), R(0xFFFFFF), R(0xFFE600), R(0xFFE600), R(0x000000),
        [
            0x1A1A1A, 0xFF5C5C, 0x5CFF85, 0xFFE600, 0x66B2FF, 0xF080FF, 0x5CFFFF, 0xFFFFFF,
            0xB3B3B3, 0xFF8080, 0x80FFA3, 0xFFF04D, 0x8CC6FF, 0xF5A3FF, 0x8CFFFF, 0xFFFFFF
        ],
        IsHighContrast: true);

    internal static TerminalPalette HighContrastLight { get; } = new(
        R(0xFFFFFF), R(0x000000), R(0x00008C), R(0x00288C), R(0xFFFFFF),
        [
            0x000000, 0x9E0000, 0x005C14, 0x6B4700, 0x00288C, 0x5E007A, 0x00555E, 0x333333,
            0x444444, 0x800000, 0x00470F, 0x523600, 0x001E6B, 0x47005C, 0x004047, 0x000000
        ],
        IsHighContrast: true);

    internal static TerminalPalette MidnightOps { get; } = new(
        R(0x0A0F18), R(0xE6EDF3), R(0x2DD4BF), R(0x1A2334), R(0xE6EDF3),
        [
            0x1C2637, 0xF25555, 0x34D399, 0xFFB224, 0x58A6FF, 0xBC8CFF, 0x2DD4BF, 0xE6EDF3,
            0x33405A, 0xFF7B72, 0x6EE7B7, 0xFFD37A, 0x79C0FF, 0xD2A8FF, 0x4AE0CD, 0xFFFFFF
        ],
        IsHighContrast: false);

    internal static TerminalPalette GithubDark { get; } = new(
        R(0x0D1117), R(0xC9D1D9), R(0x58A6FF), R(0x264F78), R(0xFFFFFF),
        [
            0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xB1BAC4,
            0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xF0F6FC
        ],
        IsHighContrast: false);

    internal static TerminalPalette TokyoNight { get; } = new(
        R(0x1A1B26), R(0xC0CAF5), R(0xC0CAF5), R(0x33467C), R(0xFFFFFF),
        [
            0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
            0x414868, 0xFF899D, 0x9FE044, 0xFABA4A, 0x8DB0FF, 0xC7A9FF, 0xA4DAFF, 0xC0CAF5
        ],
        IsHighContrast: false);

    internal static TerminalPalette Dracula { get; } = new(
        R(0x282A36), R(0xF8F8F2), R(0xF8F8F2), R(0x44475A), R(0xFFFFFF),
        [
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0x8BE9FD, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF
        ],
        IsHighContrast: false);

    internal static TerminalPalette Nord { get; } = new(
        R(0x2E3440), R(0xD8DEE9), R(0x88C0D0), R(0x4C566A), R(0xECEFF4),
        [
            0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0,
            0x4C566A, 0xD06F79, 0xB1D196, 0xF0D399, 0x8FBCBB, 0xC895BF, 0x8FBCBB, 0xECEFF4
        ],
        IsHighContrast: false);

    internal static TerminalPalette SolarizedLight { get; } = new(
        R(0xFDF6E3), R(0x586E75), R(0x268BD2), R(0xD7E8ED), R(0x073642),
        [
            0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x002B36, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3
        ],
        IsHighContrast: false);

    internal static TerminalPalette Amber { get; } = new(
        R(0x15110B), R(0xFFD7A3), R(0xFFB86C), R(0x5F3D1F), R(0xFFF4DF),
        [
            0x22180F, 0xFF6B5F, 0x8BD66B, 0xF6C177, 0x7FB4CA, 0xD98FD9, 0x72D6C9, 0xFFD7A3,
            0x7A5B3A, 0xFF8B7F, 0xA6E989, 0xFFD08A, 0x9CCFD8, 0xE8A2E8, 0x92EADF, 0xFFF4DF
        ],
        IsHighContrast: false);

    internal static TerminalPalette Resolve(TerminalPaletteChoice choice, bool systemIsDark,
        AppearanceTheme appTheme = AppearanceTheme.System) => choice switch
    {
        TerminalPaletteChoice.GithubDark => GithubDark,
        TerminalPaletteChoice.TokyoNight => TokyoNight,
        TerminalPaletteChoice.Dracula => Dracula,
        TerminalPaletteChoice.Nord => Nord,
        TerminalPaletteChoice.SolarizedLight => SolarizedLight,
        TerminalPaletteChoice.Amber => Amber,
        TerminalPaletteChoice.System => systemIsDark ? Dark : Light,
        TerminalPaletteChoice.App => appTheme switch
        {
            AppearanceTheme.System => systemIsDark ? GithubDark : SolarizedLight,
            AppearanceTheme.Dark => GithubDark,
            AppearanceTheme.Light => SolarizedLight,
            AppearanceTheme.SolarizedLight => SolarizedLight,
            AppearanceTheme.MidnightOps => MidnightOps,
            AppearanceTheme.Dracula => Dracula,
            AppearanceTheme.Nord => Nord,
            _ => systemIsDark ? GithubDark : SolarizedLight
        },
        TerminalPaletteChoice.Dark => Dark,
        TerminalPaletteChoice.Light => Light,
        TerminalPaletteChoice.HighContrast => systemIsDark ? HighContrastDark : HighContrastLight,
        _ => systemIsDark ? Dark : Light
    };
}
