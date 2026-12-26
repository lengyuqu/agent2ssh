namespace Agent2SSHNative;

/// <summary>One temporary surface at a time. Only LayoutPreferences is saved.</summary>
internal readonly record struct WorkspaceOverlay(LayoutRegion? Region, bool IsPeek)
{
    internal static WorkspaceOverlay Open(LayoutRegion region) => new(region, false);
    internal static WorkspaceOverlay Peek(LayoutRegion region) => new(region, true);
}

internal enum WorkspaceHostState { Waiting, Loading, Failed, Empty, Configured }

internal static class WorkspaceLayout
{
    internal const double HostDockWidth = 940;

    internal static bool ReviewNeedsOverlay(double rootWidth, double dockedSidebarWidth) =>
        rootWidth - 64 - dockedSidebarWidth < 900;

    internal static bool Shows(WorkspaceOverlay overlay, LayoutRegion region, bool narrow, bool preferred) =>
        overlay.Region == region || (!narrow && preferred);

    internal static WorkspaceOverlay ReflowHost(WorkspaceOverlay overlay, bool enteringNarrow, bool preferred) =>
        enteringNarrow && preferred && overlay.Region == null ? WorkspaceOverlay.Open(LayoutRegion.Side) : overlay;

    internal static WorkspaceHostState HostState(bool discovering, int? hostCount, bool failed)
    {
        if (discovering) return WorkspaceHostState.Loading;
        if (hostCount is int count) return count == 0 ? WorkspaceHostState.Empty : WorkspaceHostState.Configured;
        return failed ? WorkspaceHostState.Failed : WorkspaceHostState.Waiting;
    }
}
