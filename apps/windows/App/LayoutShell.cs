using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Microsoft.UI.Dispatching;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private LayoutPreferences layout = LayoutPreferences.Defaults();
    private readonly LayoutStore layoutStore = new();
    private readonly Dictionary<LayoutRegion, ToggleButton> layoutSwitches = new();
    private readonly Dictionary<LayoutRegion, FrameworkElement> layoutHosts = new();
    private LayoutMode mode = LayoutMode.Standard;
    private bool applyingLayout;
    private LayoutRegion? peeking;
    private LayoutRegion? edgeCandidate;
    private bool edgeDrag;
    private DispatcherTimer? edgeHover, edgeLeave;

    private LayoutModePreferences ModePreferences => layout.For(mode);

    /// <summary>Reads the per-user layout before the first pass over the window.</summary>
    private void LoadLayout()
    {
        layout = layoutStore.Load();
        mode = layout.LastMode;
        ApplyLayout();
        ShowLayoutNotice(layout.Notice);
    }

    private void ShowLayoutNotice(string? notice)
    {
        LayoutNotice.Text = notice ?? "";
        LayoutNotice.Visibility = string.IsNullOrEmpty(notice) ? Visibility.Collapsed : Visibility.Visible;
    }

    /// <summary>
    /// Computes what the window shows from the mode preference, the current page, available
    /// space and any temporary preview. Rendering never writes back into the preference.
    /// </summary>
    private void ApplyLayout()
    {
        if (applyingLayout || Root == null) return;
        applyingLayout = true;
        try
        {
            var set = ModePreferences;
            bool compact = mode == LayoutMode.Compact;
            bool terminal = !remotePage;

            Show(LayoutRegion.Nav, set.Shows(LayoutRegion.Nav));
            Show(LayoutRegion.Foot, set.Shows(LayoutRegion.Foot));
            Show(LayoutRegion.Tabs, terminal && set.Shows(LayoutRegion.Tabs));
            Show(LayoutRegion.Tools, terminal && set.Shows(LayoutRegion.Tools));
            Show(LayoutRegion.Headers, terminal && set.Shows(LayoutRegion.Headers));
            Show(LayoutRegion.Hosts, set.Shows(LayoutRegion.Hosts));
            Show(LayoutRegion.FileBar, set.Shows(LayoutRegion.FileBar));
            Show(LayoutRegion.Local, set.Shows(LayoutRegion.Local));
            Show(LayoutRegion.Remote, set.Shows(LayoutRegion.Remote));
            Show(LayoutRegion.Queue, set.Shows(LayoutRegion.Queue));
            Show(LayoutRegion.Gate, set.Shows(LayoutRegion.Gate));
            Show(LayoutRegion.Activity, set.Shows(LayoutRegion.Activity));
            Show(LayoutRegion.Audit, set.Shows(LayoutRegion.Audit));
            Show(LayoutRegion.Creds, set.Shows(LayoutRegion.Creds));

            // A collapsed region returns its whole extent: no spacer rows or empty columns.
            NavColumn.Width = Shown(LayoutRegion.Nav) ? new GridLength(64) : new GridLength(0);
            TabRow.Height = Shown(LayoutRegion.Tabs) ? new GridLength(compact ? 38 : 42) : new GridLength(0);
            SshTabs.Height = compact ? 38 : 42;
            ToolsRow.Height = Shown(LayoutRegion.Tools) ? new GridLength(compact ? 40 : 48) : new GridLength(0);
            ResidentRow.Height = mode == LayoutMode.Focus ? new GridLength(36) : new GridLength(0);
            QueueRow.Height = Shown(LayoutRegion.Queue) ? new GridLength(compact ? 42 : 50) : new GridLength(0);
            FootRow.Height = Shown(LayoutRegion.Foot) ? new GridLength(32) : new GridLength(0);

            // files / review are panels, not strips: their switch decides whether they exist.
            bool files = terminal && set.Shows(LayoutRegion.Files);
            FilesPanel.Visibility = files ? Visibility.Visible : Visibility.Collapsed;
            bool review = set.Shows(LayoutRegion.Review);
            ReviewSidebar.Visibility = review ? Visibility.Visible : Visibility.Collapsed;
            // Dock beside the page only when there is room. Narrow windows overlay the sidebar
            // across both columns (right aligned) instead of squeezing it into the zero-width
            // second column, which placed it outside the window.
            bool docked = review && ContentArea.ActualWidth >= 900;
            Grid.SetColumn(ReviewSidebar, docked ? 1 : 0);
            Grid.SetColumnSpan(ReviewSidebar, docked ? 1 : 2);
            Canvas.SetZIndex(ReviewSidebar, docked ? 1 : 8);
            ReviewSidebar.HorizontalAlignment = docked ? HorizontalAlignment.Stretch : HorizontalAlignment.Right;
            ReviewColumn.Width = docked ? new GridLength(360) : new GridLength(0);
            ReviewSidebar.Width = docked ? 360 : Math.Min(360, Math.Max(260, ContentArea.ActualWidth * .8));

            ModeName.Text = ModeTitle(mode);
            ToolTipService.SetToolTip(LayoutButton, $"布局与工具栏 · Ctrl+Shift+L · 当前{ModeTitle(mode)}模式");
            AutomationProperties.SetHelpText(LayoutButton, $"布局与工具栏，当前{ModeTitle(mode)}模式");
            ExitFocus.Visibility = mode == LayoutMode.Focus ? Visibility.Visible : Visibility.Collapsed;
            // The title menu is the recovery entry once the rail is gone. It stays available in
            // every mode because it also carries commands the rail has no page for (tunnel,
            // execution, tab naming); with the rail shown it is simply a second path to them.
            PageMenu.Visibility = Visibility.Visible;
            MenuHosts.Text = sidebarOpen ? "收起主机侧栏" : "显示主机侧栏";
            MenuFiles.Text = filesOpen ? "收起终端文件" : "终端文件";
            UpdateResidentBar();
            if (LeftGrip != null) SyncGrips();
            LayoutHostSidebar();
            SyncFiles();
            SizeFilePanel();
            LayoutPaneSurfaces();
            LayoutTerminal();
        }
        finally { applyingLayout = false; }
    }

    private static string ModeTitle(LayoutMode mode) => mode switch
    {
        LayoutMode.Compact => "紧凑",
        LayoutMode.Focus => "专注",
        _ => "标准"
    };

    /// <summary>Shows or hides one region and reports whether it is now visible.</summary>
    private bool Show(LayoutRegion region, bool visible)
    {
        if (layoutHosts.TryGetValue(region, out var host))
            host.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        return visible;
    }

    private bool Shown(LayoutRegion region) =>
        layoutHosts.TryGetValue(region, out var host) && host.Visibility == Visibility.Visible;

    private void RegisterRegion(LayoutRegion region, FrameworkElement host) => layoutHosts[region] = host;

    /// <summary>The smallest resident strip: target, pending work and the way out of focus.</summary>
    private void UpdateResidentBar()
    {
        ResidentBar.Visibility = mode == LayoutMode.Focus ? Visibility.Visible : Visibility.Collapsed;
        if (mode != LayoutMode.Focus) return;
        ResidentTarget.Text = currentPane?.Label ?? (remotePage ? "非终端页" : "离线终端");
        ToolTipService.SetToolTip(ResidentTarget, currentPane?.Host.Address ?? "离线样例");
        int pending = cards.Values.Count(card => card.Approval.Status == "pending");
        ResidentPending.Text = pending == 0 ? "" : $"待审批 {pending}";
        ResidentPending.Visibility = pending == 0 ? Visibility.Collapsed : Visibility.Visible;
        int transfers = Panes.Count(tab => tab.Files.Transfer != null);
        ResidentTransfer.Text = transfers == 0 ? "" : $"传输 {transfers}";
        ResidentTransfer.Visibility = transfers == 0 ? Visibility.Collapsed : Visibility.Visible;
        string warnings = currentPane?.Warning is { } warning ? $" · {warning}" : "";
        AutomationProperties.SetName(ResidentBar, $"专注常驻条 · {ResidentTarget.Text}{warnings}");
    }

    private void SelectMode(LayoutMode next)
    {
        if (next == mode) return;
        // Entering focus remembers the mode to return to; leaving it restores that mode.
        if (next == LayoutMode.Focus) layout.EnterFocus();
        else if (mode == LayoutMode.Focus) layout.ExitFocus();
        if (next != LayoutMode.Focus) layout.Switch(next);
        mode = next;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
        // A mode change reflows the grid; it never recreates a session or replays input.
        if (!remotePage) FocusTerminal();
    }

    private void ExitFocusMode(object sender, RoutedEventArgs e)
    {
        SelectMode(layout.FocusSource is LayoutMode.Focus ? LayoutMode.Standard : layout.FocusSource);
    }

    private void SaveLayout()
    {
        layout.LastMode = mode;
        layoutStore.Save(layout);
        ShowLayoutNotice(layout.Notice);
    }

    private void ToggleRegion(LayoutRegion region, bool visible)
    {
        var set = ModePreferences;
        set[region] = visible ? RegionState.On : RegionState.Off;
        ApplyLayout();
        SaveLayout();
    }

    private void SyncLayoutSwitches()
    {
        applyingLayout = true;
        try
        {
            var set = ModePreferences;
            foreach (var (region, toggle) in layoutSwitches)
            {
                toggle.IsChecked = set.Shows(region);
                AutomationProperties.SetHelpText(toggle, (set.Shows(region) ? "已展开" : "已收起") + LayoutRegionInfo.Title(region));
            }
            LayoutStandard.IsChecked = mode == LayoutMode.Standard;
            LayoutCompact.IsChecked = mode == LayoutMode.Compact;
            LayoutFocus.IsChecked = mode == LayoutMode.Focus;
            LayoutReset.Content = $"恢复{ModeTitle(mode)}默认";
            SidebarWidthBox.Value = Math.Round(set.SidebarWidth);
            FileHeightBox.Value = Math.Round(set.FileHeight * 100);
            EdgePeekBox.IsChecked = set.EdgePeek;
        }
        finally { applyingLayout = false; }
    }

    private void LayoutModeChecked(object sender, RoutedEventArgs e)
    {
        if (applyingLayout) return;
        SelectMode(ReferenceEquals(sender, LayoutCompact) ? LayoutMode.Compact :
            ReferenceEquals(sender, LayoutFocus) ? LayoutMode.Focus : LayoutMode.Standard);
        SyncLayoutSwitches();
    }

    private void LayoutRegionClick(object sender, RoutedEventArgs e)
    {
        if (applyingLayout || sender is not ToggleButton { Tag: string name } toggle) return;
        if (!Enum.TryParse<LayoutRegion>(name, out var region)) return;
        ToggleRegion(region, toggle.IsChecked == true);
        SyncLayoutSwitches();
    }

    private void LayoutResetClick(object sender, RoutedEventArgs e)
    {
        // Only the current mode is reset; the other two preference sets are untouched.
        layout.ResetMode(mode);
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
    }

    private void SidebarWidthValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (applyingLayout || double.IsNaN(args.NewValue)) return;
        ModePreferences.SidebarWidth = Math.Clamp(args.NewValue,
            LayoutModePreferences.MinimumSidebar, LayoutModePreferences.MaximumSidebar);
        ApplyLayout();
        SaveLayout();
    }

    private void FileHeightValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (applyingLayout || double.IsNaN(args.NewValue)) return;
        ModePreferences.FileHeight = Math.Clamp(args.NewValue / 100,
            LayoutModePreferences.MinimumFileHeight, LayoutModePreferences.MaximumFileHeight);
        ApplyLayout();
        SaveLayout();
    }

    private void EdgePeekClick(object sender, RoutedEventArgs e)
    {
        if (applyingLayout) return;
        ModePreferences.EdgePeek = EdgePeekBox.IsChecked == true;
        if (!ModePreferences.EdgePeek) EndPeek();
        SaveLayout();
    }

    private void OpenLayoutFlyout(object sender, RoutedEventArgs e) => OpenLayoutFlyout();

    private void OpenLayoutFlyout()
    {
        SyncLayoutSwitches();
        LayoutFlyout.ShowAt(LayoutButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight });
    }

    private void CloseLayoutFlyout(object sender, RoutedEventArgs e) => LayoutFlyout.Hide();

    /// <summary>Ctrl+Shift+L and the three mode shortcuts, unless an IME or a dialog owns the key.</summary>
    private bool LayoutKey(VirtualKey key, bool ctrl, bool shift, bool alt)
    {
        if (!ctrl || !shift || alt || closeDialog || composing) return false;
        if (key == VirtualKey.L)
        {
            OpenLayoutFlyout();
            return true;
        }
        if (key is VirtualKey.Number1 or VirtualKey.Number2 or VirtualKey.Number3)
        {
            SelectMode(key == VirtualKey.Number1 ? LayoutMode.Standard :
                key == VirtualKey.Number2 ? LayoutMode.Compact : LayoutMode.Focus);
            return true;
        }
        return false;
    }

    /// <summary>Temporary edge preview: shows a region over the grid and never writes a preference.</summary>
    private void StartPeek(LayoutRegion region)
    {
        if (!ModePreferences.EdgePeek || composing || closeDialog || peeking != null) return;
        if (region is not (LayoutRegion.Side or LayoutRegion.Review or LayoutRegion.Files or LayoutRegion.Tabs)) return;
        peeking = region;
        ApplyLayout();
    }

    private void EndPeek()
    {
        if (peeking == null) return;
        edgeCandidate = null;
        peeking = null;
        ApplyLayout();
    }

    /// <summary>Wires the seventeen switches once the window is constructed.</summary>
    private void BindLayoutRegions()
    {
        RegisterRegion(LayoutRegion.Nav, NavRail);
        RegisterRegion(LayoutRegion.Foot, FootBar);
        RegisterRegion(LayoutRegion.Side, HostSidebar);
        RegisterRegion(LayoutRegion.Hosts, HostToolbar);
        RegisterRegion(LayoutRegion.Tabs, SshTabs);
        RegisterRegion(LayoutRegion.Tools, TerminalTools);
        RegisterRegion(LayoutRegion.Files, FilesPanel);
        RegisterRegion(LayoutRegion.FileBar, FileHeaderRow);
        RegisterRegion(LayoutRegion.Local, LocalBrowserControls);
        RegisterRegion(LayoutRegion.Remote, RemoteBrowserControls);
        RegisterRegion(LayoutRegion.Queue, QueueStrip);
        RegisterRegion(LayoutRegion.Review, ReviewSidebar);
        RegisterRegion(LayoutRegion.Gate, GateBar);
        RegisterRegion(LayoutRegion.Activity, ActivityToolbar);
        RegisterRegion(LayoutRegion.Audit, AuditFilterRow);
        RegisterRegion(LayoutRegion.Creds, CredentialTools);

        foreach (var toggle in new[] { RegionNav, RegionFoot, RegionSide, RegionHosts, RegionTabs, RegionTools,
                     RegionHeaders, RegionFiles, RegionFileBar, RegionLocal, RegionRemote, RegionQueue, RegionReview,
                     RegionGate, RegionActivity, RegionAudit, RegionCreds })
        {
            if (Enum.TryParse<LayoutRegion>(toggle.Tag as string, out var region))
                layoutSwitches[region] = toggle;
        }
        RegisterRegion(LayoutRegion.Headers, PaneHeaderOverlay);

        BindGrip(LeftGrip, LayoutRegion.Side);
        BindGrip(RightGrip, LayoutRegion.Review);
        BindGrip(TopGrip, LayoutRegion.Tabs);
        BindGrip(BottomGrip, LayoutRegion.Files);
        BindEdgePreview();
        SyncGrips();
    }

    /// <summary>
    /// An edge grip marks where a preview starts. The hit area is the window edge itself, so the
    /// preview does not depend on hitting a four-pixel mark at high DPI. Clicking fixes it.
    /// </summary>
    private void BindGrip(Button grip, LayoutRegion region)
    {
        grip.Click += (_, _) => FixRegion(region);
        AutomationProperties.SetAutomationId(grip, "Peek" + region);
    }

    /// <summary>Wires the four window edges: resting near one previews the matching region.</summary>
    private void BindEdgePreview()
    {
        var hover = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(260) };
        var leave = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(380) };
        hover.Tick += (_, _) =>
        {
            hover.Stop();
            if (edgeCandidate is { } candidate) StartPeek(candidate);
        };
        leave.Tick += (_, _) =>
        {
            leave.Stop();
            // The preview retracts when the pointer has left the edge band, whether it left
            // the window or moved into the grid.
            if (peeking != null && edgeCandidate == null) EndPeek();
        };
        edgeHover = hover;
        edgeLeave = leave;

        // Tracking happens at the window root so a child surface that handles the pointer
        // itself cannot hide the edge, and the band is the real window edge.
        Root.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler((_, e) =>
        {
            var point = e.GetCurrentPoint(ContentArea);
            var bounds = new Windows.Foundation.Rect(0, 0, ContentArea.ActualWidth, ContentArea.ActualHeight);
            if (!ModePreferences.EdgePeek || closeDialog || composing || edgeDrag)
            {
                hover.Stop();
                edgeCandidate = null;
                return;
            }
            var candidate = EdgeAt(point.Position, bounds);
            if (candidate == null)
            {
                edgeCandidate = null;
                hover.Stop();
                if (peeking != null) leave.Start();
                return;
            }
            leave.Stop();
            if (candidate != edgeCandidate)
            {
                edgeCandidate = candidate;
                hover.Stop();
                hover.Start();
            }
        }), true);
        Root.AddHandler(UIElement.PointerExitedEvent, new PointerEventHandler((_, _) =>
        {
            edgeCandidate = null;
            hover.Stop();
            if (peeking != null) leave.Start();
        }), true);
        // Dragging a divider, resizing or a modal must not pop a panel over the work.
        Root.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, _) =>
        {
            edgeDrag = true;
            hover.Stop();
            edgeCandidate = null;
        }), true);
        Root.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, _) => edgeDrag = false), true);
        Root.AddHandler(UIElement.PointerCaptureLostEvent, new PointerEventHandler((_, _) => edgeDrag = false), true);
    }

    /// <summary>The collapsed region whose edge the pointer is resting on, if any.</summary>
    private LayoutRegion? EdgeAt(Windows.Foundation.Point point, Windows.Foundation.Rect bounds)
    {
        var set = ModePreferences;
        const double Band = 10;
        if (!set.Shows(LayoutRegion.Side) && point.X <= Band) return LayoutRegion.Side;
        if (!set.Shows(LayoutRegion.Review) && point.X >= bounds.Width - Band) return LayoutRegion.Review;
        if (!set.Shows(LayoutRegion.Files) && point.Y >= bounds.Height - Band) return LayoutRegion.Files;
        if ((!set.Shows(LayoutRegion.Tabs) || !set.Shows(LayoutRegion.Tools)) && point.Y <= Band)
            return LayoutRegion.Tabs;
        return null;
    }

    /// <summary>Clicking a grip or its preview is the explicit act that persists the region.</summary>
    private void FixRegion(LayoutRegion region)
    {
        EndPeek();
        ModePreferences[region] = RegionState.On;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
    }

    /// <summary>A grip only exists while its region is collapsed, so it never covers content.</summary>
    private void SyncGrips()
    {
        var set = ModePreferences;
        LeftGrip.Visibility = set.Shows(LayoutRegion.Side) ? Visibility.Collapsed : Visibility.Visible;
        RightGrip.Visibility = set.Shows(LayoutRegion.Review) ? Visibility.Collapsed : Visibility.Visible;
        TopGrip.Visibility = set.Shows(LayoutRegion.Tabs) && set.Shows(LayoutRegion.Tools)
            ? Visibility.Collapsed : Visibility.Visible;
        BottomGrip.Visibility = set.Shows(LayoutRegion.Files) ? Visibility.Collapsed : Visibility.Visible;

        bool peekingAllowed = set.EdgePeek;
        ToolTipService.SetToolTip(LeftGrip, peekingAllowed ? "临时查看主机面板，点击固定" : "点击固定主机面板");
        ToolTipService.SetToolTip(RightGrip, peekingAllowed ? "临时查看审批侧栏，点击固定" : "点击固定审批侧栏");
    }
}