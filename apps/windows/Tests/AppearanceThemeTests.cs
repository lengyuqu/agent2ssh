using Agent2SSHNative;

internal static class AppearanceThemeTests
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException("AppearanceThemeTests failed: " + message);
    }

    internal static void Verify()
    {
        // 1. AppearanceTheme enum metadata, TryParse, and IsLight resolution
        var themes = AppearanceThemeExtensions.All;
        Check(themes.Length == 7, $"expected 7 app themes, got {themes.Length}");
        var themeIds = new HashSet<string>(StringComparer.Ordinal);
        foreach (var theme in themes)
        {
            string id = theme.Id();
            Check(themeIds.Add(id), $"duplicate theme id {id}");
            Check(!string.IsNullOrWhiteSpace(theme.Title()), $"empty title for {id}");
            Check(AppearanceThemeExtensions.TryParse(id, out var parsed) && parsed == theme, $"round-trip {id}");
            Check(AppearanceThemeExtensions.TryParse("  " + id.ToUpperInvariant() + "  ", out var upper) && upper == theme, $"case/trim {id}");
        }
        Check(!AppearanceThemeExtensions.TryParse("nonexistent", out _), "unknown theme rejected");
        Check(AppearanceTheme.System.IsLight(systemIsDark: false), "system follows light OS");
        Check(!AppearanceTheme.System.IsLight(systemIsDark: true), "system follows dark OS");
        Check(AppearanceTheme.Light.IsLight(systemIsDark: true), "light stays light on dark OS");
        Check(AppearanceTheme.SolarizedLight.IsLight(systemIsDark: true), "solarized-light is light");
        Check(!AppearanceTheme.Dark.IsLight(systemIsDark: false), "dark stays dark on light OS");
        Check(!AppearanceTheme.MidnightOps.IsLight(systemIsDark: false), "midnight-ops is dark");
        Check(!AppearanceTheme.Dracula.IsLight(systemIsDark: false), "dracula is dark");
        Check(!AppearanceTheme.Nord.IsLight(systemIsDark: false), "nord is dark");

        // 2. AppThemePalette backdrop and WCAG contrast (>= 4.5 for Text1 on opaque/composited Canvas1)
        foreach (var theme in themes)
        {
            var darkOs = AppThemePalette.Resolve(theme, systemIsDark: true);
            var lightOs = AppThemePalette.Resolve(theme, systemIsDark: false);
            Check(darkOs.IsLight == theme.IsLight(true), $"{theme} dark OS IsLight");
            Check(lightOs.IsLight == theme.IsLight(false), $"{theme} light OS IsLight");
            foreach (var p in new[] { darkOs, lightOs })
            {
                // Composite Canvas1 over Canvas0 for realistic contrast check on translucent Mica surfaces.
                double alpha = p.Canvas1.A / 255.0;
                var effectiveBg = ColorContrast.Blend(p.Canvas0, new ArgbColor(255, p.Canvas1.R, p.Canvas1.G, p.Canvas1.B), alpha);
                foreach (var fill in new[] { p.ActionFill, p.ActionFillHover, p.ActionFillPressed })
                    Check(ColorContrast.ContrastRatio(p.TextOnAccent, fill) >= 4.5, $"{theme} button ink");
                Check(ColorContrast.ContrastRatio(p.Text3, effectiveBg) >= 4.5, $"{theme} caption contrast");
                double ratio = ColorContrast.ContrastRatio(p.Text1, effectiveBg);
                Check(ratio >= 4.5, $"{theme} Text1/Canvas1 contrast too low: {ratio:F2}");
            }
        }
        Check(AppThemePalette.Light.UseMicaBackdrop && AppThemePalette.Dark.UseMicaBackdrop, "system Light/Dark use Mica");
        Check(!AppThemePalette.Dracula.UseMicaBackdrop && !AppThemePalette.Nord.UseMicaBackdrop &&
              !AppThemePalette.MidnightOps.UseMicaBackdrop && !AppThemePalette.SolarizedLight.UseMicaBackdrop,
              "named themes disable Mica so exact hues show");

        // 3. TerminalPaletteChoice enum metadata, TryParse, and macOS-parity Resolve rules
        var choices = TerminalPaletteChoiceExtensions.All;
        Check(choices.Length == 11, $"expected 11 terminal palettes, got {choices.Length}");
        var paletteIds = new HashSet<string>(StringComparer.Ordinal);
        foreach (var choice in choices)
        {
            string id = choice.Id();
            Check(paletteIds.Add(id), $"duplicate palette id {id}");
            Check(!string.IsNullOrWhiteSpace(choice.Title()), $"empty title for {id}");
            Check(TerminalPaletteChoiceExtensions.TryParse(id, out var parsed) && parsed == choice, $"round-trip {id}");
            var resolved = TerminalPalette.Resolve(choice, systemIsDark: true);
            Check(resolved.Ansi.Length == 16, $"{id} must have 16 ANSI colors");
        }
        Check(!TerminalPaletteChoiceExtensions.TryParse("bogus", out _), "unknown palette rejected");

        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.System, true), TerminalPalette.Dark), "system dark terminal");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.System, false), TerminalPalette.Light), "system light terminal");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.HighContrast, true), TerminalPalette.HighContrastDark), "HC dark");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.HighContrast, false), TerminalPalette.HighContrastLight), "HC light");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.System), TerminalPalette.GithubDark), "app system dark");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, false, AppearanceTheme.System), TerminalPalette.SolarizedLight), "app system light");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, false, AppearanceTheme.Dark), TerminalPalette.GithubDark), "app dark");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.Light), TerminalPalette.SolarizedLight), "app light");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.SolarizedLight), TerminalPalette.SolarizedLight), "app solarized");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.MidnightOps), TerminalPalette.MidnightOps), "app midnight-ops");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.Dracula), TerminalPalette.Dracula), "app dracula");
        Check(Equals(TerminalPalette.Resolve(TerminalPaletteChoice.App, true, AppearanceTheme.Nord), TerminalPalette.Nord), "app nord");

        // 4. WCAG contrast enforcement on both dark and light terminal backgrounds
        var lowDarkFg = TerminalPalette.Dark.AdjustedForeground(ArgbColor.FromRgb(0x11151B), TerminalPalette.Dark.Background);
        Check(ColorContrast.ContrastRatio(lowDarkFg, TerminalPalette.Dark.Background) >= 3.0, "dark adjusted contrast >= 3.0");
        var lowLightFg = TerminalPalette.Light.AdjustedForeground(ArgbColor.FromRgb(0xF0F1F2), TerminalPalette.Light.Background);
        Check(ColorContrast.ContrastRatio(lowLightFg, TerminalPalette.Light.Background) >= 3.0, "light adjusted contrast >= 3.0");
        var hcDarkFg = TerminalPalette.HighContrastDark.AdjustedForeground(ArgbColor.FromRgb(0x303030), TerminalPalette.HighContrastDark.Background);
        Check(ColorContrast.ContrastRatio(hcDarkFg, TerminalPalette.HighContrastDark.Background) >= 7.0, "HC dark adjusted contrast >= 7.0");
        var hcLightFg = TerminalPalette.HighContrastLight.AdjustedForeground(ArgbColor.FromRgb(0xCCCCCC), TerminalPalette.HighContrastLight.Background);
        Check(ColorContrast.ContrastRatio(hcLightFg, TerminalPalette.HighContrastLight.Background) >= 7.0, "HC light adjusted contrast >= 7.0");

        foreach (var light in new[] { true, false })
        {
            var paper = ArgbColor.FromRgb(light ? 0xFFFFFFu : 0u);
            var ink = ArgbColor.FromRgb(light ? 0u : 0xFFFFFFu);
            var highlight = ArgbColor.FromRgb(light ? 0x00288Cu : 0xFFE600u);
            var hc = AppThemePalette.Dracula.WithSystemContrast(paper, ink, highlight, paper);
            Check(!hc.UseMicaBackdrop && hc.IsLight == light, "system contrast suppresses Mica");
            Check(hc.InputBg == paper && hc.Text3 == ink && hc.ControlBorder == ink, "system contrast colors");
            Check(hc.ActionFill == highlight && hc.TextOnAccent == paper, "system highlight pair");
        }
        VerifyRendering();
        Console.WriteLine("PASS appearance themes (7), terminal palettes (11), system follow, and WCAG contrast");
    }

    private static void VerifyRendering()
    {
        using var vt = new VtSession(20, 3);
        vt.Feed("\u001b[40mtest\u001b[0m中文"u8);
        var frame = vt.Frame(true);
        var style = frame.Rows[0][0].Style;
        Check(style.Foreground == null && style.Background == "index:0", "Ghostty background-only style");
        var light = TerminalPalette.Light;
        var cell = TerminalColors.Cell(light, style, false);
        Check(cell.Paper == light.AnsiColor(0) && ColorContrast.ContrastRatio(cell.Ink, cell.Paper) >= 3,
            "light background-only SGR 40");
        Check(TerminalColors.Resolve("index:196", default, light).ToRgb() == 0xFF0000, "256-color cube");
        Check(TerminalColors.Resolve("index:232", default, light).ToRgb() == 0x080808, "256-color grayscale");
        Check(TerminalColors.Resolve("#FFD012", default, light).ToRgb() == 0xFFD012, "true color");
        Check(TerminalColors.Cell(light, new VtStyle(Flags: 16), false) == (light.Background, light.Foreground), "inverse");
        Check(TerminalColors.Cell(light, new VtStyle(Flags: 4), false).Ink.A == 145, "dim");
        Check(TerminalColors.Selection(frame, 0, (4, 4)) == (4, 6), "select wide lead");
        Check(TerminalColors.Selection(frame, 0, (5, 5)) == (4, 6), "select wide tail");
        Check(TerminalColors.Selection(frame, 1, (18, 21)) == (0, 2), "multiline selection");
        Check(TerminalColors.Selection(frame with { RawRows = [7, 10, 11] }, 1, (201, 203)) == (1, 4), "folded selection");

        foreach (var choice in TerminalPaletteChoiceExtensions.All)
        foreach (bool dark in new[] { true, false })
        foreach (var theme in AppearanceThemeExtensions.All)
        {
            var p = TerminalPalette.Resolve(choice, dark, theme);
            Check(TerminalColors.Cell(p, new VtStyle("index:2", "#EEEEEE", Flags: 20), true)
                == (p.SelectionForeground, p.SelectionBackground), $"{choice} selection colors");
            Check(TerminalColors.Cell(p, default, false) == (p.Foreground, p.Background), "default colors");
            var colors = new FilePreviewColors(p);
            foreach (var bg in new[] { p.Background, colors.Match })
            {
                double floor = p.IsHighContrast ? 7 : 4.5;
                Check(ColorContrast.ContrastRatio(colors.Text, bg) >= floor, $"{choice} preview text");
                foreach (var token in Enum.GetValues<PreviewToken>())
                    Check(ColorContrast.ContrastRatio(colors[token], bg) >= floor, $"{choice} preview {token}");
            }
        }
        Console.WriteLine("PASS Ghostty SGR 40, selection, folded rows and file preview contrast");
    }
}
