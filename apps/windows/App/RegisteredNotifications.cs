using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly RegisteredNotificationHistory registeredNotices = new();
    private readonly Dictionary<Guid, string> registeredNoticeDelivery = [];
    private readonly Dictionary<RegisteredNotificationKey, (RegisteredNotification Route, Approval Request)> registeredDecisionChecks = [];
    private RegisteredNotificationsWindow? registeredNotifications;
    private string registeredNotificationStatus = "";
    private bool locatingRegisteredNotification;

    internal bool RegisteredNotificationsBusy => locatingRegisteredNotification || registeredNotifications?.Busy == true;
    internal bool RegisteredNotificationsUnknown => registeredDecisionChecks.Count != 0;

    internal void OpenRegisteredNotifications()
    {
        if (MayOpenServiceTools) NotificationsWorkspace().Activate();
    }

    private void OpenRegisteredNotificationsClick(object sender, RoutedEventArgs e) => OpenRegisteredNotifications();

    internal void CloseRegisteredNotificationsForExit() => registeredNotifications?.ForceClose();

    private RegisteredNotificationsWindow NotificationsWorkspace()
    {
        if (registeredNotifications is { } existing) return existing;
        var window = new RegisteredNotificationsWindow(this, RegisteredNotificationRows(), registeredNotificationStatus);
        window.Closed += (_, _) => { if (registeredNotifications == window) registeredNotifications = null; };
        return registeredNotifications = window;
    }

    internal void RecordRegisteredNotification(RegisteredNotification route)
    {
        if (closed || exiting || !registeredNotices.Add(route)) return;
        registeredNoticeDelivery[route.Activation] = PublishRegisteredSystemNotification(route);
        if (registeredNoticeDelivery.Count > RegisteredNotificationHistory.Capacity)
        {
            var evicted = registeredNoticeDelivery.Keys.Single(key => registeredNotices.Resolve(key) == null);
            registeredNoticeDelivery.Remove(evicted);
            registeredSystemRoutes.Remove(evicted);
        }
        registeredNotifications?.SetRows(RegisteredNotificationRows());
    }

    private RegisteredNotification[] RegisteredNotificationRows() => registeredNotices.Rows
        .Concat(registeredDecisionChecks.Values.Select(value => value.Route))
        .DistinctBy(route => route.Activation).ToArray();

    internal string RegisteredNotificationDelivery(Guid activation) => registeredNoticeDelivery.GetValueOrDefault(activation) ?? "";

    internal bool RegisteredDecisionUnknown(RegisteredNotification route) => registeredDecisionChecks.ContainsKey(route.Key);

    private async void ActivateRegisteredNotification(string activation)
    {
        if (closed || exiting) return;
        try
        {
            RegisteredNotificationSession.RequireUnlocked();
            if (!MayOpenServiceTools || RegisteredNotificationsBusy)
                throw new RegisteredNotificationException(RegisteredNotificationProblem.Busy);
            if (!Guid.TryParseExact(activation, "N", out var id) || registeredNotices.Resolve(id) is not { } route)
                throw new RegisteredNotificationException(RegisteredNotificationProblem.Gone);
            if (!IsCurrentRegisteredSystemNotification(id))
                throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
            var window = NotificationsWorkspace();
            window.Activate();
            await LocateRegisteredNotification(window, route, nativeActivation: true);
        }
        catch (Exception error)
        {
            var message = RegisteredNotificationException.Explain(error);
            registeredNotificationStatus = message;
            if (error is RegisteredNotificationException { Problem: RegisteredNotificationProblem.Locked } || !MayOpenServiceTools)
                registeredNotifications?.ReportNotificationRefusal(message);
            else
            {
                var window = NotificationsWorkspace();
                window.ReportNotificationRefusal(message);
                window.Activate();
            }
        }
    }

    private RegisteredNotificationContext CurrentNotification(RegisteredNotificationsWindow window, RegisteredNotification route,
        bool reconcile = false)
    {
        RegisteredNotificationSession.RequireUnlocked();
        if (!MayOpenServiceTools || registeredNotifications != window)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Busy);
        if (registeredActivity is not { } activity ||
            registeredNotices.Resolve(route.Activation) == null && (!reconcile || !RegisteredDecisionUnknown(route)))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedService);
        return activity.NotificationContext(route, reconcile);
    }

    internal async Task LocateRegisteredNotification(RegisteredNotificationsWindow window, RegisteredNotification route,
        bool nativeActivation = false)
    {
        if (RegisteredNotificationsBusy)
        {
            window.ReportNotificationRefusal(new RegisteredNotificationException(RegisteredNotificationProblem.Busy).Message);
            return;
        }
        window.BeginLocation(route);
        locatingRegisteredNotification = true;
        try
        {
            var context = CurrentNotification(window, route);
            if (RegisteredDecisionUnknown(route))
                throw new RegisteredNotificationException(RegisteredNotificationProblem.Busy);
            using var budget = NotificationDeadline(context);
            var ct = budget.Token;
            if (route.Key.Kind == RegisteredNotificationKind.Approval)
            {
                var rows = await context.Source.ReadRegisteredNotificationApprovals(context.Binding, route.Host, route.HostRoute, ct);
                CurrentNotification(window, route);
                if (nativeActivation && !IsCurrentRegisteredSystemNotification(route.Activation))
                    throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
                route.RequirePending(rows, DateTimeOffset.UtcNow);
                window.LocatedApproval(route, context.Binding.PeerSupports("approval.notification_instance"));
            }
            else
            {
                await context.Source.VerifyRegisteredNotificationAccess(context.Binding, route.Host, route.HostRoute, ct);
                CurrentNotification(window, route);
                if (nativeActivation && !IsCurrentRegisteredSystemNotification(route.Activation))
                    throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
                registeredActivity!.LocateNotificationActivity(route);
                window.EndLocation("已定位通知对应的实时事件。");
            }
        }
        catch (Exception error) { window.EndLocation(RegisteredNotificationException.Explain(error)); }
        finally { locatingRegisteredNotification = false; }
    }

    internal async Task<Approval> ReadRegisteredNotificationReview(RegisteredNotificationsWindow window, RegisteredNotification route)
    {
        var context = CurrentNotification(window, route);
        if (RegisteredDecisionUnknown(route)) throw new RegisteredNotificationException(RegisteredNotificationProblem.Busy);
        using var budget = NotificationDeadline(context);
        var rows = await context.Source.ReadRegisteredNotificationApprovals(context.Binding, route.Host, route.HostRoute, budget.Token);
        CurrentNotification(window, route);
        return route.RequirePending(rows, DateTimeOffset.UtcNow);
    }

    internal async Task<string> SubmitRegisteredNotificationDecision(RegisteredNotificationsWindow window,
        RegisteredNotification route, Approval reviewed, bool approve)
    {
        var context = CurrentNotification(window, route);
        if (RegisteredDecisionUnknown(route)) throw new RegisteredNotificationException(RegisteredNotificationProblem.Busy);
        using var budget = NotificationDeadline(context);
        var ct = budget.Token;
        var rows = await context.Source.ReadRegisteredNotificationApprovals(context.Binding, route.Host, route.HostRoute, ct);
        var current = route.RequirePending(rows, DateTimeOffset.UtcNow);
        if (current != reviewed) throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        if (approve && await context.Source.RegisteredNotificationGatePaused(context.Binding, ct))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.GatePaused);
        CurrentNotification(window, route);
        int sent = 0;
        try
        {
            await context.Source.DecideRegisteredNotification(context.Binding, current.Id, approve, ct, () =>
            {
                ct.ThrowIfCancellationRequested();
                RegisteredNotificationSession.RequireUnlocked();
                if (!ApprovalRewritePlan.IsPending(current, DateTimeOffset.UtcNow))
                    throw new RegisteredNotificationException(RegisteredNotificationProblem.Expired);
                Interlocked.Exchange(ref sent, 1);
            });
            return approve ? "登记服务已确认批准。" : "登记服务已确认拒绝。";
        }
        catch (DaemonApiException error) when ((int?)error.StatusCode is >= 400 and < 500 and not 408)
        {
            if (error.StatusCode == System.Net.HttpStatusCode.BadRequest)
            {
                var latest = await context.Source.ReadRegisteredNotificationApprovals(context.Binding, route.Host, route.HostRoute, ct);
                CurrentNotification(window, route);
                route.RequirePending(latest, DateTimeOffset.UtcNow);
            }
            throw;
        }
        catch (Exception) when (Volatile.Read(ref sent) != 0)
        {
            registeredDecisionChecks[route.Key] = (route, reviewed);
            return "审批决定结果待核对。请通过原登记服务只读核对。";
        }
    }

    internal async Task<string> ReconcileRegisteredNotification(RegisteredNotificationsWindow window, RegisteredNotification route)
    {
        if (!registeredDecisionChecks.TryGetValue(route.Key, out var pending)) return "此审批没有待核对的结果。";
        var previous = pending.Request;
        var context = CurrentNotification(window, route, reconcile: true);
        using var budget = NotificationDeadline(context);
        var rows = await context.Source.ReadRegisteredNotificationApprovals(context.Binding, route.Host, route.HostRoute, budget.Token);
        CurrentNotification(window, route, reconcile: true);
        var current = route.FindApproval(rows);
        if (current.RequestedAt != previous.RequestedAt || current.Command != previous.Command || current.TtlSecs != previous.TtlSecs)
            throw new RegisteredNotificationException(RegisteredNotificationProblem.ChangedAccess);
        string? result = current.Status switch
        {
            "approved" => "原登记服务的审批状态为已批准。",
            "rejected" => "原登记服务的审批状态为已拒绝。",
            "revoked" => "原登记服务的审批状态为已撤销。",
            "timed_out" => "原登记服务的审批状态为已过期。",
            _ => null
        };
        if (result != null) registeredDecisionChecks.Remove(route.Key);
        return result ?? "原登记服务仍显示待审批，结果继续待核对。";
    }

    private static CancellationTokenSource NotificationDeadline(RegisteredNotificationContext context)
    {
        var budget = CancellationTokenSource.CreateLinkedTokenSource(context.SelectionToken);
        budget.CancelAfter(TimeSpan.FromSeconds(30));
        return budget;
    }
}
