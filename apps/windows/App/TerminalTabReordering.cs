using System;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private TabViewItem CreateTerminalTab()
    {
        // Use the stock WinUI item so it receives the built-in header and close button
        // template. Intercept the bubbling press inside that template, before TabViewItem
        // selects a background pane and marks its output read.
        var item = new TabViewItem();
        item.Loaded += (_, _) =>
        {
            if (VisualTreeHelper.GetChildrenCount(item) == 0 ||
                VisualTreeHelper.GetChild(item, 0) is not UIElement content) return;
            content.PointerPressed -= Press;
            content.PointerPressed += Press;
        };
        return item;

        void Press(object sender, PointerRoutedEventArgs e)
        {
            if (item.Tag is TerminalTabGroup group && PressTerminalTab(group, e)) e.Handled = true;
        }
    }

    private sealed record TerminalTabIntent(TerminalTabGroup Source, TerminalTabMove<TerminalTabGroup> Move, long Version);

    private sealed class TerminalTabDrag(TerminalTabIntent intent, Pointer pointer, Point origin)
    {
        internal TerminalTabIntent Intent { get; } = intent;
        internal Pointer Pointer { get; } = pointer;
        internal Point Origin { get; } = origin;
        internal bool Started;
    }

    private TerminalTabDrag? terminalTabDrag;
    private TerminalTabGroup? terminalTabDropTarget;
    private long terminalTabMoveVersion;
    private long terminalTabActivationVersion;
    private bool terminalTabWindowInactive;

    [StructLayout(LayoutKind.Sequential)]
    private struct TabScreenPoint { internal int X, Y; }

    [DllImport("user32.dll")]
    private static extern bool GetCursorPos(out TabScreenPoint point);

    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(TabScreenPoint point);

    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr window, uint flags);

    private bool CanReorderTerminalTabs => !closed && !exiting && !closeDialog && !remotePage;

    private TerminalTabWorkspace? LiveTabWorkspace(TerminalTabGroup group) =>
        CanReorderTerminalTabs && group.Source == client && (group.Target == null || group.Target.IsBound)
            ? group.Workspace : null;

    private TerminalTabIntent CaptureTerminalTabMove(TerminalTabGroup source) =>
        new(source, new(tabs, source, LiveTabWorkspace), ++terminalTabMoveVersion);

    private bool CanMoveTerminalTab(TerminalTabIntent intent, TerminalTabGroup target) =>
        intent.Version == terminalTabMoveVersion && intent.Move.CanMove(tabs, target, LiveTabWorkspace);

    private void AddTerminalTabMenu(TerminalTabGroup group)
    {
        var menu = new MenuFlyout();
        var rename = new MenuFlyoutItem { Text = "重命名标签…", DataContext = group };
        AutomationProperties.SetAutomationId(rename, "TabContextRename");
        rename.Click += RenameTabFromMenu;
        menu.Items.Add(rename);
        var reopen = new MenuFlyoutItem { Text = "新开同一环境进程" };
        AutomationProperties.SetAutomationId(reopen, "ReopenLocalEnvironment");
        TerminalPane? originalShell = null;
        menu.Opening += (_, _) =>
        {
            originalShell = group.Active;
            reopen.Visibility = originalShell.IsShell ? Visibility.Visible : Visibility.Collapsed;
            reopen.IsEnabled = originalShell.Source == client && CanOpenNewTerminal();
            reopen.Text = $"新开 {originalShell.Session.Alias} 进程";
        };
        reopen.Click += (_, _) => { if (originalShell == group.Active) ReopenLocalShell(originalShell); };
        menu.Items.Add(reopen);
        var replay = new MenuFlyoutItem { Text = "回放当前窗格录屏…" };
        AutomationProperties.SetAutomationId(replay, "ReplayTerminalRecording");
        TerminalPane? recorded = null;
        menu.Opening += (_, _) =>
        {
            recorded = group.Active;
            replay.IsEnabled = recorded.IsLocal && recorded.Source == client && recorded.Session.RecordingId != null;
        };
        replay.Click += (_, _) => { if (recorded == group.Active) ReplayPane(recorded); };
        menu.Items.Add(replay);
        menu.Items.Add(new MenuFlyoutSeparator());
        TerminalTabIntent? intent = null;
        menu.Opening += (_, _) => intent = CaptureTerminalTabMove(group);
        AddMove(-1, "向左移动标签页", "TabContextMoveLeft", "\uE72B");
        AddMove(1, "向右移动标签页", "TabContextMoveRight", "\uE72A");
        AutomationProperties.SetHelpText(group.Item, "拖放调整标签顺序，或使用右键菜单向左或向右移动。");
        group.Item.ContextFlyout = menu;

        void AddMove(int direction, string text, string id, string glyph)
        {
            var item = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph } };
            AutomationProperties.SetAutomationId(item, id);
            menu.Opening += (_, _) => item.IsEnabled = intent is { } captured &&
                captured.Move.Adjacent(direction) is { } target && CanMoveTerminalTab(captured, target);
            item.Click += async (_, _) =>
            {
                if (intent is { } captured && captured.Move.Adjacent(direction) is { } target)
                    await VerifyAndMoveTerminalTab(captured, target);
            };
            menu.Items.Add(item);
        }
    }

    private void BindTerminalTabReordering()
    {
        Root.AddHandler(UIElement.PointerMovedEvent, new PointerEventHandler(MoveTerminalTabPointer), true);
        Root.AddHandler(UIElement.PointerReleasedEvent, new PointerEventHandler(ReleaseTerminalTabPointer), true);
        Root.PointerCanceled += (_, e) => CancelIfCaptured(e);
        Root.PointerCaptureLost += (_, e) =>
        {
            if (ReferenceEquals(e.OriginalSource, Root)) CancelIfCaptured(e);
        };
        TerminalPage.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => InvalidateTerminalTabMoves());
        Activated += (_, e) =>
        {
            // WinUI can briefly deactivate the owner between MenuFlyout.Opening
            // and Click. Retain the frozen menu targets, but always cancel a
            // pointer drag and invalidate any verification already in flight.
            terminalTabWindowInactive = e.WindowActivationState == WindowActivationState.Deactivated;
            if (terminalTabWindowInactive)
            {
                terminalTabActivationVersion++;
                CancelTerminalTabDrag();
            }
        };

        void CancelIfCaptured(PointerRoutedEventArgs e)
        {
            if (terminalTabDrag?.Pointer.PointerId == e.Pointer.PointerId)
                CancelTerminalTabDrag();
        }
    }

    private bool PressTerminalTab(TerminalTabGroup group, PointerRoutedEventArgs e)
    {
        if (!CanReorderTerminalTabs || e.Pointer.PointerDeviceType != PointerDeviceType.Mouse ||
            e.GetCurrentPoint(Root) is not { Properties.PointerUpdateKind: PointerUpdateKind.LeftButtonPressed } point)
            return false;
        for (var element = e.OriginalSource as DependencyObject; element != null && element != group.Item;
             element = VisualTreeHelper.GetParent(element))
            if (element is ButtonBase) return false;
        CancelTerminalTabDrag();
        if (!Root.CapturePointer(e.Pointer)) return false;
        terminalTabDrag = new(CaptureTerminalTabMove(group), e.Pointer, point.Position);
        return true;
    }

    private void MoveTerminalTabPointer(object sender, PointerRoutedEventArgs e)
    {
        if (terminalTabDrag is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(Root);
        if (!point.Properties.IsLeftButtonPressed || !CanReorderTerminalTabs)
        {
            CancelTerminalTabDrag();
            return;
        }
        if (!IsTerminalTabDrag(drag, point.Position)) return;
        drag.Started = true;
        var target = TerminalTabUnderPointer(e);
        ShowTerminalTabDropTarget(target != null && PointerOverTerminalTabWindow() && CanMoveTerminalTab(drag.Intent, target)
            ? target : null);
        e.Handled = true;
    }

    private async void ReleaseTerminalTabPointer(object sender, PointerRoutedEventArgs e)
    {
        if (terminalTabDrag is not { } drag || drag.Pointer.PointerId != e.Pointer.PointerId) return;
        var point = e.GetCurrentPoint(Root);
        if (point.Properties.IsLeftButtonPressed) return;
        var target = TerminalTabUnderPointer(e);
        CancelTerminalTabDrag();
        e.Handled = true;
        if (!CanReorderTerminalTabs || target == null || !PointerOverTerminalTabWindow()) return;
        if (IsTerminalTabDrag(drag, point.Position)) await VerifyAndMoveTerminalTab(drag.Intent, target);
        else if (ReferenceEquals(target, drag.Intent.Source))
        {
            SelectTerminalItem(target.Item);
            SetCurrentPane(target.Active);
            FocusTerminal();
        }
    }

    private static bool IsTerminalTabDrag(TerminalTabDrag drag, Point position) => drag.Started ||
        TerminalTabOrder.DragThreshold(position.X - drag.Origin.X, position.Y - drag.Origin.Y);

    private bool PointerOverTerminalTabWindow() => GetCursorPos(out var point) &&
        // Pointer capture delivers releases even through another window covering the tab strip.
        GetAncestor(WindowFromPoint(point), 2 /* GA_ROOT */) == WinRT.Interop.WindowNative.GetWindowHandle(this);

    private TerminalTabGroup? TerminalTabUnderPointer(PointerRoutedEventArgs e)
    {
        // Desktop WinUI needs the subtree of this window to perform a hit test.
        var hit = VisualTreeHelper.FindElementsInHostCoordinates(e.GetCurrentPoint(null).Position, SshTabs).FirstOrDefault();
        for (DependencyObject? element = hit; element != null; element = VisualTreeHelper.GetParent(element))
        {
            if (element is TabViewItem { Tag: TerminalTabGroup group } && tabs.Contains(group)) return group;
            if (ReferenceEquals(element, SshTabs)) break;
        }
        return null;
    }

    private void ShowTerminalTabDropTarget(TerminalTabGroup? target)
    {
        if (ReferenceEquals(terminalTabDropTarget, target)) return;
        if (terminalTabDropTarget != null) terminalTabDropTarget.Item.Opacity = 1;
        terminalTabDropTarget = target;
        if (target != null) target.Item.Opacity = .65;
    }

    private bool CancelTerminalTabDrag()
    {
        if (terminalTabDrag is not { } drag) return false;
        terminalTabDrag = null;
        ShowTerminalTabDropTarget(null);
        Root.ReleasePointerCapture(drag.Pointer);
        return true;
    }

    private void InvalidateTerminalTabMoves()
    {
        terminalTabMoveVersion++;
        CancelTerminalTabDrag();
    }

    private async Task VerifyAndMoveTerminalTab(TerminalTabIntent intent, TerminalTabGroup target)
    {
        long activation = terminalTabActivationVersion;
        bool Current() => !terminalTabWindowInactive && activation == terminalTabActivationVersion &&
            CanMoveTerminalTab(intent, target);
        if (!Current()) return;
        var source = intent.Source;
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        try
        {
            if (source.Target is { } registered)
                await source.Source.ReadRegisteredTerminalWorkspace(registered.Binding, deadline.Token);
            else
                await source.Source.VerifyTerminalWorkspace(deadline.Token);
        }
        catch (Exception error)
        {
            if (Current()) WarnTab(source.Active, RegisteredTerminalError(error));
            return;
        }
        if (!Current()) return;
        InvalidateTerminalTabMoves();
        MoveTerminalTab(source, target);
    }

    private void MoveTerminalTab(TerminalTabGroup source, TerminalTabGroup target)
    {
        if (TerminalTabOrder.Move(tabs, source, target) is not { } move) return;
        var selected = currentPane?.Group.Item ?? DemoTab;
        var focus = FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
        updatingTabs = true;
        try
        {
            int from = move.From + 1, to = move.To + 1;
            // Keep the selected item mounted so TabView does not select a fallback tab.
            if (ReferenceEquals(selected, source.Item))
            {
                int direction = Math.Sign(to - from);
                for (int index = from; index != to; index += direction)
                    MoveVisualTab(index + direction, index);
            }
            else MoveVisualTab(from, to);
            SshTabs.SelectedItem = selected;
        }
        finally { updatingTabs = false; }
        if (focus != null && focus.XamlRoot == Root.XamlRoot &&
            !ReferenceEquals(focus, FocusManager.GetFocusedElement(Root.XamlRoot)))
            focus.Focus(FocusState.Programmatic);

        void MoveVisualTab(int from, int to)
        {
            var item = SshTabs.TabItems[from];
            SshTabs.TabItems.RemoveAt(from);
            SshTabs.TabItems.Insert(to, item);
        }
    }
}
