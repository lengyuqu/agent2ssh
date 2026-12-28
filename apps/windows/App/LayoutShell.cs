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
    private WorkspaceOverlay overlay;
    private Control? overlayReturnFocus;
    private bool? lastHostNarrow;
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

            Show(LayoutRegion.Nav, true);
            Show(LayoutRegion.Foot, true);
            Show(LayoutRegion.Tabs, terminal);
            Show(LayoutRegion.Tools, terminal);
            Show(LayoutRegion.Headers, terminal && set.Shows(LayoutRegion.Headers));
            Show(LayoutRegion.Hosts, true);
            Show(LayoutRegion.FileBar, true);
            Show(LayoutRegion.Local, true);
            Show(LayoutRegion.Remote, true);
            Show(LayoutRegion.Queue, terminal && set.Shows(LayoutRegion.Queue));
            Show(LayoutRegion.Gate, true);
            Show(LayoutRegion.Activity, true);
            Show(LayoutRegion.Audit, true);
            Show(LayoutRegion.Creds, true);

            // Only the five large panels/bars return their extent when collapsed.
            NavColumn.Width = new GridLength(60);
            TitleRow.Height = new GridLength(compact ? 36 : 40);
            TabRow.Height = new GridLength(0);
            SshTabs.Height = compact ? 32 : 36;
            if (NewTerminalLabel != null)
                NewTerminalLabel.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
            if (TitleBrandText != null && TitleSlash != null)
                TitleBrandText.Visibility = TitleSlash.Visibility = remotePage ? Visibility.Visible : Visibility.Collapsed;
            ClampTabStripWidth();
            ToolsRow.Height = terminal ? new GridLength(compact ? 34 : 38) : new GridLength(0);
            ResidentRow.Height = new GridLength(0);
            QueueRow.Height = Shown(LayoutRegion.Queue) ? new GridLength(compact ? 32 : 34) : new GridLength(0);
            FootRow.Height = new GridLength(28);

            // files / review are panels, not strips: their switch decides whether they exist.
            bool files = terminal && (set.Shows(LayoutRegion.Files) || overlay.Region == LayoutRegion.Files);
            Grid.SetRow(FilesPanel, overlay.Region == LayoutRegion.Files ? 0 : 1);
            FilesPanel.VerticalAlignment = overlay.Region == LayoutRegion.Files
                ? VerticalAlignment.Bottom : VerticalAlignment.Stretch;
            Canvas.SetZIndex(FilesPanel, overlay.Region == LayoutRegion.Files ? 2 : 0);
            FilesPanel.Visibility = files ? Visibility.Visible : Visibility.Collapsed;

            bool review = WorkspaceLayout.Shows(overlay, LayoutRegion.Review, ReviewOverlays, set.Shows(LayoutRegion.Review));
            bool docked = review && overlay.Region != LayoutRegion.Review;
            ReviewSidebar.Visibility = review ? Visibility.Visible : Visibility.Collapsed;
            ReviewBackdrop.Visibility = overlay is { Region: LayoutRegion.Review, IsPeek: false }
                ? Visibility.Visible : Visibility.Collapsed;
            SidebarBackdrop.Visibility = overlay is { Region: LayoutRegion.Side, IsPeek: false }
                ? Visibility.Visible : Visibility.Collapsed;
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
            MenuFiles.Text = filesOpen ? "收起终端文件" : "终端文件";
            UpdateResidentBar();
            UpdateNavHighlight();
            if (LeftGrip != null) SyncGrips();
            LayoutHostSidebar();
            SyncFiles();
            SizeFilePanel();
            LayoutPaneSurfaces();
            LayoutTerminal();
        }
        finally { applyingLayout = false; }
    }

    private void ClampTabStripWidth()
    {
        if (TopChromeGrid != null && TopChromeGrid.ActualWidth > 0)
            SshTabs.MaxWidth = Math.Max(180, TopChromeGrid.ActualWidth - 460);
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

    /// <summary>The resident strip stays hidden because nav, tabs, tools and status remain visible in focus mode.</summary>
    private void UpdateResidentBar()
    {
        ResidentBar.Visibility = Visibility.Collapsed;
    }

    private void SelectMode(LayoutMode next)
    {
        if (next == mode) return;
        ClearWorkspaceOverlay();
        overlayReturnFocus = null;
        // Entering focus remembers the mode to return to; leaving it restores that mode.
        if (next == LayoutMode.Focus) layout.EnterFocus();
        else if (mode == LayoutMode.Focus) layout.ExitFocus();
        if (next != LayoutMode.Focus) layout.Switch(next);
        mode = next;
        locatedHost = null;
        RebuildList();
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
        if (!LayoutRegionInfo.IsCollapsible(region)) return;
        if (overlay.Region == region) ClearWorkspaceOverlay();
        var set = ModePreferences;
        set[region] = visible ? RegionState.On : RegionState.Off;
        if (visible && (region == LayoutRegion.Side && SidebarOverlays ||
                        region == LayoutRegion.Review && ReviewOverlays))
        {
            SetWorkspaceSidebar(region, true);
        }
        else ApplyLayout();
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
        ClearWorkspaceOverlay();
        layout.ResetMode(mode);
        locatedHost = null;
        RebuildList();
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
        if (!ModePreferences.EdgePeek || composing || closeDialog || settingsOpen || paletteOpen ||
            overlay.Region != null || !CanPeekRegion(region)) return;
        overlay = WorkspaceOverlay.Peek(region);
        ApplyLayout();
    }

    private void EndPeek()
    {
        if (overlay.IsPeek) DismissWorkspaceOverlay(restoreFocus: false);
    }

    /// <summary>Wires the layout hosts and the five collapsible switches once the window is constructed.</summary>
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

        foreach (var toggle in new[] { RegionSide, RegionHeaders, RegionFiles, RegionQueue, RegionReview })
        {
            if (Enum.TryParse<LayoutRegion>(toggle.Tag as string, out var region))
                layoutSwitches[region] = toggle;
        }
        RegisterRegion(LayoutRegion.Headers, PaneHeaderOverlay);

        BindGrip(LeftGrip, LayoutRegion.Side);
        BindGrip(RightGrip, LayoutRegion.Review);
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
            if (overlay.IsPeek && edgeCandidate == null) EndPeek();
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
                if (overlay.IsPeek && !InWorkspacePeek(point.Position) && !SidebarContainsFocus(overlay.Region!.Value)) leave.Start();
                else leave.Stop();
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
        Root.AddHandler(UIElement.PointerExitedEvent, new PointerEventHandler((_, e) =>
        {
            var position = e.GetCurrentPoint(Root).Position;
            if (position.X >= 0 && position.X < Root.ActualWidth &&
                position.Y >= 0 && position.Y < Root.ActualHeight) return;
            edgeCandidate = null;
            hover.Stop();
            if (overlay.IsPeek && !SidebarContainsFocus(overlay.Region!.Value)) leave.Start();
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
        const double Band = 10;
        if (!bounds.Contains(point)) return null;
        if (CanPeekRegion(LayoutRegion.Side) && point.X <= Band) return LayoutRegion.Side;
        if (CanPeekRegion(LayoutRegion.Review) && point.X >= bounds.Width - Band) return LayoutRegion.Review;
        if (CanPeekRegion(LayoutRegion.Files) && point.Y >= bounds.Height - Band) return LayoutRegion.Files;
        return null;
    }

    /// <summary>Clicking a grip or its preview is the explicit act that persists the region.</summary>
    private void FixRegion(LayoutRegion region)
    {
        switch (region)
        {
            case LayoutRegion.Side: SetHostSidebar(true, focusSearch: true); break;
            case LayoutRegion.Review: ShowApprovals(ApprovalsTab, new RoutedEventArgs()); break;
            default: ToggleRegion(region, true); SyncLayoutSwitches(); break;
        }
    }

    /// <summary>A grip only exists while its region is collapsed, so it never covers content.</summary>
    private bool ReviewOverlays => WorkspaceLayout.ReviewNeedsOverlay(Root.ActualWidth,
        !SidebarOverlays && ModePreferences.Shows(LayoutRegion.Side) ? ModePreferences.SidebarWidth : 0);

    private bool CanPeekRegion(LayoutRegion region) => overlay.Region != region && (region switch
    {
        LayoutRegion.Side => SidebarOverlays || !ModePreferences.Shows(region),
        LayoutRegion.Review => ReviewOverlays || !ModePreferences.Shows(region),
        LayoutRegion.Files => !remotePage && currentPane != null && !ModePreferences.Shows(region),
        _ => false
    });

    private bool InWorkspacePeek(Windows.Foundation.Point point) => overlay.Region switch
    {
        LayoutRegion.Side => point.X >= 0 && point.X <= HostSidebar.Width,
        LayoutRegion.Review => point.X >= ContentArea.ActualWidth - ReviewSidebar.Width,
        LayoutRegion.Files => point.Y >= ContentArea.ActualHeight - FilesPanel.Height,
        _ => false
    };

    private bool SidebarContainsFocus(LayoutRegion region)
    {
        if (Root.XamlRoot == null) return false;
        var sidebar = region == LayoutRegion.Side ? HostSidebar :
            region == LayoutRegion.Review ? ReviewSidebar : FilesPanel;
        for (var element = FocusManager.GetFocusedElement(Root.XamlRoot) as DependencyObject;
             element != null; element = VisualTreeHelper.GetParent(element))
        {
            if (ReferenceEquals(element, sidebar)) return true;
        }
        return false;
    }

    private void SetWorkspaceSidebar(LayoutRegion region, bool open, bool transient = false)
    {
        bool narrow = region == LayoutRegion.Side ? SidebarOverlays : ReviewOverlays;
        if ((narrow || transient) && open)
        {
            if (overlay.Region == null || overlay.IsPeek)
                overlayReturnFocus = Root.XamlRoot == null ? null :
                    FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
            overlay = WorkspaceOverlay.Open(region);
        }
        else
        {
            if (overlay.Region == region) ClearWorkspaceOverlay();
            if (!narrow && ModePreferences.Shows(region) != open)
            {
                ModePreferences[region] = open ? RegionState.On : RegionState.Off;
                SaveLayout();
            }
        }
        ApplyLayout();
        SyncLayoutSwitches();
    }

    private void ClearWorkspaceOverlay()
    {
        overlay = default;
        edgeCandidate = null;
        edgeHover?.Stop();
        edgeLeave?.Stop();
    }

    private bool DismissWorkspaceOverlay(bool restoreFocus = true)
    {
        if (overlay.Region is not { } region) return false;
        ClearWorkspaceOverlay();
        ApplyLayout();
        if (restoreFocus) RestoreSidebarFocus(region);
        else overlayReturnFocus = null;
        return true;
    }

    private void RestoreSidebarFocus(LayoutRegion region)
    {
        var previous = overlayReturnFocus;
        overlayReturnFocus = null;
        if (previous != null && previous.XamlRoot == Root.XamlRoot && previous.Focus(FocusState.Programmatic)) return;
        if (!remotePage && AcceptInput) FocusTerminal();
        else (region == LayoutRegion.Side ? HostsTab : ApprovalsTab).Focus(FocusState.Programmatic);
    }

    private void WorkspaceBackdropTapped(object sender, TappedRoutedEventArgs e)
    {
        e.Handled = DismissWorkspaceOverlay();
    }

    private void ReflowWorkspaceOverlay()
    {
        if (overlay is { Region: LayoutRegion.Side, IsPeek: false } && !SidebarOverlays ||
            overlay is { Region: LayoutRegion.Review, IsPeek: false } && !ReviewOverlays)
        {
            var region = overlay.Region!.Value;
            ClearWorkspaceOverlay();
            if (!ModePreferences.Shows(region) && SidebarContainsFocus(region))
                RestoreSidebarFocus(region);
            else overlayReturnFocus = null;
        }
        bool narrow = SidebarOverlays;
        overlay = WorkspaceLayout.ReflowHost(overlay, lastHostNarrow != true && narrow,
            ModePreferences.Shows(LayoutRegion.Side));
        lastHostNarrow = narrow;
        ApplyLayout();
    }

    private void SyncGrips()
    {
        var set = ModePreferences;
        LeftGrip.Visibility = !sidebarOpen || overlay is { Region: LayoutRegion.Side, IsPeek: true }
            ? Visibility.Visible : Visibility.Collapsed;
        RightGrip.Visibility = CanPeekRegion(LayoutRegion.Review) || overlay is { Region: LayoutRegion.Review, IsPeek: true }
            ? Visibility.Visible : Visibility.Collapsed;
        BottomGrip.Visibility = !remotePage && !set.Shows(LayoutRegion.Files) ? Visibility.Visible : Visibility.Collapsed;

        bool peekingAllowed = set.EdgePeek;
        ToolTipService.SetToolTip(LeftGrip, peekingAllowed ? "临时查看主机面板，点击固定" : "点击固定主机面板");
        ToolTipService.SetToolTip(RightGrip, peekingAllowed ? "临时查看审批侧栏，点击固定" : "点击固定审批侧栏");
    }
}