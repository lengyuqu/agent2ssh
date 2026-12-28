using System;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private int activityNavigation;
    private (int Section, int Jobs, double Offset, ReviewConnection? Source)? activityScroll;

    private void ShowWorkbenchAudit(object sender, RoutedEventArgs e) => OpenActivityPage(AuditPaneIndex);

    private void ShowWorkbenchCredentials(object sender, RoutedEventArgs e) =>
        OpenManagementSection(CredentialPaneIndex);

    private void PageMenuOpening(object sender, object e)
    {
        bool connected = !remotePage && currentPane != null;
        MenuDisconnect.Visibility = connected ? Visibility.Visible : Visibility.Collapsed;
        MenuDisconnect.Text = $"{Disconnect.Content}…";
        MenuDisconnect.IsEnabled = connected && Disconnect.IsEnabled;
        MenuFiles.IsEnabled = !remotePage && FilesToggle.IsEnabled;
    }

    private void ZoomInFromMenu(object sender, RoutedEventArgs e) => Zoom(Larger, e);
    private void ZoomOutFromMenu(object sender, RoutedEventArgs e) => Zoom(Smaller, e);
    private void ZoomResetFromMenu(object sender, RoutedEventArgs e) => Zoom(SizeLabel, e);

    // The Pivot and its controls retain the actual filters and selection. Only
    // restore scrolling on a normal return, never on an explicit navigation.
    private void RememberActivityScroll()
    {
        var viewer = ActivityScroller();
        activityScroll = viewer == null ? null :
            (ReviewTabs.SelectedIndex, JobsSectionPicker.SelectedIndex, viewer.VerticalOffset, review);
    }

    private void RestoreActivityScroll(int version)
    {
        if (activityScroll is not { } saved || saved.Offset <= 0) return;
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (closed || version != activityNavigation || !ReferenceEquals(saved.Source, review) ||
                saved.Section != ReviewTabs.SelectedIndex || ActivityPage.Visibility != Visibility.Visible ||
                (saved.Section == JobsPaneIndex && saved.Jobs != JobsSectionPicker.SelectedIndex)) return;
            if (ActivityScroller() is { } scroll && scroll.VerticalOffset == 0)
                scroll.ChangeView(null, Math.Min(saved.Offset, scroll.ScrollableHeight), null, true);
        });
    }

    private ScrollViewer? ActivityScroller() => ReviewTabs.SelectedIndex switch
    {
        ActivityPaneIndex => overviewSelected ? FindScroller(OverviewHost) : ActivityEventsScroll,
        AuditPaneIndex => ActivityPageViewHost.AuditResultsScroll,
        JobsPaneIndex => JobsSectionPicker.SelectedIndex switch
        {
            1 => FindScroller(TransferTaskList),
            2 => FindScroller(PlaybookRunsList),
            _ => FindScroller(SharedTaskList)
        },
        _ => null
    };

    private static ScrollViewer? FindScroller(DependencyObject root)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); i++)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is ScrollViewer scroll) return scroll;
            if (FindScroller(child) is { } inner) return inner;
        }
        return null;
    }
}
