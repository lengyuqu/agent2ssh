using System;

namespace Agent2SSHNative;

internal static class FilePanelLayout
{
    // Reserve browser controls, transfer status and at least three 40-DIP rows
    // when the workspace can also keep a usable terminal viewport.
    private const double ComfortablePanelHeight = 306;
    private const double TerminalBrowserPairWidth = 438;
    private const double IndependentBrowserPairWidth = 620;

    internal static bool TerminalSingleBrowser(double width) => width < TerminalBrowserPairWidth;
    internal static bool IndependentSingleBrowser(double width) => width < IndependentBrowserPairWidth;

    internal static (bool Local, bool Ssh, bool Peer, bool Switch) Browsers(
        bool shell, bool peer, bool narrow, bool remote)
    {
        if (shell && !peer) return (true, false, false, false);
        bool right = !narrow || remote;
        return (!narrow || !remote, !shell && right, shell && right, narrow);
    }

    // Leave room for a terminal header, pane chrome and four whole rows, even
    // after a font change. A small hysteresis band prevents divider jitter.
    internal static (bool Exclusive, double Height) TerminalLayout(double available,
        double preference, bool expanded, double lineHeight, bool wasExclusive)
    {
        if (available <= 0) return (false, 0);
        double reserve = 56 + Math.Max(16, lineHeight) * 4;
        const double browser = 228;
        bool exclusive = available < reserve + browser + (wasExclusive ? 30 : 0);
        if (exclusive) return (true, available);
        double limit = available - reserve;
        // Leave at least one row of expansion travel whenever the workspace permits it.
        double normal = Math.Max(browser, Math.Min(limit - lineHeight, TerminalPanelHeight(available, preference, false)));
        return (false, expanded ? limit : normal);
    }

    internal static double TerminalPanelHeight(double height, double preference, bool expanded)
    {
        if (height <= 0) return 0;
        double terminalReserve = expanded ? Math.Min(64, height * .20) : Math.Min(120, height * .27);
        double limit = height - terminalReserve;
        if (expanded) return limit;
        return Math.Min(limit, Math.Max(height * preference, ComfortablePanelHeight));
    }
}
