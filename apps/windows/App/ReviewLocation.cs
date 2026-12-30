using System;
using System.Linq;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private Guid? pendingApprovalLocation;

    private void OpenApprovalLocationSidebar()
    {
        SetWorkspaceSidebar(LayoutRegion.Review, true);
        if (ReviewOverlays) ReviewCloseButton.Focus(FocusState.Programmatic);
    }

    internal void LocateTypedApproval(object sender, RoutedEventArgs e)
    {
        if (Guid.TryParse(ApprovalLocateId.Text, out var id) && id != Guid.Empty) RequestApprovalLocation(id);
        else ApprovalLocateStatus.Text = "请输入有效的审批请求 ID。";
    }

    internal void ChangeApprovalHistory(object sender, RoutedEventArgs e)
    {
        if (review?.Snapshot is { } snapshot) RenderCards(snapshot.Approvals);
    }

    private void RequestApprovalLocation(Guid id)
    {
        OpenApprovalLocationSidebar();
        ApprovalLocateId.Text = id.ToString("D");
        pendingApprovalLocation = id;
        ApprovalLocateStatus.Text = "正在核对审批请求…";
        if (review is { SnapshotError: null, Snapshot: { } snapshot } existing &&
            snapshot.Approvals.Any(item => item.Id == id))
            ResolveApprovalLocation(existing);
        else if (review is { } connection)
            _ = ReadReview(connection);
        else
        {
            pendingApprovalLocation = null;
            ApprovalLocateStatus.Text = "尚未连接 daemon，无法定位审批。";
        }
    }

    private void ResolveApprovalLocation(ReviewConnection connection)
    {
        if (pendingApprovalLocation is not { } id || !IsCurrentReview(connection)) return;
        pendingApprovalLocation = null;
        var approval = connection.Snapshot?.Approvals.FirstOrDefault(item => item.Id == id);
        ApprovalFilter.Text = "";
        locatedApprovalId = approval?.Id;
        if (connection.Snapshot is { } snapshot) RenderCards(snapshot.Approvals);
        ApprovalLocateStatus.Text = approval == null
            ? $"当前快照没有请求 {id:D}。"
            : $"已定位 · {DecisionLabel(approval.Status)} · {id:D}";
        RefreshLocatedActivity(connection, id);
        if (approval != null) ScrollToApproval(connection, id);
    }

    private void ScrollToApproval(ReviewConnection connection, Guid id)
    {
        // PlaceCards may just have moved the card, and opening the sidebar changes the viewport.
        // A direct scroll after layout puts the header, command and decision buttons in view.
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (!IsCurrentReview(connection) || locatedApprovalId != id || !cards.TryGetValue(id, out var card)) return;
            ReviewSidebar.UpdateLayout();
            var top = card.View.TransformToVisual(ReviewCardsBody).TransformPoint(new Windows.Foundation.Point(0, 0)).Y;
            double offset = Math.Clamp(top - 8, 0, ReviewCardsScroll.ScrollableHeight);
            ReviewCardsScroll.ChangeView(null, offset, null, disableAnimation: true);
        });
    }

    private void RefreshLocatedActivity(ReviewConnection connection, Guid? id = null)
    {
        if ((id ?? locatedApprovalId) is not { } target) return;
        bool related = connection.Events.Any(line => line.Event?.ApprovalId == target);
        ApprovalRelated.IsEnabled = related;
        ApprovalRelated.Visibility = related ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetHelpText(ApprovalRelated, related ? "按请求 ID 查看相关事件" : "本次连接未收到关联事件");
    }

    internal void OpenApprovalEvents(object sender, RoutedEventArgs e)
    {
        if (review is { } connection && Guid.TryParse(ApprovalLocateId.Text, out var id))
            ShowApprovalEvents(connection, id);
    }

    private void ShowApprovalEvents(ReviewConnection connection, Guid id)
    {
        if (!IsCurrentReview(connection)) return;
        var matches = connection.Events.Where(line => line.Event?.ApprovalId == id).ToArray();
        ShowActivity(this, new RoutedEventArgs());
        ActivityFilter.Text = id.ToString("D");
        ActivitySourceFilter.SelectedIndex = ActivityTypeFilter.SelectedIndex = -1;
        ActivityAttentionOnly.IsChecked = false;
        RenderEvents(connection);
        if (matches.Length != 0)
        {
            ShowLocatedActivity(connection, matches[0]);
            return;
        }
        ActivitySelected.Children.Clear();
        ActivityLocateStatus.Text = $"活动缓冲中没有请求 {id:D} 的事件。";
    }

    internal void LocateTypedEvent(object sender, RoutedEventArgs e)
    {
        ActivitySelected.Children.Clear();
        if (!Guid.TryParse(ActivityLocateId.Text, out var id) || id == Guid.Empty)
        {
            ActivityLocateStatus.Text = "请输入有效的事件 ID。";
            return;
        }
        if (review is { } connection && connection.Events.FirstOrDefault(line => line.Event?.Id == id) is { } line)
            ShowLocatedActivity(connection, line);
        else ActivityLocateStatus.Text = $"活动缓冲中没有事件 {id:D}。";
    }

    private void ShowLocatedActivity(ReviewConnection connection, ActivityLine line)
    {
        if (!IsCurrentReview(connection) || line.Event is not { } evt) return;
        ActivityLocateId.Text = evt.Id.ToString("D");
        ActivityLocateStatus.Text = $"已定位事件 {evt.Id:D}";
        ActivitySelected.Children.Clear();
        ActivitySelected.Children.Add(Label(line.Text, strong: true));
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        if (evt.ApprovalId is { } approvalId)
        {
            var approval = new Button { Content = "查看审批" };
            AutomationProperties.SetAutomationId(approval, $"EventApproval-{evt.Id:D}");
            approval.Click += (_, _) =>
            {
                if (IsCurrentReview(connection)) RequestApprovalLocation(approvalId);
            };
            actions.Children.Add(approval);
        }
        if (evt.AuditId is { } auditId)
        {
            var audit = new Button { Content = "查看审计记录" };
            audit.Click += async (_, _) => await LocateAuditEvent(connection, evt, auditId);
            actions.Children.Add(audit);
        }
        else
            ActivitySelected.Children.Add(Label("该事件未提供关联的审计记录 ID。"));
        if (actions.Children.Count > 0) ActivitySelected.Children.Add(actions);
    }
}
