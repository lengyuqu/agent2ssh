using System;

namespace Agent2SSHNative;

// Match highlighting changes only the background. Pick each syntax color once against the
// less favorable of the two surfaces, so stepping through results preserves the token runs.
internal sealed class FilePreviewColors
{
    private readonly ArgbColor[] ink = new ArgbColor[Enum.GetValues<PreviewToken>().Length];
    internal ArgbColor Match { get; }
    internal ArgbColor Text { get; }
    internal ArgbColor this[PreviewToken token] => ink[(int)token];

    internal FilePreviewColors(TerminalPalette palette)
    {
        Match = ColorContrast.Blend(palette.Background, palette.Foreground, 0.17);
        double floor = palette.IsHighContrast ? 7 : 4.5;
        Text = ColorContrast.EnsureContrast(palette.Foreground, Match, floor);
        foreach (var token in Enum.GetValues<PreviewToken>())
        {
            int slot = token switch
            {
                PreviewToken.Comment or PreviewToken.Trace or PreviewToken.Timestamp => 8,
                PreviewToken.Keyword or PreviewToken.Error or PreviewToken.Fatal => 1,
                PreviewToken.String or PreviewToken.Notice => 2,
                PreviewToken.Number or PreviewToken.Debug => 4,
                PreviewToken.Literal or PreviewToken.Attribute or PreviewToken.Warn => 3,
                PreviewToken.Key => 5,
                PreviewToken.Variable or PreviewToken.Info => 6,
                _ => -1
            };
            ink[(int)token] = slot < 0 ? Text : ColorContrast.EnsureContrast(palette.AnsiColor(slot), Match, floor);
        }
    }
}
