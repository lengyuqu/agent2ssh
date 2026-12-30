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
    private TaskCompletionSource? discoveryDone;
    private bool everConnectedDaemon;
    private int rediscoverFailures;
    private DateTimeOffset nextRediscoverAt;
    private Inventory? inventory;
    private bool remotePage;
    private bool AcceptInput => !remotePage && TerminalSurfaceHost?.Visibility != Visibility.Collapsed && (remote?.Writable ?? (currentPane == null && offlineDemoOpen));

    private void Page(FrameworkElement page)
    {
        if (ActivityPage.Visibility == Visibility.Visible && page != ActivityPage)
            RememberActivityScroll();
        if (page != ActivityPage) activityNavigation++;
        if (remotePage != (page != TerminalPage)) InvalidateTerminalCredentialPresentation();
        remotePage = page != TerminalPage;
        ActivityPage.Visibility = page == ActivityPage ? Visibility.Visible : Visibility.Collapsed;
        ManagementPage.Visibility = page == ManagementPage ? Visibility.Visible : Visibility.Collapsed;
        RegisteredHubPage.Visibility = page == RegisteredHubPage ? Visibility.Visible : Visibility.Collapsed;
        TerminalPage.Visibility = remotePage ? Visibility.Collapsed : Visibility.Visible;
        DismissWorkspaceOverlay(restoreFocus: false);
        // Tabs and the command bar belong to the terminal page; a mode change or a page
        // change only reflows the grid, it never recreates a session.
        ApplyLayout();
        SyncFiles();
        if (remotePage)
        {
            CancelComposition();
            var tab = page == ManagementPage ? CredentialsTab
                : page == RegisteredHubPage ? ServicesTab
                : ReviewTabs.SelectedIndex == AuditPaneIndex ? AuditTab : ActivityTab;
            if (!tab.Focus(FocusState.Programmatic)) LayoutButton.Focus(FocusState.Programmatic);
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
        UpdateFocus();
        UpdateOverview();
        UpdateNavHighlight();
    }

    private void UpdateNavHighlight()
    {
        if (TerminalTab == null || ActivityTab == null || ApprovalsTab == null || CredentialsTab == null) return;
        bool onTerminal = TerminalPage.Visibility == Visibility.Visible;
        bool onActivity = ActivityPage.Visibility == Visibility.Visible;
        bool onManagement = ManagementPage.Visibility == Visibility.Visible;
        bool onServices = RegisteredHubPage?.Visibility == Visibility.Visible;
        bool onApprovals = ReviewSidebar?.Visibility == Visibility.Visible;

        void Paint(Button button, Border? bar, bool isActive)
        {
            button.Background = isActive ? UiTheme.ActionSubtleBrush : UiTheme.TransparentBrush;
            button.Foreground = isActive ? UiTheme.ActionBrush : UiTheme.Text2Brush;
            if (bar != null) bar.Visibility = isActive ? Visibility.Visible : Visibility.Collapsed;
        }

        Paint(TerminalTab, TerminalActiveBar, onTerminal && !onApprovals);
        bool audit = onActivity && ReviewTabs.SelectedIndex == AuditPaneIndex;
        Paint(ActivityTab, ActivityActiveBar, onActivity && !audit);
        Paint(AuditTab, null, audit);
        Paint(CredentialsTab, null, onManagement);
        Paint(ApprovalsTab, ApprovalsActiveBar, onApprovals);
        if (ServicesTab != null) Paint(ServicesTab, ServicesActiveBar, onServices);
    }

    private void ShowServices(object sender, RoutedEventArgs e)
    {
        Page(RegisteredHubPage);
        _ = RegisteredHubViewHost.RefreshAsync();
    }

    private void ResumeActivity(object sender, RoutedEventArgs e) => OpenActivityPage(null);

    // Notifications, topology and the explicit event search result target Events.
    private void ShowActivity(object sender, RoutedEventArgs e) => OpenActivityPage(ActivityPaneIndex);

    private void OpenActivityPage(int? destination)
    {
        bool resuming = destination == null && ActivityPage.Visibility != Visibility.Visible;
        int version = ++activityNavigation;
        PopulateActivityFilters();
        PopulateAuditFilters();
        if (destination is int index)
        {
            if (index == ActivityPaneIndex) SelectOverview(false);
            ReviewTabs.SelectedIndex = index;
        }
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection && ReviewTabs.SelectedIndex == ActivityPaneIndex) RenderEvents(connection);
        OpenReview();
        if (resuming) RestoreActivityScroll(version);
    }

    private void UpdateActivity()
    {
        SessionInfo.Text = remote == null ? (offlineDemoOpen ? "离线终端演示" : "未打开终端") :
            $"{currentPane!.TargetLabel}   ·   {TabStatus(currentPane)}\nPTY  {remote.Id?.ToString() ?? "—"}\n" +
            $"接收  {remote.Received:N0} B   ·   {columns} × {rows}\n{currentPane?.Warning}";
        SessionHistory.Text = history.Count == 0 ? "暂无连接记录" : string.Join("\n", history.Reverse());
    }

    private void ShowTerminal(object sender, RoutedEventArgs e) => Page(TerminalPage);

    internal void DiscoverClick(object sender, RoutedEventArgs e)
    {
        if (ReferenceEquals(sender, ReviewDiscover))
        {
            // WA04 C5: rediscovery never launches a daemon and supersedes a stale in-flight attempt.
            _ = DiscoverHosts(allowStart: false, restartIfRunning: true);
            return;
        }
        if (finding != null) finding.Cancel();
        else _ = DiscoverHosts();
    }

    private async Task DiscoverHosts(bool allowStart = true, bool restartIfRunning = false)
    {
        while (finding != null)
        {
            if (closed) return;
            var inFlight = discoveryDone?.Task;
            if (restartIfRunning) finding.Cancel();
            if (inFlight != null)
            {
                try { await inFlight.WaitAsync(TimeSpan.FromSeconds(32)); } catch (Exception) { }
            }
            if (!restartIfRunning) return;
        }
        if (closed) return;
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        discoveryDone = done;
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
                    everConnectedDaemon = true;
                    rediscoverFailures = 0;
                    nextRediscoverAt = DateTimeOffset.MinValue;
                    UpdateService();
                    RebuildList();
                    if (paletteOpen) RefreshPaletteEntries();
                    if (settingsOpen && settingsTool == null) OpenSettings(settingsCategory);
                    if (client != null) _ = LoadManagement(client, directoryOnly: ActiveManagementPane == null);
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
            rediscoverFailures++;
            nextRediscoverAt = DateTimeOffset.UtcNow.AddSeconds(DaemonDiscoveryPolicy.BackoffSeconds(rediscoverFailures));
            if (everConnectedDaemon && !closed) reviewClock.Start();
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
            if (ReferenceEquals(finding, cancel)) finding = null;
            if (ReferenceEquals(discoveryDone, done)) discoveryDone = null;
            done.TrySetResult();
            if (!closed)
            {
                Discover.Content = "刷新";
                ReviewDiscover.Content = "重新发现";
                if (RegisteredHubPage.Visibility == Visibility.Visible) RegisteredHubViewHost.RefreshSource();
                UpdateHostEmpty();
                PaintWorkspaceOnboarding();
                UpdateOverview();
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

    private bool CanOpenNewTerminal() =>
        inventory is { } snapshot && !(review?.Snapshot?.Gate.Paused ?? snapshot.Paused);

    private void UpdateOpenHost()
    {
        PaintWorkspaceOnboarding();
        var selected = HostList.SelectedItem as Item;
        bool current = selected != null && FindTerminalTab(selected.Host) != null;
        OpenHost.Content = current ? "返回终端" : "连接";
        var detail = HostSidebarViewHost;
        detail.HostSelectionDetail.Visibility = !batchMode && selected != null ? Visibility.Visible : Visibility.Collapsed;
        detail.SetSelectedAlias(selected?.Host.Name ?? "");
        detail.HostSelectionAddress.Text = selected?.Host.Address ?? "";
        ToolTipService.SetToolTip(detail.HostSelectionDetail, selected == null ? null :
            $"{selected.Host.Name}\n{selected.Host.Address}");
        detail.HostEditSelected.IsEnabled = !managementBusy && Supports("hosts.write") && selected != null;
        // A collected batch disables the single-host actions so a click cannot open a host
        // the user is about to delete.
        OpenHost.IsEnabled = !batchMode && selected != null && (current || CanOpenNewTerminal());
        OpenHostNewTab.IsEnabled = !batchMode && selected != null && CanOpenNewTerminal();
        OpenHostSplit.IsEnabled = !batchMode && selected != null && currentPane is { IsLocal: true } && CanOpenNewTerminal();
        SplitTerminal.IsEnabled = currentPane is { } pane && (pane.IsLocal ? CanOpenNewTerminal() : pane.CanReturn);
        SyncLocalShellRow();
        UpdateBatchBar();
        UpdateManagementActions();
    }

}
