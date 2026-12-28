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

    private TunnelPageSnapshot? tunnelSnapshot;
    private TopologyEndpointScope? tunnelTopologyScope;
    private ForwardRule[] tunnels => tunnelSnapshot?.Rules ?? [];
    private ForwardStatus[] tunnelStatuses => tunnelSnapshot?.Statuses ?? [];
    private bool tunnelBusy, tunnelsUnavailable, tunnelSnapshotUnknown = true, paintingTunnels;
    private string? tunnelNotice, tunnelBatchNotice, tunnelHostNotice, tunnelHostFilter;
    private string[]? tunnelAliases;
    private int tunnelHostRequest;
    private bool tunnelHostFilterVerified = true;
    private readonly Dictionary<Guid, string> tunnelBatchResults = new();
    private int tunnelRead;
    private TunnelBatchWindow? tunnelBatchWindow;

    private bool TunnelCapable => client != null && !tunnelsUnavailable;

    private void ResetTunnels()
    {
        tunnelSnapshot = null;
        tunnelTopologyScope = null;
        tunnelBusy = false;
        tunnelsUnavailable = false;
        tunnelSnapshotUnknown = true;
        paintingTunnels = false;
        tunnelNotice = null;
        tunnelBatchNotice = null;
        tunnelBatchResults.Clear();
        tunnelHostNotice = null;
        tunnelHostFilter = null;
        tunnelHostFilterVerified = true;
        tunnelAliases = null;
        tunnelHostRequest++;
        tunnelRead++;
        if (closed) return;
        TunnelList.ItemsSource = null;
        PaintTunnels();
    }

    private void ShowTunnels(object sender, RoutedEventArgs e) => ShowTunnelPage();

    private void ShowTunnelPage(bool refresh = true)
    {
        ReviewTabs.SelectedIndex = TunnelPaneIndex;
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (refresh && client is { } source) _ = LoadTunnels(source);
    }

    /// <summary>Opens the local tunnel list scoped to an exact configured alias.</summary>
    internal async void OpenTunnelsForHost(HostEntry host)
    {
        if (closed || exiting || tunnelBusy) return;
        ApplyTunnelHostFilter(host.Name, verified: false);
        tunnelHostNotice = "正在核对主机快照…";
        ShowTunnelPage();
        PaintTunnels();
        if (client is not { } source)
        {
            tunnelHostNotice = "主机快照未知，请刷新后重试。";
            PaintTunnels();
            return;
        }
        int request = tunnelHostRequest;
        bool IsCurrent() => !closed && !exiting && client == source && request == tunnelHostRequest;
        try
        {
            var current = await source.ReadTunnelPage(CancellationToken.None);
            if (!IsCurrent()) return;
            var matched = current.Hosts?.FirstOrDefault(item => item.Name == host.Name);
            if (current.Hosts == null)
                tunnelHostNotice = "主机快照未知，请刷新后重试。";
            else if (matched == null)
                tunnelHostNotice = $"主机「{host.Name}」已缺失，请刷新主机目录。";
            else if (host.ChangesConnection(matched))
                tunnelHostNotice = $"主机「{host.Name}」的定义已变化，请刷新后重新选择。";
            else
            {
                tunnelHostFilterVerified = true;
                tunnelHostNotice = null;
            }
        }
        catch (Exception error)
        {
            if (!IsCurrent()) return;
            tunnelHostNotice = $"无法核对主机快照 · {SharedCoreModel.ErrorText(error)}";
        }
        PaintTunnels();
    }

    private bool TunnelNavigationCurrent(DaemonClient source, int request) =>
        !closed && !exiting && !tunnelBusy && client == source && request == tunnelHostRequest &&
        ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == TunnelPaneIndex;

    internal async void LocateTunnelHost(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || tunnelBusy || SelectedTunnels() is not [var chosen]) return;
        if (tunnelSnapshot is not { } displayed || tunnelSnapshotUnknown)
        {
            tunnelHostNotice = "主机快照未知，请刷新后再定位。";
            PaintTunnels();
            return;
        }
        if (batchMode)
        {
            tunnelHostNotice = "请先退出主机多选，再定位主机。";
            PaintTunnels();
            return;
        }
        int request = ++tunnelHostRequest;
        try
        {
            var current = await source.ReadTunnelPage(CancellationToken.None, displayed.Instance);
            if (!TunnelNavigationCurrent(source, request)) return;
            if (!TunnelFilterModel.MatchesSelection([chosen], SelectedTunnels()))
                tunnelHostNotice = "选中的隧道已变化，请重新选择后再定位。";
            else if (tunnelSnapshotUnknown || batchMode || inventory == null)
                tunnelHostNotice = "主机或隧道选择状态未知，请刷新后再定位。";
            else
            {
                tunnelHostNotice = TunnelFilterModel.LocateHost(displayed, current, chosen, out var host);
                if (host != null)
                {
                    inventory = inventory with { Hosts = current.Hosts! };
                    LocatePaletteHost(host);
                    tunnelHostNotice = $"已在侧栏定位「{host.Name}」";
                }
            }
        }
        catch (Exception error)
        {
            if (!TunnelNavigationCurrent(source, request)) return;
            tunnelHostNotice = $"无法核对主机快照 · {SharedCoreModel.ErrorText(error)}";
        }
        PaintTunnels();
    }

    internal void TunnelHostFilterChanged(object sender, SelectionChangedEventArgs e)
    {
        if (paintingTunnels || tunnelBusy || TunnelHostFilter.SelectedItem is not ComboBoxItem item) return;
        ApplyTunnelHostFilter(item.Tag as string);
    }

    internal void ClearTunnelHostFilter(object sender, RoutedEventArgs e)
    {
        if (!tunnelBusy) ApplyTunnelHostFilter(null);
    }

    private void ApplyTunnelHostFilter(string? alias, bool verified = true)
    {
        ResetTopologyTunnelScope();
        tunnelHostRequest++;
        tunnelHostFilter = alias;
        tunnelHostFilterVerified = verified;
        tunnelHostNotice = null;
        tunnelBatchNotice = null;
        PaintTunnels();
    }

    private void OpenTopologyTunnelScope(TopologyEndpointScope scope, TunnelPageSnapshot page)
    {
        tunnelRead++;
        tunnelHostRequest++;
        tunnelTopologyScope = scope;
        tunnelSnapshot = page;
        tunnelSnapshotUnknown = tunnelsUnavailable = false;
        tunnelNotice = tunnelHostNotice = tunnelBatchNotice = null;
        ClearTunnelSelection(this, new RoutedEventArgs());
        ShowTunnelPage(refresh: false);
    }

    private void ResetTopologyTunnelScope()
    {
        if (tunnelTopologyScope == null) return;
        tunnelTopologyScope = null;
        tunnelHostRequest++;
        paintingTunnels = true;
        try { TunnelList.SelectedItems.Clear(); }
        finally { paintingTunnels = false; }
    }

    internal void ClearTunnelTopologyScope(object sender, RoutedEventArgs e)
    {
        if (tunnelBusy || tunnelTopologyScope == null) return;
        ResetTopologyTunnelScope();
        tunnelHostNotice = tunnelHostFilterVerified ? null : "原主机筛选尚未核对，请重新选择主机。";
        tunnelBatchNotice = null;
        PaintTunnels();
        if (tunnelSnapshotUnknown && client is { } source) _ = LoadTunnels(source);
    }

    private bool TunnelScopeVerified => tunnelTopologyScope is { } scope
        ? !tunnelSnapshotUnknown && scope.Matches(tunnelSnapshot?.Instance, tunnels)
        : tunnelHostFilterVerified;

    private ForwardRule[] VisibleTunnels(TunnelPageSnapshot? page)
    {
        var rules = page?.Rules ?? [];
        return tunnelTopologyScope is { } scope ? scope.Visible(page?.Instance, rules)
            : TunnelFilterModel.Visible(rules, tunnelHostFilter);
    }

    private ForwardRule[] VisibleTunnels() => tunnelTopologyScope != null && tunnelSnapshotUnknown
        ? [] : VisibleTunnels(tunnelSnapshot);

    private ForwardRule[] SelectedTunnels() => TunnelList.SelectedItems.OfType<ForwardRule>().ToArray();

    internal void CreateTunnelBatch(object sender, RoutedEventArgs e) => OpenTunnelBatchEditor();

    internal void OpenTunnelBatchEditor()
    {
        if (closed || exiting) return;
        ShowTunnelPage();
        if (tunnelBatchWindow is { } existing)
        {
            existing.Activate();
            return;
        }
        if (client is not { } source || tunnelBusy || !TunnelScopeVerified || closeDialog || editDialogOpen || gateDialog != null) return;
        var editor = new TunnelBatchWindow(source,
            (tunnelTopologyScope == null ? tunnelHostFilter : null) ?? (HostList.SelectedItem as Item)?.Host?.Name,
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
            tunnelSnapshot = null;
            tunnelSnapshotUnknown = true;
            tunnelNotice = "当前 daemon 没有隧道接口";
        }
        catch (Exception ex)
        {
            if (closed || client != source || request != tunnelRead) return;
            tunnelSnapshotUnknown = true;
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
        var snapshot = await source.ReadTunnelPage(CancellationToken.None, tunnelTopologyScope?.Instance);
        if (closed || client != source || request != tunnelRead) return false;
        if (tunnelSnapshot?.Instance != snapshot.Instance)
        {
            paintingTunnels = true;
            try { TunnelList.SelectedItems.Clear(); }
            finally { paintingTunnels = false; }
            tunnelBatchResults.Clear();
        }
        tunnelSnapshot = snapshot;
        tunnelSnapshotUnknown = false;
        return true;
    }

    internal void TunnelRowChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue || args.Item is not ForwardRule rule) return;
        AutomationProperties.SetAutomationId(args.ItemContainer, $"TunnelRule-{rule.Id:D}");
        AutomationProperties.SetName(args.ItemContainer, $"{rule.Label} · {rule.Detail}");
    }

    private void PaintTunnels()
    {
        if (TunnelList == null || TunnelStatus == null || paintingTunnels) return;
        paintingTunnels = true;
        try
        {
            PaintTunnelHostFilter();
            var visible = VisibleTunnels();
            if (TunnelList.ItemsSource is not ForwardRule[] current || !current.SequenceEqual(visible))
            {
                var ids = SelectedTunnels().Select(item => item.Id).ToArray();
                TunnelList.ItemsSource = visible;
                foreach (var rule in TunnelFilterModel.RestoreSelection(visible, ids))
                    TunnelList.SelectedItems.Add(rule);
            }
        }
        finally { paintingTunnels = false; }
        bool ready = client != null && !tunnelBusy && TunnelScopeVerified && tunnelBatchWindow == null && !tunnelsUnavailable;
        bool canAct = ready && !tunnelSnapshotUnknown && tunnelSnapshot?.Instance != null;
        var selected = SelectedTunnels();
        var chosen = selected.Length == 1 ? selected[0] : null;
        int visibleCount = TunnelList.Items.Count;
        var scope = tunnelTopologyScope;
        TunnelHostFilter.IsEnabled = !tunnelBusy && scope == null;
        TunnelClearHostFilter.IsEnabled = !tunnelBusy && scope == null && tunnelHostFilter != null;
        TunnelTopologyScopePanel.Visibility = scope == null ? Visibility.Collapsed : Visibility.Visible;
        TunnelClearTopologyScope.IsEnabled = !tunnelBusy && scope != null;
        TunnelTopologyScope.Text = scope == null ? "" : TunnelScopeVerified
            ? $"目标端点 {scope.Node.Key} · 匹配 {visibleCount} 条规则"
            : $"目标端点 {scope.Node.Key} · 关联规则或服务实例已失效，请从拓扑重新选择或清除端点筛选。";
        AutomationProperties.SetHelpText(TunnelTopologyScope, TunnelTopologyScope.Text);
        TunnelFilterCount.Text = $"可见 {visibleCount} / 共 {tunnels.Length} 条";
        TunnelList.IsEnabled = !tunnelBusy;
        TunnelLocateHost.IsEnabled = !tunnelBusy && TunnelScopeVerified && chosen != null;
        TunnelNotice.Text = tunnelHostNotice ?? (ready && !canAct && visibleCount > 0
            ? "隧道快照或本机服务实例未知，请刷新后再操作。" : "");
        AutomationProperties.SetHelpText(TunnelNotice, TunnelNotice.Text);
        AutomationProperties.SetHelpText(TunnelFilterCount, TunnelFilterCount.Text);
        TunnelCreate.IsEnabled = ready;
        TunnelCreateBatch.IsEnabled = ready || tunnelBatchWindow != null;
        TunnelStart.IsEnabled = canAct && chosen != null;
        TunnelStop.IsEnabled = canAct && chosen != null;
        TunnelEdit.IsEnabled = canAct && chosen != null;
        TunnelDelete.IsEnabled = canAct && chosen != null;
        bool control = canAct && Supports("forwards.control");
        TunnelBatchButton.IsEnabled = control;
        TunnelSelectAll.IsEnabled = ready && visibleCount > 0;
        TunnelSelectNone.IsEnabled = ready && selected.Length > 0;
        foreach (var item in new[] { TunnelBatchStart, TunnelBatchStop, TunnelBatchRestart, TunnelBatchProbe })
            item.IsEnabled = control && selected.Length > 0;
        bool canSave = Supports("forwards.control.save_current");
        TunnelSaveCurrent.Visibility = canSave ? Visibility.Visible : Visibility.Collapsed;
        TunnelSaveAutoStart.Visibility = canSave ? Visibility.Visible : Visibility.Collapsed;
        var chosenStatus = chosen == null ? null : tunnelStatuses.FirstOrDefault(item => item.Id == chosen.Id);
        bool stopped = chosenStatus?.State is "stopped" or "error" or "stopping_error";
        TunnelSaveCurrent.IsEnabled = canSave && canAct && chosen != null && stopped;
        TunnelSaveAutoStart.IsEnabled = canSave && canAct && chosen != null && stopped;
        TunnelStatus.Text = tunnelNotice ?? (tunnelsUnavailable ? "当前 daemon 没有隧道接口" :
            tunnels.Length == 0 ? "暂无隧道。可以新建单条或批量创建。" :
            visibleCount == 0 ? "当前筛选没有隧道规则。" :
            selected.Length > 0 ? $"已选 {selected.Length} 条" : "");
        AutomationProperties.SetHelpText(TunnelStatus, TunnelStatus.Text);
        TunnelBatchNotice.Text = tunnelBatchNotice ?? "";
        AutomationProperties.SetHelpText(TunnelBatchNotice, TunnelBatchNotice.Text);
        TunnelStats.Text = tunnels.Length == 0 ? "" : tunnelSnapshot?.Statuses == null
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

    private void PaintTunnelHostFilter()
    {
        var aliases = TunnelFilterModel.Aliases(tunnels, tunnelSnapshot?.Hosts, tunnelHostFilter);
        if (tunnelAliases == null || !tunnelAliases.SequenceEqual(aliases))
        {
            tunnelAliases = aliases;
            TunnelHostFilter.Items.Clear();
            void AddOption(string? alias)
            {
                var item = new ComboBoxItem { Content = alias ?? "全部主机", Tag = alias };
                AutomationProperties.SetAutomationId(item, alias == null ? "TunnelHostFilterAll" : $"TunnelHostFilter:{alias}");
                TunnelHostFilter.Items.Add(item);
            }
            AddOption(null);
            foreach (var alias in aliases) AddOption(alias);
        }
        TunnelHostFilter.SelectedIndex = tunnelHostFilter == null ? 0 : Array.IndexOf(aliases, tunnelHostFilter) + 1;
    }

    /// <summary>The live half of a rule's detail, or an explicit "unknown" when there is no contract.</summary>
    private string DetailFor(ForwardRule rule)
    {
        if (tunnelSnapshot?.Statuses == null) return "\n状态：无只读统计接口，不显示推断值";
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

    internal void TunnelPaneLoaded(object sender, RoutedEventArgs e) => PaintTunnels();

    internal void TunnelSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!paintingTunnels) PaintTunnels();
    }

    /// <summary>Creates a rule for one host, pre-selecting the host the sidebar is showing.</summary>
    internal async void CreateTunnel(object sender, RoutedEventArgs e) =>
        await TunnelForm(null, tunnelTopologyScope == null ? tunnelHostFilter : null);

    private async void CreateTunnelForHost(object sender, RoutedEventArgs e)
    {
        var host = (sender as FrameworkElement)?.Tag as HostEntry ?? (HostList.SelectedItem as Item)?.Host;
        await TunnelForm(null, host?.Name);
    }

    internal async void EditTunnel(object sender, RoutedEventArgs e)
    {
        if (SelectedTunnels() is [var chosen]) await TunnelForm(chosen, chosen.Host);
    }

    private async Task TunnelForm(ForwardRule? original, string? hostName)
    {
        if (client is not { } source || tunnelBusy || closeDialog || editDialogOpen || tunnelBatchWindow != null) return;
        var instance = original == null ? null : SelectedTunnelInstance(source, [original]);
        if (original != null && instance == null) return;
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
            if (original != null) await VerifyTunnelSelection(source, instance!.Value, [original]);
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
                    if (original != null) await VerifyTunnelSelection(source, instance!.Value, [original]);
                    var created = await source.AddForward(
                        new ForwardRequest(Guid.NewGuid(), alias, forward, bindPort, remote, target,
                            string.IsNullOrWhiteSpace(name.Text) ? null : name.Text.Trim()), jump, CancellationToken.None, instance);
                    tunnelNotice = $"已创建 {created.Arrow}";
                    if (original != null && original.Id != created.Id)
                    {
                        try
                        {
                            await VerifyTunnelSelection(source, instance!.Value, [original]);
                            await source.RemoveForward(original.Id, CancellationToken.None, instance);
                            tunnelNotice = $"已替换 {original.Label}：新规则已建立，旧规则已删除";
                        }
                        catch (Exception error)
                        {
                            tunnelNotice = $"新规则已建立；请刷新核对旧规则「{original.Label}」· {SharedCoreModel.ErrorText(error)}";
                        }
                    }
                    await RefreshTunnelAfterAction(source);
                }, CancellationToken.None);
        }
        catch (Exception error) when (error is HttpRequestException or InvalidOperationException or ArgumentException or IOException)
        {
            if (client == source) tunnelNotice = error.Message;
        }
        finally
        {
            if (!closed && client == source)
            {
                tunnelBusy = false;
                PaintTunnels();
            }
        }
    }

    private Guid? SelectedTunnelInstance(DaemonClient source, ForwardRule[] selected)
    {
        if (!closed && client == source && TunnelScopeVerified && !tunnelSnapshotUnknown && tunnelSnapshot?.Instance is { } instance &&
            TunnelFilterModel.ContainsDefinitions(VisibleTunnels(), selected)) return instance;
        tunnelNotice = "可见规则或本机服务已变化，请刷新后重新选择。";
        PaintTunnels();
        return null;
    }

    private static DaemonApiException TunnelSelectionChangedError() =>
        new("可见规则或本机服务已变化，请刷新后重新选择。", System.Net.HttpStatusCode.Conflict);

    private async Task VerifyTunnelSelection(DaemonClient source, Guid instance, ForwardRule[] expected)
    {
        bool SelectionMatches() => !closed && !exiting && client == source && TunnelScopeVerified && !tunnelSnapshotUnknown &&
            tunnelSnapshot?.Instance == instance && TunnelFilterModel.MatchesSelection(expected, SelectedTunnels()) &&
            TunnelFilterModel.ContainsDefinitions(VisibleTunnels(), expected);
        if (!SelectionMatches()) throw TunnelSelectionChangedError();
        var ct = DaemonClient.DialogCancellation.Value;
        var current = await source.ReadTunnelPage(ct, instance, includeContext: false);
        if (!SelectionMatches() ||
            !TunnelFilterModel.ContainsDefinitions(VisibleTunnels(current), expected))
            throw TunnelSelectionChangedError();
    }

    private async Task RefreshTunnelAfterAction(DaemonClient source)
    {
        if (closed || client != source) return;
        try { await ReloadTunnelData(source); }
        catch (Exception error)
        {
            if (closed || client != source) return;
            tunnelSnapshotUnknown = true;
            tunnelNotice = $"{tunnelNotice} · 刷新失败：{SharedCoreModel.ErrorText(error)}";
        }
    }

    /// <summary>Binds the visible selection before confirmation and again immediately before sending.</summary>
    private async Task RunTunnelSelection(string label, ForwardRule[] selected,
        Func<DaemonClient, Guid, Task> apply, string? confirm = null)
    {
        if (client is not { } source || tunnelBusy || editDialogOpen || closeDialog || tunnelBatchWindow != null ||
            SelectedTunnelInstance(source, selected) is not { } instance) return;
        tunnelBusy = true;
        tunnelNotice = null;
        tunnelBatchNotice = null;
        tunnelHostNotice = null;
        foreach (var rule in selected) tunnelBatchResults.Remove(rule.Id);
        PaintTunnels();
        try
        {
            async Task Apply()
            {
                await VerifyTunnelSelection(source, instance, selected);
                await apply(source, instance);
            }

            if (confirm == null) await Apply();
            else
            {
                await VerifyTunnelSelection(source, instance, selected);
                await ConfirmManagement($"{label}？", "确认", confirm, Apply, CancellationToken.None);
            }
        }
        catch (ManagementResultUnknownException)
        {
            if (client == source) tunnelNotice = $"{label}结果待确认；请刷新核对规则状态。";
        }
        catch (Exception error)
        {
            if (client == source) tunnelNotice = $"{label}失败 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            if (!closed && client == source)
            {
                await RefreshTunnelAfterAction(source);
                if (!closed && client == source)
                {
                    tunnelBusy = false;
                    PaintTunnels();
                }
            }
        }
    }

    internal async void StartTunnel(object sender, RoutedEventArgs e)
    {
        if (SelectedTunnels() is not [var chosen]) return;
        await RunTunnelSelection($"启动 {chosen.Label}", [chosen], async (source, instance) =>
        {
            await source.StartForward(chosen.Id, CancellationToken.None, instance);
            if (client == source) tunnelNotice = $"已启动 {chosen.Label}";
        });
    }

    internal async void StopTunnel(object sender, RoutedEventArgs e)
    {
        if (SelectedTunnels() is not [var chosen]) return;
        await RunTunnelSelection($"停止 {chosen.Label}", [chosen], async (source, instance) =>
        {
            await source.StopForward(chosen.Id, CancellationToken.None, instance);
            if (client == source) tunnelNotice = $"已停止 {chosen.Label}";
        });
    }

    internal async void DeleteTunnel(object sender, RoutedEventArgs e)
    {
        if (SelectedTunnels() is not [var chosen]) return;
        await RunTunnelSelection($"删除隧道 {chosen.Label}", [chosen], async (source, instance) =>
        {
            await source.RemoveForward(chosen.Id, CancellationToken.None, instance);
            if (client == source) tunnelNotice = $"已删除 {chosen.Label}";
        }, $"{chosen.Detail}\n删除会关闭这条转发。使用它的本地连接会中断。");
    }

    internal void SelectAllTunnels(object sender, RoutedEventArgs e)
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

    internal void ClearTunnelSelection(object sender, RoutedEventArgs e)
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

    internal async void TunnelBatchAction(object sender, RoutedEventArgs e)
    {
        if (!Supports("forwards.control") || sender is not FrameworkElement { Tag: string action }) return;
        var selected = SelectedTunnels();
        if (selected.Length == 0) return;
        string title = $"批量{TunnelActionLabel(action)}";
        string targets = $"对所选 {selected.Length} 条可见规则执行操作？\n" +
            string.Join("\n", selected.Select(rule => $"· {rule.Label} · {rule.Detail}"));
        await RunTunnelSelection(title, selected, async (source, instance) =>
        {
            var ids = selected.Select(rule => rule.Id).ToArray();
            var report = await source.ForwardControl(action, ids, CancellationToken.None, instance);
            if (closed || client != source) return;
            var results = report.Results.Where(row => ids.Contains(row.Id)).ToLookup(row => row.Id);
            foreach (var id in ids)
                tunnelBatchResults[id] = results[id].Count() == 1 ? results[id].First().Outcome : "结果待确认";
            int unknown = ids.Count(id => tunnelBatchResults[id] == "结果待确认");
            int failed = ids.Count(id => results[id].Count() == 1 && results[id].First().Error != null);
            tunnelBatchNotice = $"{title}：{ids.Length} 条" +
                (failed > 0 ? $" · 失败 {failed} 条" : "") +
                (unknown > 0 ? $" · {unknown} 条结果待确认，请刷新核对" : " · 已收到逐条结果");
        }, targets);
    }

    internal async void SaveCurrentTunnel(object sender, RoutedEventArgs e) => await SaveDisplayedTunnel(autoStart: false);
    internal async void SaveTunnelAutoStart(object sender, RoutedEventArgs e) => await SaveDisplayedTunnel(autoStart: true);

    private async Task SaveDisplayedTunnel(bool autoStart)
    {
        if (!Supports("forwards.control.save_current") || SelectedTunnels() is not [var rule]) return;
        await RunTunnelSelection("保存规则", [rule], async (source, instance) =>
        {
            var report = await source.SaveCurrentForward(rule, autoStart, CancellationToken.None, instance);
            if (closed || client != source) return;
            bool confirmed = report.Rule == rule && report.AutoStart == autoStart;
            tunnelBatchResults[rule.Id] = confirmed
                ? (autoStart ? "已保存规则（启动后随服务恢复）" : "已保存规则（启用时曾运行则重启恢复）")
                : "保存回复与显示的规则不一致，结果待确认；请刷新核对";
            tunnelBatchNotice = tunnelBatchResults[rule.Id];
            tunnelNotice = tunnelBatchNotice;
        });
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
