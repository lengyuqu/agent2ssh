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
/// PW17 / F19. Broadcasting types one command into several live terminals. The daemon authorizes
/// the whole batch and rejects it as a unit, so this previews first and only submits after an
/// explicit confirmation — a refusal must leave every terminal untouched.
/// </summary>
public sealed partial class MainWindow
{
    private bool broadcastBusy;

    /// <summary>Every pane that is actually writable right now, with the host it is connected to.</summary>
    private BroadcastTarget[] BroadcastTargets() => Panes
        .Where(pane => pane.Session.Writable && pane.Session.Id is Guid)
        .Select(pane => new BroadcastTarget(pane.Session.Id!.Value.ToString(), pane.Host.Name))
        .ToArray();

    private void OpenBroadcast(object sender, RoutedEventArgs e) => _ = BroadcastDialog();

    private async Task BroadcastDialog()
    {
        if (closed || client is not { } source || broadcastBusy || closeDialog) return;
        var targets = BroadcastTargets();
        if (targets.Length == 0)
        {
            if (!remotePage) Bytes.Text = "没有已连接的终端可以广播";
            return;
        }
        var command = Field("BroadcastCommand", "命令");
        command.AcceptsReturn = false;
        var selected = new ListView { SelectionMode = ListViewSelectionMode.Multiple, MaxHeight = 160 };
        AutomationProperties.SetAutomationId(selected, "BroadcastTargets");
        foreach (var pane in Panes.Where(item => item.Session.Writable))
            selected.Items.Add($"{pane.Label} · {pane.Host.Address}");
        for (int i = 0; i < selected.Items.Count; i++) selected.SelectedItems.Add(selected.Items[i]);
        var preview = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(preview, "BroadcastPreview");
        preview.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
            AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
        broadcastBusy = true;
        try
        {
            await EditDialog("广播到已连接终端", "广播", Form(
                new TextBlock
                {
                    Text = "命令会写入所选终端的 PTY。daemon 对整批做一次授权：被拒时不会写入任何终端。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, selected, command, preview), async () =>
            {
                string text = command.Text;
                if (text.Length == 0) throw new ArgumentException("请输入要广播的命令");
                // Control characters would let one "line" inject extra commands into every
                // terminal, so the command has to be a single line.
                if (text.Any(char.IsControl)) throw new ArgumentException("命令不能包含换行或控制字符");
                var chosen = BroadcastTargets()
                    .Where(target => selected.SelectedItems.OfType<string>()
                        .Any(label => label.Contains(target.Host, StringComparison.Ordinal)))
                    .ToArray();
                if (chosen.Length == 0) throw new ArgumentException("请选择至少一个终端");
                var plan = await source.PreviewBroadcast(text, chosen, CancellationToken.None);
                preview.Text = Describe(plan);
                if (plan.Targets.Any(item => item.Blocked) || plan.OverallRisk == "blocked")
                    throw new InvalidOperationException("至少一个目标被策略禁止，未发送任何命令");
                var result = await source.Broadcast(text, chosen, CancellationToken.None);
                preview.Text = Describe(plan) + "\n\n" + Describe(result);
                (HostManagementNotice.Text) = result.Error == null
                    ? $"已广播到 {result.Sent} 个终端"
                    : $"已广播到 {result.Sent} 个终端 · 拒绝 {result.Rejected} · {result.Error}";
            }, CancellationToken.None);
        }
        catch (Exception error) { (HostManagementNotice.Text) = error.Message; }
        finally
        {
            broadcastBusy = false;
            if (!closed) SyncTerminalControls();
        }
    }

    private static string Describe(BroadcastPreview plan)
    {
        var text = new StringBuilder();
        text.AppendLine($"整体风险 · {RiskLabel(plan.OverallRisk)}" +
            (plan.RequiresApproval ? " · 需要审批" : ""));
        foreach (var target in plan.Targets)
            text.AppendLine($"· {target.Host} · {RiskLabel(target.RiskLevel)}" +
                (target.Blocked ? " · 禁止" : target.NeedsApproval ? " · 需审批" : "") +
                (target.Reason == null ? "" : $" · {target.Reason}"));
        if (plan.Warnings.Length > 0) text.AppendLine("警告 · " + string.Join("；", plan.Warnings));
        return text.ToString().TrimEnd();
    }

    private static string Describe(BroadcastResult result) => result.Error == null
        ? $"已写入 {result.Sent} 个终端 · 拒绝 {result.Rejected}"
        : $"已写入 {result.Sent} · 拒绝 {result.Rejected} · {result.Error}";
}
