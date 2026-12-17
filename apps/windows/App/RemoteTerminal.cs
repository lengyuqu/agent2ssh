using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private DaemonClient? client;
    private CancellationTokenSource? finding;
    private Inventory? inventory;
    private bool remotePage;
    private bool AcceptInput => !remotePage && (remote == null || remote.Writable);

    private sealed record Item(HostEntry Host, string Label)
    {
        public override string ToString() => Label;
    }

    private void Page(FrameworkElement page)
    {
        remotePage = page != TerminalPage;
        TerminalTools.Visibility = remotePage ? Visibility.Collapsed : Visibility.Visible;
        HostsPage.Visibility = page == HostsPage ? Visibility.Visible : Visibility.Collapsed;
        ActivityPage.Visibility = page == ActivityPage ? Visibility.Visible : Visibility.Collapsed;
        ManagementPage.Visibility = page == ManagementPage ? Visibility.Visible : Visibility.Collapsed;
        TerminalPage.Visibility = remotePage ? Visibility.Collapsed : Visibility.Visible;
        SyncFiles();
        if (remotePage)
        {
            CancelComposition();
            if (page == HostsPage) Search.Focus(FocusState.Programmatic);
            else if (page == ManagementPage) ManagementTab.Focus(FocusState.Programmatic);
            else if (ReviewTabs.SelectedIndex == 0) ApprovalsTab.Focus(FocusState.Programmatic);
            else ActivityTab.Focus(FocusState.Programmatic);
        }
        else
        {
            LayoutPaneSurfaces();
            LayoutTerminal();
            Refresh(true);
            RefreshVisiblePanes();
            Input.IsEnabled = AcceptInput;
            FocusTerminal();
            MarkTabRead();
        }
        if (page == HostsPage) UpdateOpenHost();
        UpdateFocus();
    }

    private void ShowActivity(object sender, RoutedEventArgs e)
    {
        ReviewTabs.SelectedIndex = 1;
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
    }

    private void UpdateActivity()
    {
        SessionInfo.Text = remote == null ? "离线样例 · 未打开 SSH" :
            $"{remote.Alias}   ·   {Phase(remote.State)}\nPTY  {remote.Id?.ToString() ?? "—"}\n" +
            $"接收  {remote.Received:N0} B   ·   {columns} × {rows}\n{currentPane?.Warning}";
        SessionHistory.Text = history.Count == 0 ? "暂无连接记录" : string.Join("\n", history.Reverse());
    }

    private void ShowTerminal(object sender, RoutedEventArgs e) => Page(TerminalPage);

    private void ShowHosts(object sender, RoutedEventArgs e)
    {
        Page(HostsPage);
        if (finding == null && inventory == null) _ = DiscoverHosts();
    }

    private void DiscoverClick(object sender, RoutedEventArgs e)
    {
        if (finding != null) finding.Cancel();
        else _ = DiscoverHosts();
    }

    private async Task DiscoverHosts(bool allowStart = true)
    {
        if (finding != null || closed) return;
        using var cancel = finding = new CancellationTokenSource();
        Service.Text = "正在核对本地 daemon…";
        ManagementStatus.Text = Service.Text;
        Discover.Content = "取消";
        ReviewDiscover.Content = "取消发现";
        inventory = null;
        RebuildList();
        try
        {
            for (int attempt = 0; ; attempt++)
            {
                var next = await DaemonClient.Discover(Path.Combine(AppContext.BaseDirectory, "tools"), cancel.Token, allowStart);
                try
                {
                    var snapshot = await next.Inventory(cancel.Token);
                    cancel.Token.ThrowIfCancellationRequested();
                    if (client != null && client.SameSession(next) && review is { } connection)
                    {
                        next.Dispose();
                        _ = ReadReview(connection);
                    }
                    else
                    {
                        if (client != null) EndTerminalConnections();
                        StopReview();
                        client?.Dispose();
                        client = next;
                        StartReview(next);
                    }
                    inventory = snapshot;
                    UpdateService();
                    RebuildList();
                    if (client != null) _ = LoadManagement(client, directoryOnly: ManagementPage.Visibility != Visibility.Visible);
                    break;
                }
                catch (HttpRequestException ex) when (attempt == 0 && ex.StatusCode == HttpStatusCode.Unauthorized)
                {
                    next.Dispose(); // Rediscover and retry read-only queries once.
                }
                catch { next.Dispose(); throw; }
            }
        }
        catch (Exception ex)
        {
            if (!closed)
            {
                Service.Text = ex is OperationCanceledException
                    ? cancel.IsCancellationRequested ? "发现已取消" : "发现超时，请检查本地服务"
                    : $"无法读取主机 · {ex.Message}";
                if (review == null) ReviewConnectionStatus.Text = Service.Text;
                if (ManagementPage.Visibility == Visibility.Visible) ManagementStatus.Text = Service.Text;
            }
        }
        finally
        {
            finding = null;
            if (!closed)
            {
                Discover.Content = "刷新";
                ReviewDiscover.Content = "重新发现";
            }
        }
    }

    private void UpdateService()
    {
        if (client == null || inventory == null) return;
        string mode = CanOpenNewTerminal() ? "运行中" : "执行已暂停";
        Service.Text = $"daemon  {client.Pid}   ·   {mode}   ·   " +
            (inventory.Hosts.Length == 0 ? "新增主机或导入 OpenSSH 配置" : $"{inventory.Hosts.Length} 台主机");
        UpdateOpenHost();
    }

    private void FilterHosts(object sender, TextChangedEventArgs e) => RebuildList();

    private void RebuildList()
    {
        var selection = (HostList.SelectedItem as Item)?.Host.Name;
        HostList.Items.Clear();
        UpdateOpenHost();
        if (inventory == null)
        {
            SyncPassphraseHosts();
            return;
        }
        foreach (var host in inventory.Hosts.OrderBy(h => GroupOrder(h.Group)).ThenBy(h => GroupName(h.Group))
                     .ThenBy(h => h.Name).Where(h => h.Matches(Search.Text, GroupName(h.Group))))
        {
            var retained = inventory.Connections.FirstOrDefault(c => c.Host == host.Name && c.Connected);
            string status = retained == null ? "" : retained.Healthy ? "   ·   已保留连接" : "   ·   保留连接异常";
            string group = host.Group == "default" ? "" : $"   ·   {GroupName(host.Group)}";
            var item = new Item(host, $"{host.Name}      {host.Address}     {string.Join("  ", host.Tags ?? [])}{group}{status}");
            HostList.Items.Add(item);
            if (selection == host.Name) HostList.SelectedItem = item;
        }
        SyncPassphraseHosts();
    }

    private bool CanOpenNewTerminal() =>
        inventory is { } snapshot && !(review?.Snapshot?.Gate.Paused ?? snapshot.Paused);

    private void ChooseHost(object sender, SelectionChangedEventArgs e) => UpdateOpenHost();

    private void UpdateOpenHost()
    {
        var selected = HostList.SelectedItem as Item;
        bool current = selected != null && FindTerminalTab(selected.Host) != null;
        OpenHost.Content = current ? "返回终端" : "打开终端";
        OpenHost.IsEnabled = selected != null && (current || CanOpenNewTerminal());
        OpenHostNewTab.IsEnabled = selected != null && CanOpenNewTerminal();
        OpenHostSplit.IsEnabled = selected != null && currentPane != null && CanOpenNewTerminal();
        SplitTerminal.IsEnabled = currentPane != null && CanOpenNewTerminal();
        UpdateManagementActions();
    }

}
