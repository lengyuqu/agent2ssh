using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW01 / F39 port forwards. The daemon's `/forwards` routes expose the rules and their
/// lifecycle, but not a rule's live state or counters: `forward_stats` is a desktop-only
/// command with no HTTP route. So this page never derives "listening", an effective port or a
/// byte count from the rule's existence — it says the counters are unavailable instead.
/// </summary>
public sealed partial class MainWindow
{
    private const int TunnelPaneIndex = 2;

    private ForwardRule[] tunnels = [];
    private ForwardStatus[] tunnelStatuses = [];
    private bool tunnelBusy, tunnelsUnavailable, tunnelStatsUnavailable;
    private string? tunnelNotice;
    private int tunnelRead;

    private bool TunnelCapable => client != null && !tunnelsUnavailable;

    private void ResetTunnels()
    {
        tunnels = [];
        tunnelStatuses = [];
        tunnelBusy = false;
        tunnelsUnavailable = false;
        tunnelStatsUnavailable = false;
        tunnelNotice = null;
        tunnelRead++;
        if (closed) return;
        TunnelList.ItemsSource = null;
        PaintTunnels();
    }

    private void ShowTunnels(object sender, RoutedEventArgs e)
    {
        ReviewTabs.SelectedIndex = TunnelPaneIndex;
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (client is { } source) _ = LoadTunnels(source);
    }

    /// <summary>Reads the rule list. A daemon without `/forwards` hides the page rather than failing on click.</summary>
    private async Task LoadTunnels(DaemonClient source)
    {
        int request = ++tunnelRead;
        try
        {
            var loaded = await source.Forwards(CancellationToken.None);
            if (closed || client != source || request != tunnelRead) return;
            tunnelsUnavailable = false;
            tunnels = loaded;
            tunnelNotice = null;
            // The live counters are a separate capability. When it is missing the page says so;
            // it never derives a state or a byte count from the rule's presence.
            if (source.Supports("forwards.stats"))
            {
                try
                {
                    tunnelStatuses = await source.ForwardStats(CancellationToken.None);
                    tunnelStatsUnavailable = false;
                }
                catch (Exception) when (!closed && client == source)
                {
                    tunnelStatuses = [];
                    tunnelStatsUnavailable = true;
                }
            }
            else
            {
                tunnelStatuses = [];
                tunnelStatsUnavailable = true;
            }
        }
        catch (HttpRequestException ex) when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            if (closed || client != source || request != tunnelRead) return;
            tunnelsUnavailable = true;
            tunnels = [];
            tunnelNotice = "当前 daemon 没有隧道接口";
        }
        catch (Exception ex)
        {
            if (closed || client != source || request != tunnelRead) return;
            tunnelNotice = $"读取隧道失败 · {ex.Message}";
        }
        finally
        {
            if (!closed && client == source && request == tunnelRead) PaintTunnels();
        }
    }

    private void PaintTunnels()
    {
        if (TunnelList == null) return;
        if (TunnelList.ItemsSource is not ForwardRule[] current || !current.SequenceEqual(tunnels))
        {
            var selected = (TunnelList.SelectedItem as ForwardRule)?.Id;
            TunnelList.ItemsSource = tunnels.OrderBy(item => item.Host).ThenBy(item => item.BindPort).ToArray();
            if (selected is { } id) TunnelList.SelectedItem = tunnels.FirstOrDefault(item => item.Id == id);
        }
        bool ready = client != null && !tunnelBusy && !tunnelsUnavailable;
        TunnelCreate.IsEnabled = ready;
        var chosen = TunnelList.SelectedItem as ForwardRule;
        TunnelStart.IsEnabled = ready && chosen != null;
        TunnelStop.IsEnabled = ready && chosen != null;
        TunnelEdit.IsEnabled = ready && chosen != null;
        TunnelDelete.IsEnabled = ready && chosen != null;
        TunnelStatus.Text = tunnelNotice ?? (tunnelsUnavailable ? "当前 daemon 没有隧道接口" :
            tunnels.Length == 0 ? "暂无隧道。在主机行右键「新建隧道…」创建一条。" : $"{tunnels.Length} 条隧道规则");
        TunnelStats.Text = tunnels.Length == 0 ? "" : tunnelStatsUnavailable
            ? "连接数与流量：当前 daemon 未提供只读统计接口，因此不显示推断值。"
            : "连接数与流量来自 /forwards/stats；绑定端口只在该隧道实际监听时显示。";
        string detail = chosen == null ? "" :
            $"{chosen.Label}\n{chosen.Detail}\n规则 ID · {chosen.Id:D}{DetailFor(chosen)}";
        TunnelDetail.Text = detail;
        // A TextBlock text is not its automation Name; publish it as help text too.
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
        // A stopped rule keeps its historical counters, so label them: otherwise the line reads
        // as "there is one live connection right now".
        string traffic = status.State is "stopped" or "error" or "stopping_error"
            ? $"累计 {status.Traffic}"
            : status.Traffic;
        return $"\n状态：{status.StateLabel}{port}\n{traffic}";
    }

    private void TunnelPaneLoaded(object sender, RoutedEventArgs e) => PaintTunnels();

    private void TunnelSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintTunnels();

    /// <summary>Creates a rule for one host, pre-selecting the host the sidebar is showing.</summary>
    private async void CreateTunnel(object sender, RoutedEventArgs e) => await TunnelForm(null, null);

    private async void CreateTunnelForHost(object sender, RoutedEventArgs e)
    {
        var host = (sender as FrameworkElement)?.Tag as HostEntry ?? (HostList.SelectedItem as Item)?.Host;
        await TunnelForm(null, host?.Name);
    }

    private async void EditTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItem is ForwardRule chosen) await TunnelForm(chosen, chosen.Host);
    }

    /// <summary>
    /// The form. A new rule is created before an old one is removed, because there is no atomic
    /// replace: a failed create leaves the old rule untouched, and a failed delete after a
    /// successful create is reported as exactly that rather than as a clean swap.
    /// </summary>
    private async Task TunnelForm(ForwardRule? original, string? hostName)
    {
        if (client is not { } source || tunnelBusy || closeDialog) return;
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
                        ? "创建后立即建立 SSH 连接。daemon 不报告隧道的连接数与流量。"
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
                            // The new rule exists, so this is not a clean swap. Say which half failed.
                            tunnelNotice = $"新规则已建立，但删除旧规则失败 · {error.Message}。两条规则同时存在，请手动删除 {original.Label}。";
                        }
                    }
                    tunnels = await source.Forwards(CancellationToken.None);
                }, CancellationToken.None);
        }
        catch (Exception error) when (error is HttpRequestException or InvalidOperationException or ArgumentException)
        {
            // A refusal from the form or the daemon keeps the old rule: nothing was removed yet.
            tunnelNotice = error.Message;
        }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
        }
    }

    /// <summary>Runs one lifecycle request and re-reads the list, so the page shows what the daemon reports.</summary>
    private async Task RunTunnel(string action, Func<DaemonClient, CancellationToken, Task> operation)
    {
        if (client is not { } source || tunnelBusy) return;
        tunnelBusy = true;
        PaintTunnels();
        try
        {
            await operation(source, CancellationToken.None);
            tunnels = await source.Forwards(CancellationToken.None);
            tunnelNotice = $"已请求{action}";
        }
        catch (Exception ex) { tunnelNotice = $"{action}失败 · {ex.Message}"; }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
        }
    }

    private async void StartTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItem is not ForwardRule chosen) return;
        await RunTunnel($"启动 {chosen.Label}", async (source, ct) => await source.StartForward(chosen.Id, ct));
    }

    private async void StopTunnel(object sender, RoutedEventArgs e)
    {
        if (TunnelList.SelectedItem is not ForwardRule chosen) return;
        await RunTunnel($"停止 {chosen.Label}", async (source, ct) => await source.StopForward(chosen.Id, ct));
    }

    private async void DeleteTunnel(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || tunnelBusy || TunnelList.SelectedItem is not ForwardRule chosen) return;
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
                    tunnels = await source.Forwards(CancellationToken.None);
                }, CancellationToken.None);
        }
        finally
        {
            tunnelBusy = false;
            if (!closed) PaintTunnels();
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
