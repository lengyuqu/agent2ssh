using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private DaemonClient? client;
    private CancellationTokenSource? finding;
    private Inventory? inventory;
    private PtySession? remote;
    private Task? pending;
    private readonly DispatcherTimer redraw = new() { Interval = TimeSpan.FromMilliseconds(16) };
    private readonly Queue<string> history = new();
    private long drawn;
    private bool busy, exiting, remotePage;
    private string? warning;
    private PtyState? previousState;
    private bool AcceptInput => !remotePage && (remote == null || remote.Writable);

    private sealed record Item(HostEntry Host, string Label)
    {
        public override string ToString() => Label;
    }

    private void BindRemote()
    {
        redraw.Tick += (_, _) => PresentRemote();
        AppWindow.Closing += Closing;
    }

    private void Page(FrameworkElement page)
    {
        remotePage = page != TerminalPage;
        TerminalTools.Visibility = remotePage ? Visibility.Collapsed : Visibility.Visible;
        HostsPage.Visibility = page == HostsPage ? Visibility.Visible : Visibility.Collapsed;
        ActivityPage.Visibility = page == ActivityPage ? Visibility.Visible : Visibility.Collapsed;
        TerminalPage.Visibility = remotePage ? Visibility.Collapsed : Visibility.Visible;
        if (remotePage)
        {
            CancelComposition();
            if (page == HostsPage) Search.Focus(FocusState.Programmatic);
            else ActivityTab.Focus(FocusState.Programmatic);
        }
        else
        {
            Refresh(true);
            Input.IsEnabled = AcceptInput;
            FocusTerminal();
        }
        UpdateFocus();
    }

    private void ShowActivity(object sender, RoutedEventArgs e)
    {
        Page(ActivityPage);
        UpdateActivity();
    }

    private void UpdateActivity()
    {
        SessionInfo.Text = remote == null ? "离线样例 · 未打开 SSH" :
            $"{remote.Alias}   ·   {Phase(remote.State)}\nPTY  {remote.Id?.ToString() ?? "—"}\n" +
            $"接收  {remote.Received:N0} B   ·   {columns} × {rows}\n{warning}";
        SessionHistory.Text = history.Count == 0 ? "暂无连接记录" : string.Join("\n", history.Reverse());
    }

    private void ShowTerminal(object sender, RoutedEventArgs e) => Page(TerminalPage);

    private void ShowHosts(object sender, RoutedEventArgs e)
    {
        Page(HostsPage);
        if (finding == null) _ = DiscoverHosts();
    }

    private void DiscoverClick(object sender, RoutedEventArgs e)
    {
        if (finding != null) finding.Cancel();
        else _ = DiscoverHosts();
    }

    private async Task DiscoverHosts()
    {
        if (finding != null || closed) return;
        using var cancel = finding = new CancellationTokenSource();
        Service.Text = "正在核对本地 daemon…";
        Discover.Content = "取消";
        inventory = null;
        RebuildList();
        try
        {
            for (int attempt = 0; ; attempt++)
            {
                var next = await DaemonClient.Discover(Path.Combine(AppContext.BaseDirectory, "tools"), cancel.Token);
                try
                {
                    var snapshot = await next.Inventory(cancel.Token);
                    cancel.Token.ThrowIfCancellationRequested();
                    if (client != null && client.Pid != next.Pid) remote?.Dispose();
                    client?.Dispose();
                    client = next;
                    inventory = snapshot;
                    Service.Text = $"daemon  {next.Pid}   ·   {(snapshot.Paused ? "执行已暂停" : "运行中")}   ·   " +
                        (snapshot.Hosts.Length == 0 ? "请先在 Agent2SSH 中添加可用的密钥主机" : $"{snapshot.Hosts.Length} 台主机");
                    RebuildList();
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
            if (!closed) Service.Text = ex is OperationCanceledException
                ? cancel.IsCancellationRequested ? "发现已取消" : "发现超时，请检查本地服务"
                : $"无法读取主机 · {ex.Message}";
        }
        finally
        {
            finding = null;
            if (!closed) Discover.Content = "刷新";
        }
    }

    private void FilterHosts(object sender, TextChangedEventArgs e) => RebuildList();

    private void RebuildList()
    {
        HostList.Items.Clear();
        OpenHost.IsEnabled = false;
        if (inventory == null) return;
        foreach (var host in inventory.Hosts.Where(h => h.Matches(Search.Text.Trim())))
        {
            var retained = inventory.Connections.FirstOrDefault(c => c.Host == host.Name && c.Connected);
            string status = retained == null ? "" : retained.Healthy ? "   ·   已保留连接" : "   ·   保留连接异常";
            HostList.Items.Add(new Item(host, $"{host.Name}      {host.Address}     {string.Join("  ", host.Tags)}{status}"));
        }
    }

    private void ChooseHost(object sender, SelectionChangedEventArgs e) =>
        OpenHost.IsEnabled = HostList.SelectedItem != null && inventory is { Paused: false };

    private void DoubleOpen(object sender, DoubleTappedRoutedEventArgs e) => OpenSelected(sender, e);

    private async void OpenSelected(object sender, RoutedEventArgs e)
    {
        if (busy || client == null || !OpenHost.IsEnabled || HostList.SelectedItem is not Item item) return;
        busy = true;
        try
        {
            if (!await ConfirmClose("打开另一台主机将关闭当前终端。")) return;
            await StopRemote();
            if (closed) return;
            CancelComposition();
            terminal?.Dispose();
            frame = null;
            selection = null;
            anchor = null;
            reporting = mouse = false;
            previousState = null;
            drawn = 0;
            warning = null;
            ToolTipService.SetToolTip(Bytes, null);
            records.Clear();
            Log.Text = "";
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(Bytes, "");
            BytesLabel.Text = "SSH";
            Bytes.Text = "正在连接…";
            Events.Visibility = Alternate.Visibility = Reload.Visibility = Visibility.Collapsed;
            Disconnect.Visibility = Visibility.Visible;
            Disconnect.Content = "取消连接";
            MouseMode.IsChecked = false;
            MouseMode.Content = "本地选区";
            ToolTipService.SetToolTip(MouseMode, "启用后不向远端上报鼠标，也可按住 Shift 临时拖选");
            TitleLabel.Text = item.Host.Name;
            terminal = new VtSession(columns, rows);
            terminal.Resize(columns, rows, cellWidthPx, cellHeightPx);
            var session = remote = new PtySession(item.Host.Name, terminal, columns, rows);
            Page(TerminalPage);
            session.Error += message => DispatcherQueue.TryEnqueue(() =>
            {
                if (session == remote && !closed)
                    Warn($"请核对远端当前行，勿直接重发 · {message}");
            });
            redraw.Start();
            pending = Observe(session, client);
        }
        catch (Exception ex) { if (!closed) Warn(ex.Message); }
        finally { busy = false; }
    }

    private async Task Observe(PtySession session, DaemonClient source)
    {
        // The UI owns the VT until this pump exits. Input, output and resize
        // share its monitor. Only the UI thread reads frames or changes XAML.
        try { await Task.Run(() => session.Run(source)); }
        catch (Exception ex)
        {
            if (closed || session != remote) return;
            var status = session.HttpStatus;
            Warn(status switch
            {
                HttpStatusCode.Unauthorized => "认证已失效，正在重新发现。请手动重开终端。",
                HttpStatusCode.TooManyRequests => "达到速率或会话上限，请稍后再试",
                HttpStatusCode.Forbidden => "请求被拒绝，请检查执行暂停状态与主机权限",
                _ => $"连接中断，未确认的输入不会重发 · {ex.Message}"
            });
            if (status == HttpStatusCode.Unauthorized) _ = DiscoverHosts();
        }
        finally
        {
            if (!closed && session == remote)
            {
                redraw.Stop();
                PresentRemote();
                if (!remotePage) Refresh(true);
            }
        }
    }

    private static string Phase(PtyState state) => state switch
    {
        PtyState.Connecting => "正在连接",
        PtyState.Connected => "SSH 已连接，等待输出",
        PtyState.Streaming => "已收到远端输出",
        PtyState.Draining => "服务正在关闭，接收尾部输出",
        PtyState.Closing => "正在关闭",
        _ => "已关闭"
    };

    private void Warn(string message)
    {
        warning = message;
        Bytes.Text = message;
        ToolTipService.SetToolTip(Bytes, message);
        UpdateActivity();
    }

    private void PresentRemote()
    {
        if (remote == null || closed) return;
        var state = remote.State;
        if (previousState != state)
        {
            Input.IsEnabled = AcceptInput;
            previousState = state;
            if (history.Count == 32) history.Dequeue();
            history.Enqueue($"{DateTime.Now:HH:mm:ss}    {remote.Alias}    {Phase(state)}    {remote.Id}");
            Disconnect.Content = state == PtyState.Closed ? "离线样例" : state == PtyState.Connecting ? "取消连接" : "断开";
            if (warning == null) Bytes.Text = Phase(state);
            else if (state == PtyState.Closed) Bytes.Text = $"已关闭 · {warning}";
            if (remote.Writable && !remotePage && !focused) FocusTerminal();
            if (!remote.Writable) CancelComposition();
            UpdateFocus();
            UpdateActivity();
        }
        if (drawn == remote.Received) return;
        if (!remotePage)
        {
            drawn = remote.Received;
            selection = null;
            Refresh();
        }
        else if (ActivityPage.Visibility == Visibility.Visible)
        {
            drawn = remote.Received;
            UpdateActivity();
        }
    }

    private async Task<bool> ConfirmClose(string message)
    {
        if (remote == null || !remote.Writable) return true;
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot,
            Title = $"断开 {remote.Alias}？",
            Content = message,
            PrimaryButtonText = "断开",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private async Task StopRemote()
    {
        remote?.Dispose();
        if (pending != null) await pending;
        remote = null;
        pending = null;
    }

    private async void DisconnectPty(object sender, RoutedEventArgs e)
    {
        if (busy || remote == null) return;
        busy = true;
        try
        {
            if (remote.State == PtyState.Closed)
            {
                await StopRemote();
                Disconnect.Visibility = Visibility.Collapsed;
                Reload.Visibility = Alternate.Visibility = Events.Visibility = Visibility.Visible;
                MouseMode.Content = "鼠标上报";
                ToolTipService.SetToolTip(MouseMode, "捕获鼠标按键，按住 Shift 临时拖选");
                ToolTipService.SetToolTip(Bytes, null);
                TitleLabel.Text = "离线终端";
                BytesLabel.Text = "输入字节";
                Input.IsEnabled = true;
                Reset();
                return;
            }
            if (await ConfirmClose("断开后保留最后画面。共享 daemon 将继续运行。"))
                remote.Dispose();
        }
        finally { busy = false; }
    }

    private async void Closing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (exiting || remote == null || remote.State == PtyState.Closed) return;
        args.Cancel = true;
        if (busy) return;
        busy = true;
        try
        {
            if (!await ConfirmClose("退出窗口将关闭当前终端。共享 daemon 将继续运行。")) return;
            await StopRemote();
            exiting = true;
            DispatcherQueue.TryEnqueue(Close);
        }
        finally { busy = false; }
    }
}
