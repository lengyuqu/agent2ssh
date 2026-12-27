using System;
using System.Linq;
using System.Threading;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

internal sealed record RegisteredNotificationContext(DaemonClient Source, RegisteredActivityBinding Binding,
    CancellationToken SelectionToken);

internal sealed partial class RegisteredActivityWindow
{
    private (Guid Selection, MonitorIssue? Issue)? endedNotificationSelection;

    private void ObserveRegisteredNotification(Selection current, RegisteredActivityBinding binding, RegisteredActivityEvent value)
    {
        if (!Owns(current) || current.Stop.IsCancellationRequested || snapshot is not { } displayed ||
            !binding.Target.SameTarget(displayed.Binding.Target) || displayed.Binding.EventIssue != null) return;
        var scope = RegisteredNotificationSource.From(binding.Target);
        if (RegisteredNotification.From(scope, current.Identity, value) is not { } route) return;
        owner.RecordRegisteredNotification(route with
        {
            HostRoute = value.Host is { Length: > 0 } host ? displayed.Connections.Find(host)?.Route : null
        });
    }

    internal RegisteredNotificationContext NotificationContext(RegisteredNotification route, bool reconcile = false)
    {
        if (!closed && selection == null && endedNotificationSelection is { } ended && ended.Selection == route.Selection)
        {
            if (ended.Issue is MonitorIssue.Refused or MonitorIssue.Unsupported)
                throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
            if (ended.Issue is MonitorIssue.Offline or MonitorIssue.InvalidResponse)
                throw new RegisteredNotificationException(RegisteredNotificationProblem.Unavailable);
        }
        if (selection is not { } current || !Owns(current) || snapshot is not { } displayed ||
            current.Stop.IsCancellationRequested)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedService);
        var scope = RegisteredNotificationSource.From(displayed.Binding.Target);
        route.RequireCurrent(scope, reconcile ? route.Selection : current.Identity);
        var stream = current.Events.Read(-1);
        if (displayed.Binding.EventIssue != null || stream.Issue is MonitorIssue.Refused or MonitorIssue.Unsupported)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        if (stream.Issue == MonitorIssue.Changed)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedService);
        if (stream.State != RegisteredActivityStreamState.Online)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Unavailable);
        return new(current.Source, displayed.Binding, current.Stop.Token);
    }

    internal void LocateNotificationActivity(RegisteredNotification route)
    {
        NotificationContext(route);
        if (selection!.Events.Find(route.Key.Id) is not { } row || row.Host != route.Host || row.Timestamp != route.Timestamp)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Gone);
        ShowView(ActivityView.Activity);
        PaintEvents();
        filter.Text = "";
        if (events.ItemsSource is not RegisteredActivityEvent[] rows || !rows.Contains(row))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Gone);
        events.SelectedItem = row;
        events.ScrollIntoView(row);
        events.Focus(FocusState.Programmatic);
        result.Text = "已定位通知对应的实时事件。";
        Activate();
    }
}
