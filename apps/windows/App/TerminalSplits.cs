using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private abstract class PaneLayout
    {
        internal abstract IEnumerable<TerminalPane> Panes { get; }
        internal abstract Size Minimum { get; }
        internal abstract PaneLayout Replace(TerminalPane target, PaneLayout replacement);
        internal abstract PaneLayout? Remove(TerminalPane target);
    }

    private sealed class PaneLeaf(TerminalPane pane) : PaneLayout
    {
        internal TerminalPane Pane { get; } = pane;
        internal override IEnumerable<TerminalPane> Panes => new[] { Pane };
        internal override Size Minimum => new(132, 100);
        internal override PaneLayout Replace(TerminalPane target, PaneLayout replacement) => target == Pane ? replacement : this;
        internal override PaneLayout? Remove(TerminalPane target) => target == Pane ? null : this;
    }

    private sealed class PaneBranch(bool right, PaneLayout first, PaneLayout second) : PaneLayout
    {
        internal bool Right { get; } = right;
        internal PaneLayout First { get; private set; } = first;
        internal PaneLayout Second { get; private set; } = second;
        internal Grid? Divider;
        internal Rect DividerBounds;
        internal (double Length, double First, double Lower, double Upper) DividerPosition;
        internal double Fraction = .5;
        internal override IEnumerable<TerminalPane> Panes => First.Panes.Concat(Second.Panes);
        internal override Size Minimum
        {
            get
            {
                var first = First.Minimum;
                var second = Second.Minimum;
                return Right
                    ? new(first.Width + second.Width + DividerWidth, Math.Max(first.Height, second.Height))
                    : new(Math.Max(first.Width, second.Width), first.Height + second.Height + DividerWidth);
            }
        }

        internal override PaneLayout Replace(TerminalPane target, PaneLayout replacement)
        {
            First = First.Replace(target, replacement);
            Second = Second.Replace(target, replacement);
            return this;
        }

        internal override PaneLayout? Remove(TerminalPane target)
        {
            if (First.Remove(target) is not { } first) return Second;
            if (Second.Remove(target) is not { } second) return First;
            First = first;
            Second = second;
            return this;
        }
    }

    private const double DividerWidth = 7;
    private TerminalTabGroup? mountedGroup;
    private bool layoutDirty = true;
    private readonly List<Grid> shownDividers = [];
    private (PaneBranch Branch, uint Pointer, double Origin, double First)? dividerDrag;
    private readonly SolidColorBrush paneActive = new(ColorHelper.FromArgb(255, 23, 40, 54));
    private readonly SolidColorBrush paneIdle = new(ColorHelper.FromArgb(255, 17, 24, 38));
    private readonly SolidColorBrush paneOutline = new(ColorHelper.FromArgb(255, 87, 171, 221));

    private void SplitCurrentHost(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } pane) return;
        bool right = Equals((sender as FrameworkElement)?.Tag, "right");
        if (!pane.IsLocal) _ = OpenAnotherRegisteredPane(pane, split: true, right: right);
        else if (pane.IsShell) OpenLocalShell(true, pane, right, pane.Session.Alias);
        else SplitPane(inventory?.Hosts.FirstOrDefault(host => host.Name == pane.Host?.Name), right);
    }

    internal void SplitSelectedHost(object sender, RoutedEventArgs e)
    {
        if (localShellSelected && currentPane is { IsLocal: true } pane)
            OpenLocalShell(true, pane, Equals((sender as FrameworkElement)?.Tag, "right"));
        else if (HostList.SelectedItem is Item item)
            SplitPane(item.Host, Equals((sender as FrameworkElement)?.Tag, "right"));
    }

    private void SplitPane(HostEntry? host, bool right)
    {
        if (currentPane is not { IsLocal: true } pane || host == null || !CanOpenNewTerminal()) return;
        CreatePane(host, pane, right);
    }

    private void CyclePanes(int direction)
    {
        if (currentPane is not { } pane) return;
        var order = pane.Group.Layout.Panes.ToArray();
        int index = Array.IndexOf(order, pane);
        if (order.Length > 1) ActivatePane(order[(index + direction + order.Length) % order.Length]);
    }

    private void ActivatePane(TerminalPane? pane)
    {
        if (closeDialog || exiting || remotePage || pane?.Group != currentPane?.Group) return;
        SetCurrentPane(pane);
        FocusTerminal();
    }

    private void InvalidatePaneLayout(TerminalTabGroup group)
    {
        if (mountedGroup == group) layoutDirty = true;
    }

    private void RenderPaneLayout()
    {
        var group = currentPane?.Group;
        if (!layoutDirty && mountedGroup == group) return;
        mountedGroup = group;
        layoutDirty = false;
        demoSurface.Visibility = group == null && offlineDemoOpen ? Visibility.Visible : Visibility.Collapsed;
        foreach (var pane in Panes)
        {
            var view = pane.View;
            bool visible = pane.Group == group;
            view.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
            if (!visible) continue;
            bool split = pane.Group.Layout is PaneBranch;
            view.Surface.Margin = split ? new Thickness(8, 4, 15, 4) : TerminalSurface.SingleMargin;
        }
        SyncPaneHeaders();
        foreach (var divider in shownDividers) TerminalLayoutHost.Children.Remove(divider);
        shownDividers.Clear();
        dividerDrag = null;
        LayoutPaneSurfaces();
        RefreshVisiblePanes();
    }

    private void SyncPaneHeaders()
    {
        bool headers = !remotePage && ModePreferences.Shows(LayoutRegion.Headers);
        bool split = mountedGroup?.Layout is PaneBranch;
        SinglePaneHeader.Visibility = headers && mountedGroup != null && !split
            ? Visibility.Visible : Visibility.Collapsed;
        if (mountedGroup == null) return;
        foreach (var pane in mountedGroup.Layout.Panes)
        {
            pane.View.Header.Visibility = split && headers ? Visibility.Visible : Visibility.Collapsed;
            PaintPaneHeader(pane);
        }
    }

    private void LayoutPaneSurfaces()
    {
        if (remotePage || TerminalLayoutHost.ActualWidth < 1 || TerminalLayoutHost.ActualHeight < 1) return;
        var bounds = new Rect(0, 0, TerminalLayoutHost.ActualWidth, TerminalLayoutHost.ActualHeight);
        if (mountedGroup == null) PlaceElement(demoSurface, bounds);
        else PlaceLayout(mountedGroup.Layout, bounds);
    }

    private static void PlaceElement(FrameworkElement element, Rect bounds)
    {
        Canvas.SetLeft(element, bounds.X);
        Canvas.SetTop(element, bounds.Y);
        element.Width = bounds.Width;
        element.Height = bounds.Height;
    }

    private void PlaceLayout(PaneLayout layout, Rect bounds)
    {
        if (layout is PaneLeaf leaf)
        {
            PlaceElement(leaf.Pane.View, bounds);
            return;
        }

        var branch = (PaneBranch)layout;
        double extent = branch.Right ? bounds.Width : bounds.Height;
        double gap = Math.Min(DividerWidth, extent);
        double available = Math.Max(0, extent - gap);
        double firstMin = branch.Right ? branch.First.Minimum.Width : branch.First.Minimum.Height;
        double secondMin = branch.Right ? branch.Second.Minimum.Width : branch.Second.Minimum.Height;
        double scale = Math.Min(1, available / (firstMin + secondMin));
        double minimum = firstMin * scale;
        double maximum = Math.Max(minimum, available - secondMin * scale);
        double firstLength = Math.Clamp(Math.Round(available * branch.Fraction), minimum, maximum);
        double secondLength = Math.Max(0, available - firstLength);
        var divider = branch.Divider ??= CreateDivider(branch);
        if (!shownDividers.Contains(divider))
        {
            shownDividers.Add(divider);
            TerminalLayoutHost.Children.Add(divider);
        }
        branch.DividerPosition = (available, firstLength, minimum, maximum);
        if (branch.Right)
        {
            PlaceLayout(branch.First, new Rect(bounds.X, bounds.Y, firstLength, bounds.Height));
            branch.DividerBounds = new Rect(bounds.X + firstLength, bounds.Y, gap, bounds.Height);
            PlaceLayout(branch.Second, new Rect(bounds.X + firstLength + gap, bounds.Y, secondLength, bounds.Height));
        }
        else
        {
            PlaceLayout(branch.First, new Rect(bounds.X, bounds.Y, bounds.Width, firstLength));
            branch.DividerBounds = new Rect(bounds.X, bounds.Y + firstLength, bounds.Width, gap);
            PlaceLayout(branch.Second, new Rect(bounds.X, bounds.Y + firstLength + gap, bounds.Width, secondLength));
        }
        PlaceElement(divider, branch.DividerBounds);
    }

    private Grid CreateDivider(PaneBranch branch)
    {
        var divider = new Grid { Background = paneIdle };
        AutomationProperties.SetName(divider, branch.Right ? "左右窗格分隔线" : "上下窗格分隔线");
        ToolTipService.SetToolTip(divider, "拖动调整窗格大小");
        Canvas.SetZIndex(divider, 1);
        return divider;
    }

    private static PaneBranch? DividerAt(PaneLayout? layout, Point point)
    {
        if (layout is not PaneBranch branch) return null;
        if (branch.DividerBounds.Contains(point)) return branch;
        return DividerAt(branch.First, point) ?? DividerAt(branch.Second, point);
    }

    private void BindDividerDrag()
    {
        TerminalLayoutHost.AddHandler(UIElement.PointerPressedEvent, new PointerEventHandler((_, e) =>
        {
            var point = e.GetCurrentPoint(TerminalLayoutHost);
            if (dividerDrag != null || !point.Properties.IsLeftButtonPressed ||
                DividerAt(mountedGroup?.Layout, point.Position) is not { } branch) return;
            double origin = branch.Right ? point.Position.X : point.Position.Y;
            dividerDrag = (branch, point.PointerId, origin, branch.DividerPosition.First);
            TerminalLayoutHost.CapturePointer(e.Pointer);
            e.Handled = true;
        }), true);
        TerminalLayoutHost.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler((_, e) =>
        {
            var point = e.GetCurrentPoint(TerminalLayoutHost);
            if (dividerDrag is not { } drag || drag.Pointer != point.PointerId) return;
            var (length, _, lower, upper) = drag.Branch.DividerPosition;
            if (length <= 0) return;
            double delta = (drag.Branch.Right ? point.Position.X : point.Position.Y) - drag.Origin;
            drag.Branch.Fraction = Math.Clamp(drag.First + delta, lower, upper) / length;
            LayoutPaneSurfaces();
            e.Handled = true;
        }), true);
        TerminalLayoutHost.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler((_, e) =>
        {
            if (dividerDrag == null) return;
            dividerDrag = null;
            TerminalLayoutHost.ReleasePointerCapture(e.Pointer);
            e.Handled = true;
        }), true);
        TerminalLayoutHost.PointerCaptureLost += (_, _) => dividerDrag = null;
        TerminalLayoutHost.PointerCanceled += (_, _) => dividerDrag = null;
    }

    private void PaintPaneHeader(TerminalPane? pane)
    {
        if (pane == null) return;
        var view = pane.View;
        bool selected = pane == currentPane;
        view.Header.Background = selected ? paneActive : paneIdle;
        view.ActiveOutline.BorderBrush = paneOutline;
        view.ActiveOutline.Visibility = selected && pane.Group.Layout is PaneBranch && view.Header.Visibility == Visibility.Collapsed
            ? Visibility.Visible : Visibility.Collapsed;
        string prefix = selected ? "●  " : "";
        string title = prefix + pane.Label;
        if (pane.Session.State == PtyState.Closed) title += "（已关闭）";
        if (!Equals(view.SelectLabel.Text, title)) view.SelectLabel.Text = title;
        AutomationProperties.SetName(view.Select, title);
        string context = pane.IsShell
            ? pane.Session.Writable && pane.Warning == null ? "进程运行中" : TabStatus(pane)
            : $"{pane.Address} · {TabStatus(pane)}";
        ToolTipService.SetToolTip(view.Select, $"{pane.Label} · {context}");
        view.History.IsHitTestVisible = selected;
        if (selected && SinglePaneHeader.Visibility == Visibility.Visible)
        {
            PaneHeaderTarget.Text = $"{pane.Label}   ·   {context}";
            ToolTipService.SetToolTip(SinglePaneHeader, PaneHeaderTarget.Text);
        }
    }

    private void RefreshVisiblePanes()
    {
        if (remotePage || mountedGroup == null) return;
        foreach (var pane in mountedGroup.Layout.Panes)
            if (pane != currentPane) LayoutPassivePane(pane, force: true);
    }
}
