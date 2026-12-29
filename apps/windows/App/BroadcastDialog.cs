using System;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW17 / F19. Broadcasting types one command into several live terminals.
///
/// The daemon contract shapes this UI in three ways that are easy to get wrong:
///  - a target is a <c>terminal_id</c>, never a host name — two panes on one host are two
///    different targets, and a similar alias must never be matched by text;
///  - authorization refusals come back as HTTP 200 with per-target <c>authorized: false</c> and an
///    <c>error</c>, so a refusal is not an exception and must be read from the body;
///  - <c>sent</c> means "enqueued to the live terminal", not "the remote command finished".
///
/// The flow is therefore preview → explicit confirm → send, and any change to the command or the
/// target set invalidates the preview.
/// </summary>
public sealed partial class MainWindow
{
    private bool broadcastBusy;

    /// <summary>One selectable target, bound to its terminal id and never resolved from a label.</summary>
    private sealed record BroadcastChoice(string TerminalId, string Host, string Label, TerminalPane Pane)
    {
        public override string ToString() => $"{Label} · {Host}";
    }

    private BroadcastChoice[] BroadcastChoices() => Panes
        .Where(pane => pane.IsLocal && pane.Source == client && pane.Session.Writable && pane.Session.Id is Guid)
        .Select(pane => new BroadcastChoice(pane.Session.Id!.Value.ToString(), pane.Session.Alias, pane.Label, pane))
        .ToArray();

    private void OpenBroadcast(object sender, RoutedEventArgs e) => _ = BroadcastDialog();

    private async Task BroadcastDialog()
    {
        if (closed || client is not { } source || broadcastBusy || closeDialog) return;
        var choices = BroadcastChoices();
        if (choices.Length < 2)
        {
            // The route refuses fewer than two targets, so saying so is better than a 400 later.
            if (!remotePage) Bytes.Text = "广播需要至少两个已连接的终端";
            else HostManagementNotice.Text = "广播需要至少两个已连接的终端";
            return;
        }
        var command = Field("BroadcastCommand", "命令（单行，服务端会追加回车）");
        var selected = new ListView { SelectionMode = ListViewSelectionMode.Multiple, MaxHeight = 150 };
        AutomationProperties.SetAutomationId(selected, "BroadcastTargets");
        foreach (var choice in choices) selected.Items.Add(choice);
        // Default: every live terminal, which is what the card asks for.
        foreach (var choice in choices) selected.SelectedItems.Add(choice);
        var preview = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(preview, "BroadcastPreview");
        preview.RegisterPropertyChangedCallback(TextBlock.TextProperty, (s, _) =>
            AutomationProperties.SetHelpText((TextBlock)s!, ((TextBlock)s!).Text));
        var notice = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Hint(), FontSize = 12 };
        AutomationProperties.SetAutomationId(notice, "BroadcastNotice");

        // The dialog only previews. Confirming is what sends, and it re-derives the target set
        // from the boxes rather than from anything captured when the preview ran.
        var confirm = new Button { Content = "确认广播", IsEnabled = false, HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetAutomationId(confirm, "BroadcastConfirm");
        // Any edit invalidates the preview: the confirmed command must be the previewed one.
        BroadcastResult? plan = null;
        BroadcastChoice[] plannedTargets = [];
        string plannedCommand = "";
        // Every edit bumps the generation, so a preview that was in flight when the user changed
        // the command or the targets cannot come back and re-enable the confirmation button.
        int generation = 0;
        void Invalidate()
        {
            generation++;
            plan = null;
            confirm.IsEnabled = false;
            preview.Text = "";
            notice.Text = "命令或目标已变更，请重新预览";
        }
        command.TextChanged += (_, _) => Invalidate();
        selected.SelectionChanged += (_, _) => Invalidate();
        var previewButton = new Button { Content = "预览风险", HorizontalAlignment = HorizontalAlignment.Left };
        AutomationProperties.SetAutomationId(previewButton, "BroadcastPreviewButton");

        previewButton.Click += async (_, _) =>
        {
            try
            {
                var chosen = selected.SelectedItems.OfType<BroadcastChoice>().ToArray();
                string text = command.Text;
                ValidateBroadcast(text, chosen, source);
                int issued = ++generation;
                previewButton.IsEnabled = false;
                var answer = await source.PreviewBroadcast(text,
                    chosen.Select(item => new BroadcastTarget(item.TerminalId, item.Host)).ToArray(),
                    CancellationToken.None);
                // Discard an answer the user has already invalidated by editing the command or
                // the target set while this request was in flight.
                if (closed || issued != generation) return;
                ValidateBroadcast(text, chosen, source);
                if (!answer.Targets.Select(t => t.TerminalId).Order().SequenceEqual(chosen.Select(t => t.TerminalId).Order()))
                    throw new InvalidOperationException("预览目标不匹配，请重新选择终端");
                plan = answer;
                plannedTargets = chosen;
                plannedCommand = text;
                preview.Text = DescribePreview(answer, chosen);
                // all_or_nothing means one refused target sends nothing anywhere. Sending that
                // batch would be a guaranteed no-op, so the confirmation stays disabled and the
                // user is told which target has to be fixed or removed first.
                var refused = answer.Targets.Where(item => !item.Authorized).ToArray();
                notice.Text = refused.Length > 0
                    ? $"有 {refused.Length} 个目标未通过预检（{string.Join("、", refused.Select(item => chosen.Single(c => c.TerminalId == item.TerminalId).Label))}），"
                      + "整批会被拒绝且不会向任何终端发送。请取消勾选这些目标或修正后再预览。"
                    : answer.RequiresApproval ? "整批需要审批，确认后会等待审批结果" : "可以广播";
                confirm.IsEnabled = refused.Length == 0;
            }
            catch (Exception error) { notice.Text = error.Message; }
            finally { previewButton.IsEnabled = true; }
        };
        // A second click while the first send is in flight would deliver the command twice.
        bool sending = false;
        confirm.Click += async (_, _) =>
        {
            if (plan == null || sending || exiting || closed) return;
            sending = true;
            broadcastSending = true;
            try
            {
                // Re-check the identity of what is about to be sent against what was previewed.
                var chosen = selected.SelectedItems.OfType<BroadcastChoice>().ToArray();
                if (!string.Equals(command.Text, plannedCommand, StringComparison.Ordinal) ||
                    !chosen.Select(item => item.TerminalId).OrderBy(id => id)
                        .SequenceEqual(plannedTargets.Select(item => item.TerminalId).OrderBy(id => id)))
                    throw new InvalidOperationException("命令或目标与预览时不同，请重新预览");
                ValidateBroadcast(command.Text, chosen, source);
                confirm.IsEnabled = false;
                var result = await source.Broadcast(command.Text,
                    chosen.Select(item => new BroadcastTarget(item.TerminalId, item.Host)).ToArray(),
                    CancellationToken.None);
                if (closed || client != source) return;
                if (!result.Targets.Select(t => t.TerminalId).Order().SequenceEqual(plannedTargets.Select(t => t.TerminalId).Order()))
                    throw new InvalidOperationException("返回的终端标识与预览不一致，结果待核对，请勿重发");
                preview.Text = DescribePreview(plan, plannedTargets) + "\n\n" + DescribeResult(result, plannedTargets);
                notice.Text = result.Sent > 0
                    ? $"已入队 {result.Sent} 个终端（入队不等于执行完成）"
                    : "没有任何终端收到命令";
                HostManagementNotice.Text = notice.Text;
                // The preview is spent: sending again would need a fresh preview, so the
                // confirmation stays disabled until the user previews once more.
                plan = null;
                generation++;
            }
            catch (Exception error)
            {
                notice.Text = error.Message;
                // A reply that never arrived is indeterminate: the batch may already be in
                // flight, so this does not re-enable the button. Re-preview to send again.
                if (error is System.Net.Http.HttpRequestException { StatusCode: null }
                    or OperationCanceledException or ManagementResultUnknownException)
                {
                    broadcastUnconfirmed = true;
                    notice.Text += " · 结果未确认，请重新预览后再决定是否重发";
                    plan = null;
                    generation++;
                }
                else confirm.IsEnabled = true;
            }
            finally { sending = false; broadcastSending = false; }
        };

        broadcastBusy = true;
        try
        {
            await EditDialog("广播到已连接终端", "关闭", Form(
                new TextBlock
                {
                    Text = "目标按终端实例选择，同一主机的两个终端是两个目标。先预览，再确认；"
                         + "daemon 对整批做一次授权，任一目标被拒时不会向任何终端写入。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, selected, command, previewButton, preview, notice, confirm), () => Task.CompletedTask,
                CancellationToken.None);
        }
        finally
        {
            broadcastBusy = false;
            if (!closed) SyncTerminalControls();
        }
    }

    /// <summary>The daemon's own request rules, checked here so the failure names the field.</summary>
    private void ValidateBroadcast(string command, BroadcastChoice[] chosen, DaemonClient source)
    {
        if (client != source || chosen.Any(c => c.Pane.Source != source || !Panes.Contains(c.Pane) ||
            !c.Pane.Session.Writable || c.TerminalId != c.Pane.Session.Id?.ToString() ||
            c.Pane.IsShell && c.Pane.Session.Instance != source.DiscoveryInstanceId))
            throw new InvalidOperationException("原终端或服务已失效，请重新选择目标");
        if (command.Length == 0) throw new ArgumentException("请输入要广播的命令");
        if (command.Any(char.IsControl)) throw new ArgumentException("命令不能包含换行或控制字符");
        if (chosen.Length < 2) throw new ArgumentException("至少选择两个终端");
        if (chosen.Length > 32) throw new ArgumentException("最多 32 个终端");
        if (chosen.Select(item => item.TerminalId).Distinct().Count() != chosen.Length)
            throw new ArgumentException("目标中有重复的终端");
    }

    private static string DescribePreview(BroadcastResult plan, BroadcastChoice[] choices)
    {
        var text = new StringBuilder();
        text.AppendLine($"整体风险 · {RiskLabel(plan.OverallRisk)}" +
            (plan.RequiresApproval ? " · 整批需要审批" : ""));
        foreach (var target in plan.Targets)
            text.AppendLine($"· {choices.Single(c => c.TerminalId == target.TerminalId).Label} · {RiskLabel(target.RiskLevel)}" +
                (target.Authorized ? "" : " · 未通过预检") +
                (target.RequiresApproval ? " · 需审批" : "") +
                (target.MatchedPolicy == null ? "" : $" · {target.MatchedPolicy}"));
        return text.ToString().TrimEnd();
    }

    private static string DescribeResult(BroadcastResult result, BroadcastChoice[] targets)
    {
        var text = new StringBuilder();
        text.AppendLine($"广播 {result.BroadcastId?.ToString()[..8] ?? "—"} · 入队 {result.Sent} · 拒绝 {result.Rejected}");
        foreach (var target in result.Targets)
        {
            var label = targets.FirstOrDefault(item => item.TerminalId == target.TerminalId)?.Label ?? target.Host;
            // "sent" is the queue accepting the bytes; the remote command has not finished.
            string state = target.Sent ? "已入队（远端尚未完成）"
                : !target.Authorized ? "被拒绝"
                : target.RequiresApproval && !target.ApprovalGranted ? "审批未通过"
                : "未发送";
            text.AppendLine($"· {label} · {state}" + (target.Error == null ? "" : $" · {target.Error}"));
        }
        return text.ToString().TrimEnd();
    }
}
