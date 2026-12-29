using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Windowing;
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
    private Control? layoutReturnFocus;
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
            bool terminalHasContent = terminal && TerminalContentVisible;
            bool nav = Show(LayoutRegion.Nav, set.Shows(LayoutRegion.Nav));
            bool foot = Show(LayoutRegion.Foot, set.Shows(LayoutRegion.Foot));
            bool tabsShown = Show(LayoutRegion.Tabs, terminal && set.Shows(LayoutRegion.Tabs));
            bool tools = Show(LayoutRegion.Tools, terminalHasContent && set.Shows(LayoutRegion.Tools));
            bool queue = Show(LayoutRegion.Queue, terminalHasContent && set.Shows(LayoutRegion.Queue));
            Show(LayoutRegion.Hosts, set.Shows(LayoutRegion.Hosts));
            Show(LayoutRegion.Gate, set.Shows(LayoutRegion.Gate));
            Show(LayoutRegion.Activity, set.Shows(LayoutRegion.Activity));
            Show(LayoutRegion.Audit, set.Shows(LayoutRegion.Audit));
            Show(LayoutRegion.Creds, set.Shows(LayoutRegion.Creds));

            TerminalFilesViewHost.ApplyLayoutPreferences(set);
            NavColumn.Width = new GridLength(nav ? WorkspaceLayout.NavigationWidth : 0);
            TitleRow.Height = new GridLength(WorkspaceLayout.TitleHeight(mode));
            TabStripRow.Height = new GridLength(tabsShown ? (set.Condensed(LayoutRegion.Tabs) ? 32 : 36) : 0);
            TabStripBar.Visibility = tabsShown ? Visibility.Visible : Visibility.Collapsed;
            SshTabs.Height = set.Condensed(LayoutRegion.Tabs) ? 32 : 36;
            NewTerminalLabel.Visibility = set.Condensed(LayoutRegion.Tabs) ? Visibility.Collapsed : Visibility.Visible;
            TitleBrandText.Visibility = TitleSlash.Visibility = remotePage ? Visibility.Visible : Visibility.Collapsed;
            // Keep the top-level menus, sidebar toggle, and tabless switcher reachable in every mode.
            TitleLeft.Visibility = Visibility.Visible;
            ResidentTarget.Visibility = terminal && !tabsShown ? Visibility.Visible : Visibility.Collapsed;
            TitleLabel.Visibility = remotePage || (tabsShown && TerminalContentVisible)
                ? Visibility.Visible : Visibility.Collapsed;
            ToolsRow.Height = new GridLength(tools ? compact ? 34 : 38 : 0);
            QueueRow.Height = new GridLength(queue ? compact ? 32 : 34 : 0);
            FootRow.Height = new GridLength(foot ? 28 : 0);
            UpdateTitlePresentation();
            ClampTabStripWidth();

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
            SidebarBackdrop.Visibility = !ShowingFirstUse && overlay is { Region: LayoutRegion.Side, IsPeek: false }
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
            MenuFiles.Text = filesOpen ? "收起终端文件" : "终端文件";
            UpdateResidentTarget();
            UpdateResidentApprovals();
            UpdateNavHighlight();
            if (LeftGrip != null) SyncGrips();
            LayoutHostSidebar();
            SyncFiles();
            SizeFilePanel();
            SyncPaneHeaders();
            LayoutPaneSurfaces();
            LayoutTerminal();
        }
        finally { applyingLayout = false; }
    }

    private void ClampTabStripWidth()
    {
        if (TabStripBar.ActualWidth > 0)
        {
            double tabsAvailable = TabStripBar.ActualWidth - TabQuickActions.ActualWidth - 20;
            SshTabs.MaxWidth = Math.Max(88, tabsAvailable);
        }
        if (TopChromeGrid.ActualWidth <= 0) return;
        double topWidth = TopChromeGrid.ActualWidth;
        double remaining = topWidth - TitleActions.ActualWidth - TitleActions.Margin.Right -
            TitleLeft.ActualWidth - TitleLeft.Margin.Left - TitleLeft.Margin.Right;
        TopPaletteKeycap.Visibility = topWidth < 960 || remaining < 240 ? Visibility.Collapsed : Visibility.Visible;
        TopPaletteHint.Visibility = topWidth < 780 || remaining < 150 ? Visibility.Collapsed : Visibility.Visible;
        ResidentTarget.MaxWidth = Math.Clamp(Math.Max(80, topWidth - 520), 64, 220);
    }

    private void UpdateTitlePresentation()
    {
        bool fullscreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;
        TitleActions.Margin = new Thickness(0, 0, fullscreen ? 8 : 144, 0);
    }

    private void UpdateResidentTarget()
    {
        if (currentPane is not { } pane)
        {
            TitleLabel.Text = ResidentTargetLabel.Text = offlineDemoOpen ? "离线终端演示" : "工作区";
            ToolTipService.SetToolTip(TitleLabel, TitleLabel.Text);
            ToolTipService.SetToolTip(ResidentTarget, $"选择终端 · 当前为{TitleLabel.Text}");
            AutomationProperties.SetName(ResidentTarget, $"选择终端，当前为{TitleLabel.Text}");
            return;
        }

        string target = pane.Group.Layout is PaneBranch ? pane.Label : pane.ScopedTargetLabel;
        string detail = $"{target} · {pane.Host.Address} · {TabStatus(pane)}";
        string status = pane.Session.State switch
        {
            PtyState.Connecting => " · 连接中",
            PtyState.Closing or PtyState.Draining => " · 关闭中",
            PtyState.Closed => " · 已关闭",
            _ => ""
        };
        ResidentTargetLabel.Text = target + status;
        ToolTipService.SetToolTip(ResidentTarget, detail);
        AutomationProperties.SetName(ResidentTarget, $"选择终端，当前为 {detail}");
        TitleLabel.Text = ModePreferences.Shows(LayoutRegion.Foot) ? pane.TargetLabel : target;
        ToolTipService.SetToolTip(TitleLabel, detail);
    }

    private void PopulateResidentTargets(object sender, object e)
    {
        ResidentTargetMenu.Items.Clear();
        foreach (var group in tabs)
        {
            string customName = tabNames.TryGetValue(group, out var name) && name.Length > 0 ? name + " / " : "";
            foreach (var pane in group.Layout.Panes)
            {
                string target = group.Layout is PaneBranch ? pane.Label : pane.ScopedTargetLabel;
                var item = new MenuFlyoutItem { Text = $"{(pane == currentPane ? "当前 · " : "")}{customName}{target}" };
                AutomationProperties.SetAutomationId(item, $"ResidentPane{pane.ViewId}");
                AutomationProperties.SetHelpText(item, $"{pane.Host.Address} · {TabStatus(pane)}");
                item.Click += (_, _) =>
                {
                    if (Panes.Contains(pane)) SelectTerminalTab(pane);
                };
                ResidentTargetMenu.Items.Add(item);
            }
        }
        if (tabs.Count != 0) ResidentTargetMenu.Items.Add(new MenuFlyoutSeparator());
        var newTerminal = new MenuFlyoutItem { Text = "新建终端…" };
        AutomationProperties.SetAutomationId(newTerminal, "ResidentNewTerminal");
        newTerminal.Click += NewTerminalFromLayoutMenu;
        ResidentTargetMenu.Items.Add(newTerminal);
    }

    private void NewTerminalFromLayoutMenu(object sender, RoutedEventArgs e)
    {
        if (remotePage) Page(TerminalPage);
        NewTerminalTab();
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

    private void RegisterRegion(LayoutRegion region, FrameworkElement host) => layoutHosts[region] = host;

    private void SelectMode(LayoutMode next)
    {
        if (next == mode) return;
        var previousFocus = LayoutFocusedControl();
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
        RestoreHiddenLayoutFocus(previousFocus);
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
        var previousFocus = LayoutFocusedControl();
        if (overlay.Region == region) ClearWorkspaceOverlay();
        var set = ModePreferences;
        set[region] = !visible ? RegionState.Off :
            LayoutModePreferences.Default(mode, region) == RegionState.Compact ? RegionState.Compact : RegionState.On;
        if (visible && (region == LayoutRegion.Side && SidebarOverlays ||
                        region == LayoutRegion.Review && ReviewOverlays))
        {
            SetWorkspaceSidebar(region, true);
        }
        else ApplyLayout();
        SaveLayout();
        RestoreHiddenLayoutFocus(previousFocus);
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
                string state = (set.Shows(region) ? "展开" : "收起") + LayoutRegionInfo.Title(region);
                if (LayoutRegionInfo.Parent(region) is { } parent && !set.Shows(parent))
                    state += $"，展开{LayoutRegionInfo.Title(parent)}后生效";
                AutomationProperties.SetHelpText(toggle, state);
                ToolTipService.SetToolTip(toggle, state);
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
        if (applyingLayout || sender is not ToggleButton { Tag: LayoutRegion region } toggle) return;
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
        layoutReturnFocus = LayoutFocusedControl();
        LayoutFlyout.ShowAt(LayoutButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight });
    }

    private void LayoutFlyoutOpening(object sender, object e)
    {
        layoutReturnFocus ??= LayoutFocusedControl();
        LayoutRegionScroll.MaxHeight = Math.Clamp(Root.ActualHeight - 260, 84, 330);
        SyncLayoutSwitches();
    }

    private void CloseLayoutFlyout(object sender, RoutedEventArgs e) => LayoutFlyout.Hide();

    private void LayoutFlyoutClosed(object sender, object e)
    {
        var previous = layoutReturnFocus;
        layoutReturnFocus = null;
        if (previous == null || previous == LayoutButton) return;
        // Let WinUI finish returning from the Flyout before restoring a keyboard opener.
        DispatcherQueue.TryEnqueue(() =>
        {
            if (closed) return;
            var current = LayoutFocusedControl();
            if (current != null && current != LayoutButton && InWorkspace(current)) return;
            if (InWorkspace(previous) && previous.Focus(FocusState.Programmatic)) return;
            FocusLayoutFallback();
        });
    }

    private Control? LayoutFocusedControl() => Root.XamlRoot == null
        ? null : FocusManager.GetFocusedElement(Root.XamlRoot) as Control;

    private bool InWorkspace(DependencyObject? element)
    {
        for (; element != null; element = VisualTreeHelper.GetParent(element))
        {
            if (element is UIElement { Visibility: Visibility.Collapsed }) return false;
            if (element == Root) return true;
        }
        return false;
    }

    private void RestoreHiddenLayoutFocus(Control? previous)
    {
        if (previous == null || InWorkspace(previous) || LayoutFlyout.IsOpen) return;
        FocusLayoutFallback();
    }

    private void FocusLayoutFallback()
    {
        if (!remotePage && AcceptInput && terminal != null) FocusTerminal();
        else LayoutButton.Focus(FocusState.Programmatic);
    }

    /// <summary>Ctrl+Shift+L and mode shortcuts defer to text composition and modal dialogs.</summary>
    private bool LayoutKey(VirtualKey key, bool ctrl, bool shift, bool alt)
    {
        if (!ctrl || !shift || alt || LayoutInputBlocked) return false;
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

    private bool LayoutInputBlocked => composing || hostSearchComposing || closeDialog ||
        editDialogOpen || gateDialog != null;

    /// <summary>Temporary edge preview: shows a region over the grid and never writes a preference.</summary>
    private void StartPeek(LayoutRegion region)
    {
        if (!ModePreferences.EdgePeek || LayoutInputBlocked || paletteOpen ||
            overlay.Region != null || !CanPeekRegion(region)) return;
        overlay = WorkspaceOverlay.Peek(region);
        ApplyLayout();
    }

    private void EndPeek()
    {
        if (overlay.IsPeek) DismissWorkspaceOverlay(restoreFocus: false);
    }

    /// <summary>Wires the independently collapsible regions once the window is constructed.</summary>
    private void BindLayoutRegions()
    {
        RegisterRegion(LayoutRegion.Nav, NavRail);
        RegisterRegion(LayoutRegion.Foot, FootBar);
        RegisterRegion(LayoutRegion.Side, HostSidebar);
        RegisterRegion(LayoutRegion.Hosts, HostToolbar);
        RegisterRegion(LayoutRegion.Tabs, SshTabs);
        RegisterRegion(LayoutRegion.Tools, TerminalTools);
        RegisterRegion(LayoutRegion.Queue, QueueStrip);
        RegisterRegion(LayoutRegion.Gate, GateBar);
        RegisterRegion(LayoutRegion.Activity, ActivityToolbar);
        RegisterRegion(LayoutRegion.Audit, AuditFilterRow);
        RegisterRegion(LayoutRegion.Creds, CredentialTools);

        AddLayoutGroup("工作台", LayoutRegion.Nav, LayoutRegion.Foot);
        AddLayoutGroup("主机", LayoutRegion.Side, LayoutRegion.Hosts);
        AddLayoutGroup("终端", LayoutRegion.Tabs, LayoutRegion.Tools, LayoutRegion.Headers);
        AddLayoutGroup("文件", LayoutRegion.Files, LayoutRegion.FileBar, LayoutRegion.Local, LayoutRegion.Remote, LayoutRegion.Queue);
        AddLayoutGroup("审批与活动", LayoutRegion.Review, LayoutRegion.Gate, LayoutRegion.Activity, LayoutRegion.Audit, LayoutRegion.Creds);
        TitleActions.SizeChanged += (_, _) => ClampTabStripWidth();
        TitleLeft.SizeChanged += (_, _) => ClampTabStripWidth();
        TabStripBar.SizeChanged += (_, _) => ClampTabStripWidth();
        TabQuickActions.SizeChanged += (_, _) => ClampTabStripWidth();
        BindGrip(LeftGrip, LayoutRegion.Side);
        BindGrip(RightGrip, LayoutRegion.Review);
        BindGrip(BottomGrip, LayoutRegion.Files);
        BindEdgePreview();
        SyncGrips();
    }

    private void AddLayoutGroup(string title, params LayoutRegion[] regions)
    {
        LayoutRegionList.Children.Add(new TextBlock
        {
            Text = title, FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = UiTheme.Text2Brush
        });
        var grid = new Grid { ColumnSpacing = 6, RowSpacing = 4 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int i = 0; i < regions.Length; i++)
        {
            var region = regions[i];
            var toggle = new ToggleButton
            {
                Content = LayoutRegionInfo.Title(region), Tag = region,
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left, MinHeight = 28, Padding = new Thickness(8, 3, 8, 3)
            };
            AutomationProperties.SetAutomationId(toggle, "Region" + region);
            toggle.Click += LayoutRegionClick;
            if (i % 2 == 0) grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            Grid.SetRow(toggle, i / 2);
            Grid.SetColumn(toggle, i % 2);
            layoutSwitches.Add(region, toggle);
            grid.Children.Add(toggle);
        }
        LayoutRegionList.Children.Add(grid);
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
            if (!ModePreferences.EdgePeek || LayoutInputBlocked || edgeDrag)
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
        ModePreferences.Shows(LayoutRegion.Nav) ? WorkspaceLayout.NavigationWidth : 0,
        !SidebarOverlays && ModePreferences.Shows(LayoutRegion.Side) ? ModePreferences.SidebarWidth : 0);

    private bool CanPeekRegion(LayoutRegion region) => overlay.Region != region && (region switch
    {
        LayoutRegion.Side => SidebarOverlays || !ModePreferences.Shows(region),
        LayoutRegion.Review => ReviewOverlays || !ModePreferences.Shows(region),
        LayoutRegion.Files => !remotePage && currentPane is { IsLocal: true } && !ModePreferences.Shows(region),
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
        else if (!(region == LayoutRegion.Side ? HostsTab : ApprovalsTab).Focus(FocusState.Programmatic))
            LayoutButton.Focus(FocusState.Programmatic);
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
        BottomGrip.Visibility = CanPeekRegion(LayoutRegion.Files) || overlay is { Region: LayoutRegion.Files, IsPeek: true }
            ? Visibility.Visible : Visibility.Collapsed;

        bool peekingAllowed = set.EdgePeek;
        ToolTipService.SetToolTip(LeftGrip, peekingAllowed ? "临时查看主机面板，点击固定" : "点击固定主机面板");
        ToolTipService.SetToolTip(RightGrip, peekingAllowed ? "临时查看审批侧栏，点击固定" : "点击固定审批侧栏");
    }
}
