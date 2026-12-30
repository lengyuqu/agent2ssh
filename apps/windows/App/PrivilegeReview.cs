using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Windows.AppNotifications.Builder;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly Func<DaemonClient, IDesktopPrivilegeAdapter?>? desktopPrivilegeAdapter;
    private readonly DesktopPrivilegeAttempts privilegeAttempts = new();
    private readonly Dictionary<string, PrivilegeCard> privilegeCards = new(StringComparer.Ordinal);
    private (string Instance, string Task)? privilegeAttention;
    private (string Instance, string Task)? pendingPrivilegeLocation;
    private Action? refreshPrivilegeDialog;

    private sealed record PrivilegeCard(Border View, object Target, Action Refresh);

    private StackPanel PrivilegeCards => ReviewSidebarViewHost.PrivilegeReviewCards;

    private void ResetDesktopPrivilege()
    {
        refreshPrivilegeDialog?.Invoke();
        privilegeCards.Clear();
        privilegeAttention = null;
        if (closed) return;
        PrivilegeCards.Children.Clear();
        ShowPrivilegeStatus("");
    }

    private void ShowPrivilegeStatus(string text)
    {
        var status = ReviewSidebarViewHost.PrivilegeReviewStatus;
        status.Text = text;
        status.Visibility = text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void TickDesktopPrivilege(ReviewConnection connection)
    {
        if (!connection.ReadingPrivilege && DateTimeOffset.UtcNow >= connection.NextPrivilegeRead)
            _ = ReadDesktopPrivilege(connection);
        foreach (var card in privilegeCards.Values) card.Refresh();
        refreshPrivilegeDialog?.Invoke();
    }

    private static int PendingDesktopPrivilegeCount(ReviewConnection? connection, DateTimeOffset now) =>
        connection?.PrivilegeSnapshot is { } snapshot
            ? snapshot.PendingApprovals(now).Length + snapshot.PendingPrompts(now).Length : 0;

    private async Task ReadDesktopPrivilege(ReviewConnection connection)
    {
        if (!IsCurrentReview(connection) || connection.ReadingPrivilege) return;
        if (connection.PrivilegeSession is not { } session || !DesktopPrivilege.SupportsReview(connection.Client.Supports))
        {
            if (connection.PrivilegeSnapshot != null)
            {
                connection.PrivilegeSnapshot = null;
                connection.PrivilegeReadable = false;
                PaintPrivilegeCards(connection);
                refreshPrivilegeDialog?.Invoke();
            }
            if (pendingPrivilegeLocation != null)
            {
                pendingPrivilegeLocation = null;
                ShowPrivilegeStatus("当前服务无法核对通知中的原任务。");
            }
            return;
        }

        connection.ReadingPrivilege = true;
        var ct = connection.Token;
        try
        {
            var snapshot = await session.Read(ct);
            if (!IsCurrentReview(connection)) return;
            connection.PrivilegeSnapshot = snapshot;
            connection.PrivilegeReadable = true;
            bool changed = false;
            foreach (var approval in snapshot.Approvals)
                if (approval.DaemonInstanceId == snapshot.Instance && Guid.TryParse(approval.ApprovalId, out var id))
                    changed |= connection.PrivilegeApprovalIds.Add(id);
            if (changed && connection.Snapshot is { } ordinary) RenderCards(ordinary.Approvals);
            PaintPrivilegeCards(connection);
            refreshPrivilegeDialog?.Invoke();
            UpdateCardActions(connection);
            NotifyDesktopPrivilege(connection, snapshot);
            ReconcilePrivilegeFeedback(connection, snapshot);
            LocateDesktopPrivilege(snapshot);
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception)
        {
            if (!IsCurrentReview(connection)) return;
            connection.PrivilegeReadable = false;
            ShowPrivilegeStatus("暂时无法核对托管任务。恢复连接后将读取原任务。");
            foreach (var card in privilegeCards.Values) card.Refresh();
            refreshPrivilegeDialog?.Invoke();
        }
        finally
        {
            connection.ReadingPrivilege = false;
            connection.NextPrivilegeRead = DateTimeOffset.UtcNow.AddSeconds(5);
        }
    }

    private bool CanUsePrivilege(ReviewConnection connection) => IsCurrentReview(connection) &&
        connection.PrivilegeReadable && connection.PrivilegeSnapshot != null &&
        DesktopPrivilege.SupportsReview(connection.Client.Supports);

    private void PaintPrivilegeCards(ReviewConnection connection)
    {
        var targets = new Dictionary<string, object>(StringComparer.Ordinal);
        var now = DateTimeOffset.UtcNow;
        if (connection.PrivilegeSnapshot is { } snapshot)
        {
            foreach (var approval in snapshot.PendingApprovals(now)) targets.Add(approval.TaskId, approval);
            foreach (var prompt in snapshot.PendingPrompts(now)) targets[prompt.Task.TaskId] = prompt;
        }
        foreach (string task in privilegeCards.Keys.ToArray())
        {
            if (targets.TryGetValue(task, out var target) && Equals(target, privilegeCards[task].Target)) continue;
            PrivilegeCards.Children.Remove(privilegeCards[task].View);
            privilegeCards.Remove(task);
        }
        foreach (var (task, target) in targets)
        {
            if (!privilegeCards.TryGetValue(task, out var card))
            {
                card = target is DesktopAuthentication prompt
                    ? BuildPrivilegePrompt(connection, prompt)
                    : BuildPrivilegeApproval(connection, (DesktopApprovalViewV1)target);
                privilegeCards.Add(task, card);
                PrivilegeCards.Children.Add(card.View);
            }
            card.Refresh();
        }
    }

    private static TextBlock PrivilegeSummary(DesktopOperationPlanV1 plan) => Label(string.Join("\n",
        new[] { plan.IdentityLabel, $"操作 · {plan.Command}", $"来源 · {plan.Source}",
            plan.Reason == null ? null : $"原因 · {plan.Reason}",
            plan.ChangeId == null ? null : $"变更 · {plan.ChangeId}",
            plan.SideEffect == null ? null : $"预期影响 · {plan.SideEffect}" }.Where(value => value != null)));

    private Border PrivilegeCardFrame(string task, StackPanel content)
    {
        var frame = new Border
        {
            Child = content, Background = cardBackground, BorderBrush = cardBorder, BorderThickness = new Thickness(1),
            Padding = new Thickness(10), CornerRadius = new CornerRadius(8)
        };
        AutomationProperties.SetAutomationId(frame, "PrivilegeTask-" + task);
        return frame;
    }

    private static Button PrivilegeButton(string id, string text)
    {
        var button = new Button { Content = text, HorizontalAlignment = HorizontalAlignment.Stretch };
        AutomationProperties.SetAutomationId(button, id);
        AutomationProperties.SetName(button, text);
        return button;
    }

    private PrivilegeCard BuildPrivilegeApproval(ReviewConnection connection, DesktopApprovalViewV1 approval)
    {
        var status = Label("");
        var approve = PrivilegeButton("PrivilegeApprove", "复核并批准");
        var reject = PrivilegeButton("PrivilegeReject", "拒绝");
        var rewrite = PrivilegeButton("PrivilegeRewrite", "改写业务命令");
        approve.Click += async (_, _) => await ConfirmPrivilegeApproval(connection, approval, true, false);
        reject.Click += async (_, _) => await ConfirmPrivilegeApproval(connection, approval, false, false);
        rewrite.Click += async (_, _) => await ConfirmPrivilegeApproval(connection, approval, true, true);
        var panel = Form(Label("待审批 · 托管执行", strong: true), PrivilegeSummary(approval.Preview.Plan),
            Label($"风险 · {RiskLabel(approval.Preview.EffectiveRisk)}"));
        if (approval.Preview.MayRequireUserInput) panel.Children.Add(Label("执行前可能需要身份验证。"));
        foreach (var control in new FrameworkElement[] { status, approve, rewrite, reject }) panel.Children.Add(control);
        return new(PrivilegeCardFrame(approval.TaskId, panel), approval, () =>
        {
            bool pending = connection.PrivilegeSnapshot?.Contains(approval, DateTimeOffset.UtcNow) == true;
            bool ready = CanUsePrivilege(connection) && pending &&
                connection.PrivilegeSession!.Attempts.CanDecide(approval);
            reject.IsEnabled = ready;
            approve.IsEnabled = rewrite.IsEnabled = ready && connection.Snapshot?.Gate.Paused == false;
            status.Text = pending ? $"任务 {approval.TaskId} · {approval.ExpiresAt.ToLocalTime():HH:mm:ss} 到期"
                : "审批有效期已结束，等候服务确认。";
        });
    }

    private PrivilegeCard BuildPrivilegePrompt(ReviewConnection connection, DesktopAuthentication prompt)
    {
        var status = Label("");
        var binding = prompt.Prompt.Binding;
        var verify = PrivilegeButton("PrivilegeVerify", "输入应答…");
        var cancel = PrivilegeButton("PrivilegeCancelTask", "取消任务");
        var useSaved = prompt.AllowedSavedChoice is { } choice && connection.PrivilegeSession?.SupportsSavedPassword == true
            ? PrivilegeButton("PrivilegeUseSavedPassword", choice == DesktopSaveTargetV1.LoginPassword
                ? "使用已保存的登录账户密码" : "使用已保存的 su 密码")
            : null;
        verify.Click += async (_, _) => await ShowPrivilegePrompt(connection, prompt);
        cancel.Click += async (_, _) => await CancelPrivilegeTask(connection, prompt);
        var panel = Form(Label(PrivilegeChallengeTitle(prompt), strong: true), PrivilegeSummary(prompt.Prompt.Plan),
            status, verify, cancel);
        if (useSaved != null)
        {
            useSaved.Click += async (_, _) => await UseSavedPrivilegePassword(connection, prompt);
            panel.Children.Insert(panel.Children.Count - 2, useSaved);
        }
        return new(PrivilegeCardFrame(binding.TaskId, panel), prompt, () =>
        {
            bool pending = connection.PrivilegeSnapshot?.Contains(prompt, DateTimeOffset.UtcNow) == true;
            bool ready = CanUsePrivilege(connection) && pending;
            var attempts = connection.PrivilegeSession?.Attempts;
            verify.IsEnabled = ready && attempts?.CanAnswer(binding) == true;
            if (useSaved != null) useSaved.IsEnabled = verify.IsEnabled;
            cancel.IsEnabled = ready && attempts?.CanCancel(binding) == true;
            status.Text = pending ? PrivilegeDeadline(prompt) : "应答有效期已结束，等候服务确认。";
        });
    }

    private async Task UseSavedPrivilegePassword(ReviewConnection connection, DesktopAuthentication prompt)
    {
        if (!CanUsePrivilege(connection) ||
            connection.PrivilegeSnapshot?.Contains(prompt, DateTimeOffset.UtcNow) != true ||
            connection.PrivilegeSession is not { SupportsSavedPassword: true } session) return;
        try
        {
            var receipt = await session.UseSavedPassword(prompt, connection.Token);
            TrackPrivilegeFeedback(connection, prompt.Task.TaskId, receipt switch
            {
                DesktopPromptReceiptV1.Received => "使用请求已收到。请查看原任务的验证结果。",
                DesktopPromptReceiptV1.AlreadyHandled => "该应答已处理。请查看原任务。",
                DesktopPromptReceiptV1.Expired => "验证已过期。请查看原任务。",
                _ => "原验证绑定已变化。请查看原任务。"
            });
        }
        catch (Exception)
        {
            TrackPrivilegeFeedback(connection, prompt.Task.TaskId, "应答回执待确认。正在查询原待办与任务。");
        }
        finally
        {
            if (IsCurrentReview(connection)) _ = ReadDesktopPrivilege(connection);
        }
    }

    private static string PrivilegeChallengeTitle(DesktopAuthentication prompt) =>
        prompt.Prompt.Challenge == DesktopChallengeV1.OneTimeCode ? "需要一次性验证码" :
        prompt.Prompt.Plan.Identity.Method == "su" ? "需要 root 的 su 密码" : "需要登录账户密码进行 sudo 验证";

    private static string PrivilegeDeadline(DesktopAuthentication prompt)
    {
        string basis = prompt.Task.Approval == "mode_skipped" ? "完全放行 · 已跳过审批" : "已批准";
        var remaining = prompt.Deadline - DateTimeOffset.UtcNow;
        return $"{basis} · 等待身份验证 · 剩余 {(remaining > TimeSpan.Zero ? remaining : TimeSpan.Zero):mm\\:ss}";
    }

    private async Task ConfirmPrivilegeApproval(ReviewConnection connection, DesktopApprovalViewV1 approval,
        bool approve, bool rewrite)
    {
        if (!CanUsePrivilege(connection)) return;
        string action = rewrite ? "提交改写并重新复核" : approve ? "批准" : "拒绝";
        var content = Form(PrivilegeSummary(approval.Preview.Plan),
            Label($"风险 · {RiskLabel(approval.Preview.EffectiveRisk)}"));
        var command = Field("PrivilegeRewriteCommand", "业务命令", approval.Preview.Plan.Command);
        if (rewrite) content.Children.Add(command);
        await EditDialog($"{action}托管任务", action, content, async () =>
        {
            if (!CanUsePrivilege(connection) || approve && connection.Snapshot?.Gate.Paused != false)
                throw new InvalidOperationException("无法核对原审批或执行已暂停。");
            try
            {
                bool submitted = await connection.PrivilegeSession!.Decide(approval, approve,
                    rewrite ? new(command.Text) : null, DaemonClient.DialogCancellation.Value);
                TrackPrivilegeFeedback(connection, approval.TaskId,
                    submitted ? "决定已提交。正在查询原任务。" : "原审批已变化或处理，请核对原任务。");
            }
            catch (ArgumentException) { throw; }
            catch (Exception)
            {
                TrackPrivilegeFeedback(connection, approval.TaskId, "审批结果待确认。正在查询原任务。");
            }
            finally
            {
                if (IsCurrentReview(connection)) _ = ReadDesktopPrivilege(connection);
            }
        }, connection.Token, target: approval.TaskId, initialFocus: rewrite ? command : null);
    }

    private void NotifyDesktopPrivilege(ReviewConnection connection, DesktopPrivilegeSnapshot snapshot)
    {
        var now = DateTimeOffset.UtcNow;
        var arrivals = snapshot.PendingApprovals(now).Select(item => (Task: item.TaskId, Authentication: false))
            .Concat(snapshot.PendingPrompts(now).Select(item => (Task: item.Task.TaskId, Authentication: true)));
        foreach (var arrival in arrivals)
        {
            if (!connection.NotifiedPrivilegeTasks.Add(arrival) || active && ReviewSidebar.Visibility == Visibility.Visible)
                continue;
            attentionLocation = null;
            privilegeAttention = (snapshot.Instance, arrival.Task);
            RaiseAttention(arrival.Authentication ? "有托管任务等待验证" : "有托管任务等待审批", "打开审批侧栏查看原任务");
            if (!RefreshApprovalNotificationStatus()) continue;
            try
            {
                var notice = new AppNotificationBuilder()
                    .AddArgument("privilege_task", arrival.Task)
                    .AddArgument("privilege_instance", snapshot.Instance)
                    .AddText(arrival.Authentication ? "Agent2SSH · 等待身份验证" : "Agent2SSH · 托管任务待审批")
                    .AddText("打开 Agent2SSH 查看原任务。")
                    .BuildNotification();
                systemNotifications!.Show(notice);
            }
            catch (Exception) { }
        }
    }

    private void RequestPrivilegeLocation(string instance, string task)
    {
        SetWorkspaceSidebar(LayoutRegion.Review, true);
        pendingPrivilegeLocation = (instance, task);
        ShowPrivilegeStatus("正在核对通知对应的原任务…");
        if (review is { } connection) _ = ReadDesktopPrivilege(connection);
        else if (finding == null) _ = DiscoverHosts(allowStart: false);
    }

    private void LocateDesktopPrivilege(DesktopPrivilegeSnapshot snapshot)
    {
        if (pendingPrivilegeLocation is not { } route) return;
        pendingPrivilegeLocation = null;
        if (route.Instance != snapshot.Instance)
        {
            ShowPrivilegeStatus("通知来自之前的 daemon 实例，无法核对原任务。");
            return;
        }
        if (!snapshot.MatchesRoute(route.Instance, route.Task) || !privilegeCards.TryGetValue(route.Task, out var card))
        {
            var task = snapshot.Tasks.FirstOrDefault(item => item.TaskId == route.Task);
            ShowPrivilegeStatus(task == null
                ? $"原任务 {route.Task} 已无待办。"
                : $"原任务 {task.TaskId} · {PrivilegeTaskStatus(task)}");
            return;
        }
        ShowPrivilegeStatus($"已定位原任务 {route.Task}");
        card.View.StartBringIntoView();
    }

    private void TrackPrivilegeFeedback(ReviewConnection connection, string task, string text)
    {
        if (!IsCurrentReview(connection)) return;
        connection.PrivilegeFeedbackTask = task;
        ShowPrivilegeStatus(text);
    }

    private void ReconcilePrivilegeFeedback(ReviewConnection connection, DesktopPrivilegeSnapshot snapshot)
    {
        if (connection.PrivilegeFeedbackTask is not { } id ||
            snapshot.Tasks.FirstOrDefault(item => item.TaskId == id) is not { } task ||
            task.Status == "waiting_approval" || task is { Status: "running", Phase: "waiting_user" }) return;
        ShowPrivilegeStatus($"原任务 {task.TaskId} · {PrivilegeTaskStatus(task)}");
        if (task.Status is not ("queued" or "running" or "cancelling")) connection.PrivilegeFeedbackTask = null;
    }

    private static string PrivilegeTaskStatus(PrivilegeTaskViewV1 task) => (task.Status, task.Phase, task.ErrorCode) switch
    {
        (_, _, "auth_expired") => "身份验证已过期",
        (_, _, "authentication_failed") => "身份验证失败",
        (_, _, "operation_cancelled") => "已取消",
        (_, _, "remote_outcome_unknown") => "远端结果未知",
        ("running", "connecting", _) => "正在连接",
        ("running", "authenticating", _) => "正在验证身份",
        ("running", "executing", _) => "正在执行",
        ("succeeded", _, _) => "已完成",
        ("cancelled", _, _) => "已取消",
        ("failed", _, _) => "失败",
        ("rejected", _, _) => "请求已拒绝",
        ("timed_out", _, _) => "已超时",
        ("unknown", _, _) => "结果未知",
        _ => "已无可用的验证操作"
    };
}
