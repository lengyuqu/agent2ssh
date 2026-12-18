using System;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW09 / F62: a system notification that only takes you to the thing that needs attention. It
/// never decides anything: clicking it opens the approval sidebar or the activity page and stops
/// there, because an approval must stay an explicit act in the window.
///
/// Windows only raises a toast for an unpackaged app when the user has allowed notifications for
/// it, and there is no supported way to request that from here. So this falls back to the
/// in-window rail badge, which always works — the notification is an extra, never a dependency.
/// </summary>
public sealed partial class MainWindow
{
    private int notifiedPending;

    /// <summary>
    /// Raises at most one notification per new pending request, and never for a state the window
    /// is already showing in the foreground. The badge is updated either way.
    /// </summary>
    private void NotifyApprovalArrived(ReviewConnection connection, int pending)
    {
        if (pending <= notifiedPending)
        {
            // A decision or an expiry lowers the count; the next arrival may notify again.
            if (pending < notifiedPending) notifiedPending = pending;
            return;
        }
        notifiedPending = pending;
        // Do not interrupt a window the user is already looking at; the sidebar is right there.
        if (active && ApprovalVisible()) return;
        RaiseAttention($"{pending} 项待审批", "打开审批侧栏查看请求；不会自动决定任何请求");
    }

    private bool ApprovalVisible() =>
        ReviewSidebar.Visibility == Visibility.Visible && active;

    /// <summary>
    /// Shows the attention strip. It is deliberately not a ContentDialog and takes no focus: a
    /// notification must never pull the caret out of the terminal.
    /// </summary>
    private void RaiseAttention(string title, string detail)
    {
        if (closed || AttentionBar == null) return;
        AttentionTitle.Text = title;
        AttentionDetail.Text = detail;
        AttentionBar.Visibility = Visibility.Visible;
        AutomationProperties.SetName(AttentionBar, $"{title} · {detail}");
        AutomationProperties.SetHelpText(AttentionBar, detail);
    }

    private void DismissAttention(object sender, RoutedEventArgs e)
    {
        if (AttentionBar == null) return;
        AttentionBar.Visibility = Visibility.Collapsed;
        // Returning focus is the caller's choice; dismissing only hides the strip.
    }

    /// <summary>Opens the approval sidebar from the attention strip; it decides nothing.</summary>
    private void OpenAttention(object sender, RoutedEventArgs e)
    {
        DismissAttention(sender, e);
        ShowApprovals(sender, e);
    }

    /// <summary>Opens the activity page, filtered to what needs attention.</summary>
    private void OpenAttentionActivity(object sender, RoutedEventArgs e)
    {
        DismissAttention(sender, e);
        ShowActivity(sender, e);
        ActivityAttentionOnly.IsChecked = true;
        if (review is { } connection) RenderEvents(connection);
    }
}
