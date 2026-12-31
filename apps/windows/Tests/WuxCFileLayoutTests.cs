namespace Agent2SSHNative;

internal static class WuxCFileLayoutTests
{
    internal static void Verify()
    {
        var stored = LayoutModePreferences.Defaults(LayoutMode.Standard);
        double preference = stored.FileHeight;

        double atDefault = FilePanelLayout.TerminalPanelHeight(600, preference, expanded: false);
        double atShort = FilePanelLayout.TerminalPanelHeight(402, preference, expanded: false);
        double atWide = FilePanelLayout.TerminalPanelHeight(824, preference, expanded: false);
        Check(atDefault >= 300 && 600 - atDefault >= 120, "default workspace preserves directory and terminal space");
        Check(atShort >= 282 && 402 - atShort >= 100, "short workspace still reserves a terminal viewport");
        Check(atWide == 824 * preference, "wide workspace uses the stored ratio when it fits");
        double expanded = FilePanelLayout.TerminalPanelHeight(402, preference, expanded: true);
        Check(expanded > atShort && 402 - expanded >= 60, "temporary expansion keeps a visible terminal");
        Check(FilePanelLayout.TerminalPanelHeight(402, stored.FileHeight, expanded: false) == atShort &&
            preference == stored.FileHeight, "temporary expansion never writes the layout preference");
        Check(FilePanelLayout.TerminalPanelHeight(0, preference, expanded: false) == 0 &&
            FilePanelLayout.TerminalPanelHeight(120, preference, expanded: false) < 120,
            "unmeasured and very small surfaces stay within their bounds");

        Check(FilePanelLayout.TerminalLayout(316, preference, false, 24, false).Exclusive,
            "one-line terminal is not a usable split");
        Check(FilePanelLayout.TerminalLayout(392, preference, false, 24, true).Exclusive &&
            !FilePanelLayout.TerminalLayout(392, preference, false, 24, false).Exclusive, "split hysteresis");
        foreach (double line in new double[] { 18, 24, 36 })
        foreach (bool enlarged in new[] { false, true })
        for (int h = 200; h <= 860; h++)
        {
            var view = FilePanelLayout.TerminalLayout(h, preference, enlarged, line, false);
            Check(view.Exclusive ? view.Height == h : h - view.Height >= 56 + 4 * line && view.Height >= 228,
                "file/terminal row budget");
        }
        Check(!FilePanelLayout.TerminalSingleBrowser(610) && FilePanelLayout.TerminalSingleBrowser(410),
            "terminal file browsers can switch to one column");
        Check(!FilePanelLayout.IndependentSingleBrowser(780) && FilePanelLayout.IndependentSingleBrowser(575),
            "independent files use both columns at the review size and switch below it");
        Console.WriteLine("PASS WUX-C file panel sizing, ratio restoration and column breakpoints");
    }

    private static void Check(bool passed, string message)
    {
        if (!passed) throw new InvalidDataException("WUX-C " + message);
    }
}
