using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW01 / F39/F08 port forwards. `/forwards` exposes rules and lifecycle; `/forwards/stats`
/// supplies live state, counters and the saved/restore policy; `/forwards/control` batches
/// actions and guards saving the displayed stopped rule against concurrent definition edits.
/// </summary>
public sealed partial class MainWindow
{
    private const int TunnelPaneIndex = 2;

    private ForwardRule[] tunnels = [];
    private ForwardStatus[] tunnelStatuses = [];
    private bool tunnelBusy, tunnelsUnavailable, tunnelStatsUnavailable, paintingTunnels;
    private string? tunnelNotice, tunnelBatchNotice;
    private readonly Dictionary<Guid, string> tunnelBatchResults = new();
    private int tunnelRead;
    private TunnelBatchWindow? tunnelBatchWindow;

    private bool TunnelCapable => client != null && !tunnelsUnavailable;

    private void ResetTunnels()
    {
        tunnels = [];
        tunnelStatuses = [];
        tunnelBusy = false;
        tunnelsUnavailable = false;
        tunnelStatsUnavailable = false;
        paintingTunnels = false;
        tunnelNotice = null;
        tunnelBatchNotice = null;
        tunnelBatchResults.Clear();
        tunnelRead++;
        if (closed) return;
        TunnelList.ItemsSource = null;
        PaintTunnels();
    }

    private void ShowTunnels(object sender, RoutedEventArgs e) => ShowTunnelPage();

    private void ShowTunnelPage()
    {
        ReviewTabs.SelectedIndex = TunnelPaneIndex;
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (client is { } source) _ = LoadTunnels(source);
    }

    private void CreateTunnelBatch(object sender, RoutedEventArgs e) => OpenTunnelBatchEditor();

    internal void OpenTunnelBatchEditor()
    {
        if (closed || exiting) return;
        ShowTunnelPage();
        if (tunnelBatchWindow is { } existing)
        {
            existing.Activate();
            return;
        }
        if (client is not { } source || tunnelBusy || closeDialog || editDialogOpen || gateDialog != null) return;
        var editor = new TunnelBatchWindow(source, (HostList.SelectedItem as Item)?.Host?.Name,
            () => !closed && !exiting && client == source, () =>
            {
                ShowApprovals(this, new RoutedEventArgs());
                Activate();
            }, () => _ = LoadTunnels(source));
        tunnelBatchWindow = editor;
        editor.Closed += (_, _) =>
        {
            tunnelBatchWindow = null;
            if (!closed) PaintTunnels();
        };
        PaintTunnels();
        editor.Activate();
    }

    /// <summary>Reads the rule list and, when declared, the separate live statistics view.</summary>
    private async Task LoadTunnels(DaemonClient source)
    {
        int request = ++tunnelRead;
        try
        {
            if (!await ReloadTunnelData(source, request)) return;
            tunnelsUnavailable = false;
            tunnelNotice = null;
        }
        catch (HttpRequestException ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            if (closed || client != source || request != tunnelRead) return;
            tunnelsUnavailable = true;
            tunnels = [];
            tunnelStatuses = [];
            tunnelNotice = "当前 daemon 没有隧道接口";
        }
        catch (Exception ex)
        {
            if (closed || client != source || request != tunnelRead) return;
            tunnelNotice = $"读取隧道失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            if (!closed && client == source && request == tunnelRead) PaintTunnels();
        }
    }

    private async Task<bool> ReloadTunnelData(DaemonClient source, int? revision = null)
    {
        int request = revision ?? ++tunnelRead;
        var rules = await source.Forwards(CancellationToken.None);
        ForwardStatus[] statuses = [];
        bool unavailable = !source.Supports("forwards.stats");
        if (!unavailable)
        {
            try { statuses = await source.ForwardStats(CancellationToken.None); }
            catch (Exception) { unavailable = true; }
        }
        if (closed || client != source || request != tunnelRead) return false;
        tunnels = rules;
        tunnelStatuses = statuses;
        tunnelStatsUnavailable = unavailable;
        return true;
    }

    private void PaintTunnels()
    {
        if (TunnelList == null || TunnelStatus == null || paintingTunnels) return;
        paintingTunnels = true;
        try
        {
            if (TunnelList.ItemsSource is not ForwardRule[] current || !current.SequenceEqual(tunnels))
            {
                var previousSelection = TunnelList.SelectedItems.OfType<ForwardRule>().Select(item => item.Id).ToHashSet();
                var ordered = tunnels.OrderBy(item => item.Host).ThenBy(item => item.BindPort).ToArray();
                TunnelList.ItemsSource = ordered;
                foreach (var rule in ordered)
                    if (previousSelection.Contains(rule.Id)) TunnelList.SelectedItems.Add(rule);
            }
        }
        finally { paintingTunnels = false; }
        bool ready = client != null && !tunnelBusy && tunnelBatchWindow == null && !tunnelsUnavailable;
        var selected = TunnelList.SelectedItems.OfType<ForwardRule>().ToArray();
        var chosen = selected.Length == 1 ? selected[0] : null;
        TunnelCreate.IsEnabled = ready;
        TunnelCreateBatch.IsEnabled = ready || tunnelBatchWindow != null;
        TunnelStart.IsEnabled = ready && chosen != null;
        TunnelStop.IsEnabled = ready && chosen != null;
        TunnelEdit.IsEnabled = ready && chosen != null;
        TunnelDelete.IsEnabled = ready && chosen != null;
        bool control = ready && Supports("forwards.control");
        TunnelBatchButton.IsEnabled = control;
        TunnelSelectAll.IsEnabled = ready && tunnels.Length > 0;
        TunnelSelectNone.IsEnabled = ready && selected.Length > 0;
        foreach (var item in new[] { TunnelBatchStart, TunnelBatchStop, TunnelBatchRestart, TunnelBatchProbe })
            item.IsEnabled = control && selected.Length > 0;
        bool canSave = Supports("forwards.control.save_current");
        TunnelSaveCurrent.Visibility = canSave ? Visibility.Visible : Visibility.Collapsed;
        TunnelSaveAutoStart.Visibility = canSave ? Visibility.Visible : Visibility.Collapsed;
        var chosenStatus = chosen == null ? null : tunnelStatuses.FirstOrDefault(item => item.Id == chosen.Id);
        bool stopped = chosenStatus?.State is "stopped" or "error" or "stopping_error";
        TunnelSaveCurrent.IsEnabled = canSave && ready && chosen != null && stopped;
        TunnelSaveAutoStart.IsEnabled = canSave && ready && chosen != null && stopped;
        TunnelStatus.Text = tunnelNotice ?? (tunnelsUnavailable ? "当前 daemon 没有隧道接口" :
            tunnels.Length == 0 ? "暂无隧道。可以新建单条或批量创建。" :
            selected.Length > 1 ? $"{tunnels.Length} 条隧道规则 · 已选 {selected.Length} 条" : $"{tunnels.Length} 条隧道规则");
        TunnelBatchNotice.Text = tunnelBatchNotice ?? "";
        AutomationProperties.SetHelpText(TunnelBatchNotice, TunnelBatchNotice.Text);
        TunnelStats.Text = tunnels.Length == 0 ? "" : tunnelStatsUnavailable
            ? "连接数与流量：当前 daemon 未提供只读统计接口，因此不显示推断值。"
            : "连接数与流量来自 /forwards/stats；绑定端口只在该隧道实际监听时显示。";
        string detail = chosen != null ? $"{chosen.Label}\n{chosen.Detail}\n规则 ID · {chosen.Id:D}{DetailFor(chosen)}"
            : selected.Length > 1
                ? $"已选 {selected.Length} 条规则：\n" + string.Join("\n", selected.Select(rule =>
                    $"· {rule.Label} · {rule.Detail}" +
                    (tunnelStatuses.FirstOrDefault(item => item.Id == rule.Id) is { } state ? $" · {state.StateLabel}" : "")))
            : "";
        if (chosen != null && tunnelBatchResults.TryGetValue(chosen.Id, out string? result))
            detail += $"\n批量/保存结果：{result}";
        TunnelDetail.Text = detail;
        AutomationProperties.SetHelpText(TunnelDetail, detail);
    }

    /// <summary>The live half of a rule's detail, or an explicit "unknown" when there is no contract.</summary>
    private string DetailFor(ForwardRule rule)
    {
        if (tunnelStatsUnavailable) return "\n状态：无只读统计接口，不显示推断值";
        var status = tunnelStatuses.FirstOrDefault(item => item.Id == rule.Id);
        if (status == null) return "\n状态：daemon 未报告这条规则（可能已被移除）";
        string port = status.Listening && status.EffectivePort is { } live
            ? $" · 监听端口 {live}"
            : rule.BindPort == 0 ? " · 绑定端口 0 由系统分配，停止后不显示为监听" : "";
        string traffic = status.State is "stopped" or "error" or "stopping_error"
            ? $"累计 {status.Traffic}"
            : status.Traffic;
        string policy = string.IsNullOrEmpty(status.SavedLabel) ? "" : $"\n恢复策略：{status.SavedLabel}";
        string probe = string.IsNullOrEmpty(status.ProbeLabel) ? "" : $"\n{status.ProbeLabel}";
        return $"\n状态：{status.StateLabel}{port}\n{traffic}{policy}{probe}";
    }

    private void TunnelPaneLoaded(object sender, RoutedEventArgs e) => PaintTunnels();

    private void TunnelSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!paintingTunnels) PaintTunnels();
    }

    /// <summary>Creates a rule for one host, pre-selecting the host the sidebar is showing.</summary>
    private async void CreateTunnel(object sender, RoutedEventArgs e) => await TunnelForm(null, null);

    private async void CreateTunnelForHost(object sender, RoutedEventArgs e)
    {
        var host = (sender as FrameworkElement)?.Tag as HostEntry ?? (HostList.SelectedItem as Item)?.Host;
        await TunnelForm(null, host?.Name);
    }

    private async void EditTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItems.OfType<ForwardRule>().ToArray() is [var chosen]) await TunnelForm(chosen, chosen.Host);
    }

    private async Task TunnelForm(ForwardRule? original, string? hostName)
    {
        if (client is not { } source || tunnelBusy || closeDialog || tunnelBatchWindow != null) return;
        var hosts = inventory?.Hosts.Select(item => item.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray() ?? [];
        if (hosts.Length == 0)
        {
            tunnelNotice = "还没有主机配置，先新增主机再建隧道。";
            PaintTunnels();
            return;
        }
        var host = SelectField("TunnelHost", "主机", hosts.Select(name => new Choice(name, name)).ToArray(),
            original?.Host ?? (hosts.Contains(hostName ?? "") ? hostName : null));
        var direction = SelectField("TunnelDirection", "方向",
            [new("local", "本机转发 -L（本地端口 → 远端目标）"), new("remote", "远端转发 -R（远端端口 → 本地目标）")],
            original?.Direction ?? "local");
        var bind = Field("TunnelBindPort", "绑定端口", original == null ? "" : original.BindPort.ToString(CultureInfo.InvariantCulture));
        bind.PlaceholderText = "留空或 0 由系统分配";
        var targetHost = Field("TunnelTargetHost", "目标主机", original?.TargetHost);
        targetHost.PlaceholderText = "127.0.0.1";
        var targetPort = Field("TunnelTargetPort", "目标端口", original?.TargetPort.ToString(CultureInfo.InvariantCulture));
        var via = SelectField("TunnelVia", "跳板（可选）",
            [new(null, "使用主机自身配置"), .. hosts.Where(name => name != (Selected(host) ?? "")).Select(name => new Choice(name, name))],
            original?.Via);
        var name = Field("TunnelName", "名称（可选）", original?.Name);
        var notice = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Hint() };
        AutomationProperties.SetAutomationId(notice, "TunnelFormNotice");
        tunnelBusy = true;
        PaintTunnels();
        try
        {
            await EditDialog(original == null ? "新建隧道" : $"编辑 {original.Label}", original == null ? "创建" : "保存",
                Form(new TextBlock
                {
                    Text = original == null
                        ? "创建后立即建立 SSH 连接。"
                        : "编辑会先创建新规则，成功后再删除旧规则；创建失败时旧规则保持不变。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, host, direction, bind, targetHost, targetPort, via, name, notice),
                async () =>
                {
                    string alias = Selected(host) ?? throw new ArgumentException("请选择主机");
                    string forward = Selected(direction) ?? "local";
                    string bindText = bind.Text.Trim();
                    int bindPort = bindText.Length == 0 ? 0 : ParsePort(bindText, "绑定端口", allowZero: true);
                    string remote = Required(targetHost);
                    int target = ParsePort(Required(targetPort), "目标端口", allowZero: false);
                    if (forward == "remote" && !LoopbackTarget(remote))
                        throw new ArgumentException("远端转发的目标主机必须是回环地址（127.0.0.1 或 ::1）");
                    string? jump = Selected(via);
                    var created = await source.AddForward(
                        new ForwardRequest(Guid.NewGuid(), alias, forward, bindPort, remote, target,
                            string.IsNullOrWhiteSpace(name.Text) ? null : name.Text.Trim()), jump, CancellationToken.None);
                    tunnelNotice = $"已创建 {created.Arrow}";
                    if (original != null && original.Id != created.Id)
                    {
                        try
                        {
                            await source.RemoveForward(original.Id, CancellationToken.None);
                            tunnelNotice = $"已替换 {original.Label}：新规则已建立，旧规则已删除";
                        }
                        catch (Exception error)
                        {
                            tunnelNotice = $"新规则已建立，但删除旧规则失败 · {SharedCoreModel.ErrorText(error)}。两条规则同时存在，请手动删除 {original.Label}。";
                        }
                    }
                    await ReloadTunnelData(source);
                }, CancellationToken.None);
        }
        catch (Exception error) when (error is HttpRequestException or InvalidOperationException or ArgumentException or IOException)
        {
            tunnelNotice = error.Message;
        }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
        }
    }

    /// <summary>Runs one lifecycle request and re-reads the list and live state.</summary>
    private async Task RunTunnel(string action, Func<DaemonClient, CancellationToken, Task> operation)
    {
        if (client is not { } source || tunnelBusy) return;
        tunnelBusy = true;
        PaintTunnels();
        try
        {
            await operation(source, CancellationToken.None);
            await ReloadTunnelData(source);
            tunnelNotice = $"已请求{action}";
        }
        catch (Exception ex) { tunnelNotice = $"{action}失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
        }
    }

    private async void StartTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItems.OfType<ForwardRule>().ToArray() is not [var chosen]) return;
        await RunTunnel($"启动 {chosen.Label}", async (source, ct) => await source.StartForward(chosen.Id, ct));
    }

    private async void StopTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItems.OfType<ForwardRule>().ToArray() is not [var chosen]) return;
        await RunTunnel($"停止 {chosen.Label}", async (source, ct) => await source.StopForward(chosen.Id, ct));
    }

    private async void DeleteTunnel(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || tunnelBusy || TunnelList.SelectedItems.OfType<ForwardRule>().ToArray() is not [var chosen]) return;
        tunnelBusy = true;
        PaintTunnels();
        try
        {
            await ConfirmManagement($"删除隧道 {chosen.Label}？", "删除",
                $"{chosen.Detail}\n删除会关闭这条转发。使用它的本地连接会中断。",
                async () =>
                {
                    await source.RemoveForward(chosen.Id, CancellationToken.None);
                    tunnelNotice = $"已删除 {chosen.Label}";
                    tunnelBatchResults.Remove(chosen.Id);
                    await ReloadTunnelData(source);
                }, CancellationToken.None);
        }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
        }
    }

    private void SelectAllTunnels(object sender, RoutedEventArgs e)
    {
        if (tunnelBusy) return;
        paintingTunnels = true;
        try
        {
            foreach (var rule in TunnelList.Items.OfType<ForwardRule>())
                if (!TunnelList.SelectedItems.Contains(rule)) TunnelList.SelectedItems.Add(rule);
        }
        finally { paintingTunnels = false; }
        PaintTunnels();
    }

    private void ClearTunnelSelection(object sender, RoutedEventArgs e)
    {
        if (tunnelBusy) return;
        paintingTunnels = true;
        try { TunnelList.SelectedItems.Clear(); }
        finally { paintingTunnels = false; }
        PaintTunnels();
    }

    private static string TunnelActionLabel(string action) => action switch
    {
        "start" => "启动", "stop" => "停止", "restart" => "重启", "probe" => "检测目标", "remove" => "删除", _ => action
    };

    private async void TunnelBatchAction(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || tunnelBusy || !source.Supports("forwards.control") ||
            sender is not FrameworkElement { Tag: string action }) return;
        var selected = TunnelList.SelectedItems.OfType<ForwardRule>().ToArray();
        if (selected.Length == 0) { tunnelBatchNotice = "请先选择至少一条规则"; PaintTunnels(); return; }
        tunnelBusy = true;
        tunnelBatchNotice = null;
        foreach (var rule in selected) tunnelBatchResults.Remove(rule.Id);
        PaintTunnels();
        try
        {
            var report = await source.ForwardControl(action, selected.Select(rule => rule.Id).ToArray(), CancellationToken.None);
            if (closed || client != source) return;
            foreach (var rule in selected) tunnelBatchResults[rule.Id] = "结果待确认";
            foreach (var row in report.Results) tunnelBatchResults[row.Id] = row.Outcome;
            int failed = report.Results.Count(row => row.Error != null);
            tunnelBatchNotice = $"批量{TunnelActionLabel(action)}：{report.Results.Length} 条" +
                (failed > 0 ? $" · 失败 {failed} 条（详情见所选规则）" : " · 操作已确认（目标探测以逐条结果为准）");
            tunnelNotice = tunnelBatchNotice;
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) tunnelBatchNotice = "批量操作结果待确认；不会自动重发，请刷新核对规则状态。";
        }
        catch (Exception ex) { if (!closed) tunnelBatchNotice = $"批量操作失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            tunnelBusy = false;
            if (!closed)
            {
                try { await ReloadTunnelData(source); }
                catch (Exception ex) { tunnelBatchNotice = $"操作后刷新失败 · {SharedCoreModel.ErrorText(ex)}"; }
                PaintTunnels();
            }
        }
    }

    private async void SaveCurrentTunnel(object sender, RoutedEventArgs e) => await SaveDisplayedTunnel(autoStart: false);

    private async void SaveTunnelAutoStart(object sender, RoutedEventArgs e) => await SaveDisplayedTunnel(autoStart: true);

    private async Task SaveDisplayedTunnel(bool autoStart)
    {
        if (client is not { } source || tunnelBusy || !source.Supports("forwards.control.save_current") ||
            TunnelList.SelectedItems.OfType<ForwardRule>().ToArray() is not [var rule]) return;
        tunnelBusy = true;
        tunnelBatchNotice = null;
        tunnelBatchResults.Remove(rule.Id);
        PaintTunnels();
        try
        {
            var report = await source.SaveCurrentForward(rule, autoStart, CancellationToken.None);
            if (closed || client != source) return;
            bool confirmed = report.Rule == rule && report.AutoStart == autoStart;
            tunnelBatchResults[rule.Id] = confirmed
                ? (autoStart ? "已保存规则（启动后随服务恢复）" : "已保存规则（启用时曾运行则重启恢复）")
                : "保存回复与显示的规则不一致，结果待确认；请刷新核对";
            tunnelBatchNotice = tunnelBatchResults[rule.Id];
            tunnelNotice = tunnelBatchNotice;
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) tunnelBatchNotice = "保存规则结果待确认；不会自动重发，请刷新核对是否已保存。";
        }
        catch (Exception ex)
        {
            if (!closed) tunnelBatchNotice = $"保存规则失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            tunnelBusy = false;
            if (!closed)
            {
                try { await ReloadTunnelData(source); }
                catch (Exception ex) { tunnelBatchNotice = $"保存后刷新失败 · {SharedCoreModel.ErrorText(ex)}"; }
                PaintTunnels();
            }
        }
    }

    private static int ParsePort(string text, string label, bool allowZero)
    {
        if (!int.TryParse(text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out int port) ||
            port < 0 || port > 65535 || (!allowZero && port == 0))
            throw new ArgumentException($"{label}须为 {(allowZero ? "0" : "1")} 到 65535 的整数");
        return port;
    }

    private static bool LoopbackTarget(string host) =>
        host is "127.0.0.1" or "::1" or "localhost" || host.StartsWith("127.", StringComparison.Ordinal);
}
