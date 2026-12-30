using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private AppNotificationManager? systemNotifications;
    private readonly Dictionary<Guid, Guid> registeredSystemRoutes = [];
    private Guid registeredSystemAuthorization = Guid.NewGuid();
    private bool systemNotificationAvailable;
    private bool notificationSettingsLoaded;
    private bool notificationPreferenceSaved = true;
    private (string Instance, Guid Id)? notificationLocation;
    private (ReviewConnection Connection, Guid Id)? attentionLocation;

    // Use the same per-app settings directory as layout, including isolated test profiles.
    private string NotificationPreferencePath => Path.Combine(layoutStore.Directory, "approval-notifications.txt");

    internal void LoadApprovalNotifications()
    {
        if (notificationSettingsLoaded) return;
        try
        {
            SystemApprovalNotifications.IsOn = File.Exists(NotificationPreferencePath) &&
                File.ReadAllText(NotificationPreferencePath).Trim() == "enabled";
        }
        catch (IOException) { notificationPreferenceSaved = false; }
        catch (UnauthorizedAccessException) { notificationPreferenceSaved = false; }
        notificationSettingsLoaded = true;
        Closed += (_, _) => UnregisterApprovalNotifications();
        Activated += (_, _) => RefreshApprovalNotificationStatus();
        RefreshApprovalNotificationStatus();
    }

    internal void ToggleApprovalNotifications(object sender, RoutedEventArgs e)
    {
        if (!notificationSettingsLoaded) return;
        notificationPreferenceSaved = false;
        try
        {
            Directory.CreateDirectory(layoutStore.Directory);
            string temporary = NotificationPreferencePath + "." + Guid.NewGuid().ToString("N");
            try
            {
                File.WriteAllText(temporary, SystemApprovalNotifications.IsOn ? "enabled" : "disabled");
                File.Move(temporary, NotificationPreferencePath, overwrite: true);
                notificationPreferenceSaved = true;
            }
            finally { if (File.Exists(temporary)) File.Delete(temporary); }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        if (!SystemApprovalNotifications.IsOn) UnregisterApprovalNotifications();
        RefreshApprovalNotificationStatus();
    }

    private bool RefreshApprovalNotificationStatus()
    {
        if (!notificationSettingsLoaded || closed) return false;
        var suffix = notificationPreferenceSaved ? "" : " · 设置未写入磁盘";
        if (!SystemApprovalNotifications.IsOn)
        {
            SystemApprovalNotificationStatus.Text = "已关闭 · 窗口内提示仍可用" + suffix;
            return RememberNotificationAvailability(false);
        }
        try
        {
            if (AppNotificationManager.IsSupported())
            {
                if (systemNotifications == null)
                {
                    var manager = AppNotificationManager.Default;
                    manager.NotificationInvoked += OnApprovalNotificationInvoked;
                    try { manager.Register(); }
                    catch { manager.NotificationInvoked -= OnApprovalNotificationInvoked; throw; }
                    systemNotifications = manager;
                }
                var setting = systemNotifications.Setting;
                SystemApprovalNotificationStatus.Text = (setting switch
                {
                    AppNotificationSetting.Enabled => "系统通知已启用",
                    AppNotificationSetting.DisabledByGroupPolicy => "组织策略已关闭系统通知 · 仅窗口内提示",
                    AppNotificationSetting.DisabledForUser or AppNotificationSetting.DisabledForApplication =>
                        "Windows 通知权限已关闭 · 仅窗口内提示",
                    _ => "系统通知不可用 · 仅窗口内提示"
                }) + suffix;
                return RememberNotificationAvailability(setting == AppNotificationSetting.Enabled);
            }
        }
        catch (Exception) { } // Unsupported session, SDK activation or registration failure.
        SystemApprovalNotificationStatus.Text = "系统通知不可用（如管理员模式）· 仅窗口内提示" + suffix;
        return RememberNotificationAvailability(false);
    }

    private bool RememberNotificationAvailability(bool available)
    {
        if (systemNotificationAvailable != available)
        {
            systemNotificationAvailable = available;
            registeredSystemAuthorization = Guid.NewGuid();
            registeredSystemRoutes.Clear();
        }
        return available;
    }

    private void UnregisterApprovalNotifications()
    {
        RememberNotificationAvailability(false);
        if (systemNotifications is not { } manager) return;
        systemNotifications = null;
        manager.NotificationInvoked -= OnApprovalNotificationInvoked;
        try { manager.Unregister(); }
        catch (Exception) { }
    }

    private static string NotificationInstanceKey(DaemonClient client)
    {
        try
        {
            using var process = Process.GetProcessById(client.Pid);
            string identity = $"{client.IdentityKey}|{process.StartTime.ToUniversalTime().Ticks}";
            return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(identity)));
        }
        catch (Exception) { return Guid.NewGuid().ToString("N"); }
    }

    private void NotifyApprovalArrived(ReviewConnection connection, Approval[] approvals)
    {
        var arrivals = connection.Arrivals.Observe(approvals, DateTimeOffset.UtcNow);
        if (arrivals.Length == 0 || !IsCurrentReview(connection) || (active && ReviewSidebar.Visibility == Visibility.Visible)) return;
        var latest = arrivals[^1];
        privilegeAttention = null;
        attentionLocation = (connection, latest.Id);
        RaiseAttention(arrivals.Length == 1 ? "有新审批请求" : $"有 {arrivals.Length} 项新审批请求",
            "打开审批侧栏查看请求");
        if (!RefreshApprovalNotificationStatus()) return;
        foreach (var arrival in arrivals)
        {
            try
            {
                var notification = new AppNotificationBuilder()
                    .AddArgument("approval", arrival.Id.ToString("D"))
                    .AddArgument("instance", connection.NotificationInstance)
                    .AddText("Agent2SSH · 待审批")
                    .AddText($"来自 {arrival.Host} 的请求。点击查看审批。")
                    .BuildNotification();
                notification.Tag = arrival.Id.ToString("D");
                systemNotifications!.Show(notification);
                if (notification.Id != 0)
                {
                    SystemApprovalNotificationStatus.Text = $"Windows 通知已提交 · {arrival.Id:D}";
                    continue;
                }
            }
            catch (Exception) { }
            SystemApprovalNotificationStatus.Text = "Windows 未接收系统通知 · 仅窗口内提示";
            break;
        }
    }

    private void OnApprovalNotificationInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
        => HandleNotificationInvocation(args);

    internal void HandleNotificationInvocation(AppNotificationActivatedEventArgs args)
    {
        if (args.Arguments.TryGetValue("privilege_instance", out var privilegeInstance) &&
            args.Arguments.TryGetValue("privilege_task", out var privilegeTask))
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (closed || !SystemApprovalNotifications.IsOn) return;
                Activate();
                RequestPrivilegeLocation(privilegeInstance, privilegeTask);
            });
            return;
        }
        if (args.Arguments.TryGetValue("registered", out var registered))
        {
            DispatcherQueue.TryEnqueue(() => ActivateRegisteredNotification(registered));
            return;
        }
        if (!args.Arguments.TryGetValue("instance", out var instance) ||
            !args.Arguments.TryGetValue("approval", out var approval) ||
            !Guid.TryParse(approval, out var id) || id == Guid.Empty) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (closed || !SystemApprovalNotifications.IsOn) return;
            Activate();
            notificationLocation = (instance, id);
            if (review is { Snapshot: not null } connection) LocateSystemNotification(connection);
            else
            {
                OpenApprovalLocationSidebar();
                ApprovalLocateStatus.Text = "正在核对通知对应的审批…";
                if (finding == null && review == null) _ = DiscoverHosts(allowStart: false);
            }
        });
    }

    private string PublishRegisteredSystemNotification(RegisteredNotification route)
    {
        if (!RefreshApprovalNotificationStatus()) return SystemApprovalNotificationStatus.Text;
        try
        {
            var notification = new AppNotificationBuilder()
                .AddArgument("registered", route.Activation.ToString("N"))
                .AddText("Agent2SSH · " + route.Title)
                .AddText(RegisteredNotification.SystemBody)
                .BuildNotification();
            notification.Tag = route.Activation.ToString("N");
            notification.Group = "registered-activity";
            systemNotifications!.Show(notification);
            if (notification.Id != 0)
            {
                registeredSystemRoutes[route.Activation] = registeredSystemAuthorization;
                return "Windows 已接收通知。";
            }
        }
        catch (Exception) { }
        return "Windows 未接收通知 · 仅在应用内显示。";
    }

    private bool IsCurrentRegisteredSystemNotification(Guid activation) => RefreshApprovalNotificationStatus() &&
        registeredSystemRoutes.TryGetValue(activation, out var authorization) && authorization == registeredSystemAuthorization;

    private void LocateSystemNotification(ReviewConnection connection)
    {
        if (notificationLocation is not { } route) return;
        notificationLocation = null;
        OpenApprovalLocationSidebar();
        if (route.Instance != connection.NotificationInstance)
        {
            ApprovalLocateStatus.Text = "通知来自之前的 daemon 实例，无法确认对应审批。";
            return;
        }
        RequestApprovalLocation(route.Id);
    }

    private void RaiseAttention(string title, string detail)
    {
        if (closed || AttentionBar == null) return;
        AttentionTitle.Text = title;
        AttentionDetail.Text = detail;
        ToolTipService.SetToolTip(AttentionDetail, detail);
        FootStatus.Visibility = Visibility.Collapsed;
        AttentionBar.Visibility = Visibility.Visible;
        AutomationProperties.SetName(AttentionBar, $"{title} · {detail}");
        AutomationProperties.SetHelpText(AttentionBar, detail);
        UpdateResidentApprovals();
    }

    private void ResetAttention()
    {
        attentionLocation = null;
        privilegeAttention = null;
        if (AttentionBar == null) return;
        AttentionBar.Visibility = Visibility.Collapsed;
        FootStatus.Visibility = TerminalContentVisible ? Visibility.Visible : Visibility.Collapsed;
        UpdateResidentApprovals();
    }

    private int residentApprovalCount;

    private void UpdateResidentApprovals()
    {
        if (ResidentPending == null) return;
        bool attention = AttentionBar.Visibility == Visibility.Visible;
        bool title = !ModePreferences.Shows(LayoutRegion.Foot);
        ResidentPending.Visibility = title && (attention || residentApprovalCount > 0)
            ? Visibility.Visible : Visibility.Collapsed;
        ResidentDismiss.Visibility = title && attention ? Visibility.Visible : Visibility.Collapsed;
        string caption = residentApprovalCount > 0 ? $"待审批 {residentApprovalCount}" : "审批提醒";
        string detail = attention ? $"{AttentionTitle.Text} · {AttentionDetail.Text}" : caption;
        ResidentPending.Content = caption;
        AutomationProperties.SetName(ResidentPending, $"查看审批，{caption}");
        AutomationProperties.SetHelpText(ResidentPending, detail);
        ToolTipService.SetToolTip(ResidentPending, detail);
    }

    private void OpenResidentApprovals(object sender, RoutedEventArgs e)
    {
        if (AttentionBar.Visibility == Visibility.Visible) OpenAttention(sender, e);
        else ShowApprovals(sender, e);
    }

    private void DismissAttention(object sender, RoutedEventArgs e) => ResetAttention();

    private void OpenAttention(object sender, RoutedEventArgs e)
    {
        var target = attentionLocation;
        var privilege = privilegeAttention;
        ResetAttention();
        if (privilege is { } original) RequestPrivilegeLocation(original.Instance, original.Task);
        else if (target is { } route && IsCurrentReview(route.Connection)) RequestApprovalLocation(route.Id);
        else ShowApprovals(sender, e);
    }

    private void OpenAttentionActivity(object sender, RoutedEventArgs e)
    {
        var target = attentionLocation;
        var privilege = privilegeAttention;
        ResetAttention();
        if (privilege is { } original) RequestPrivilegeLocation(original.Instance, original.Task);
        else if (target is { } route && IsCurrentReview(route.Connection)) ShowApprovalEvents(route.Connection, route.Id);
        else
        {
            ShowActivity(sender, e);
            ActivityAttentionOnly.IsChecked = true;
        }
    }
}
