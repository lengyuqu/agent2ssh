using System;
using System.IO;
using System.Linq;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed record RecentLocalHost(string ConfigDirectory, string Alias, string Address);

    private bool offlineDemoOpen;
    private bool startupFocusPending = true;
    private bool recentHostLoaded;
    private RecentLocalHost? recentHost;
    private (DaemonClient Source, HostEntry Host)? welcomeTarget;
    private bool TerminalContentVisible => currentPane != null || offlineDemoOpen;
    private bool ShowingFirstUse => !remotePage && !TerminalContentVisible && inventory?.Hosts.Length == 0;
    private string RecentHostPath => Path.Combine(layoutStore.Directory, "recent-local-host.json");

    private void BindWorkspaceStartupFocus()
    {
        Root.AddHandler(UIElement.PointerPressedEvent,
            new PointerEventHandler((_, _) => startupFocusPending = false), true);
        Root.PreviewKeyDown += (_, _) => startupFocusPending = false;
    }

    private void TryFocusWorkspaceStartup()
    {
        if (!startupFocusPending || !active || remotePage || TerminalContentVisible ||
            WorkspaceWelcome.Visibility != Visibility.Visible) return;
        if (FocusWorkspaceAction()) startupFocusPending = false;
    }

    private bool FocusWorkspaceAction()
    {
        if (WorkspaceFirstUse.Visibility == Visibility.Visible)
        {
            if (WorkspaceAddHost.IsEnabled) return WorkspaceAddHost.Focus(FocusState.Programmatic);
            if (WorkspaceImport.IsEnabled) return WorkspaceImport.Focus(FocusState.Programmatic);
        }
        if (WorkspaceConfigured.Visibility == Visibility.Visible)
        {
            if (WorkspaceConnectHost.IsEnabled) return WorkspaceConnectHost.Focus(FocusState.Programmatic);
            return WorkspaceBrowseHosts.Focus(FocusState.Programmatic);
        }
        return WorkspaceRetry.Visibility == Visibility.Visible && WorkspaceRetry.Focus(FocusState.Programmatic);
    }

    private void PaintWorkspaceBackground()
    {
        TerminalPage.Background = TerminalContentVisible
            ? UiTheme.SharedBrush("TerminalCanvasBrush", UiTheme.ActiveTerminalPalette.Background)
            : UiTheme.Canvas1Brush;
    }

    private void PaintWorkspaceOnboarding()
    {
        if (WorkspaceWelcome == null || closed) return;
        PaintWorkspaceBackground();
        if (TerminalContentVisible)
        {
            WorkspaceWelcome.Visibility = Visibility.Collapsed;
            welcomeTarget = null;
            return;
        }

        var state = WorkspaceLayout.HostState(finding != null, inventory?.Hosts.Length, rediscoverFailures > 0);
        bool empty = state == WorkspaceHostState.Empty;
        bool configured = state == WorkspaceHostState.Configured;
        bool canImportSsh = client?.Supports("hosts.import_path") == true;
        bool canImportNetcatty = client?.Supports("netcatty.import") == true;
        bool canImport = canImportSsh || canImportNetcatty;
        const string importUnavailable = "当前本机服务未提供配置导入。";
        WorkspaceWelcome.Visibility = Visibility.Visible;
        WorkspaceFirstUse.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        WorkspaceConfigured.Visibility = configured ? Visibility.Visible : Visibility.Collapsed;
        WorkspaceWelcomeTitle.Text = state switch
        {
            WorkspaceHostState.Failed => "无法读取主机",
            WorkspaceHostState.Empty => "添加第一台 SSH 主机",
            WorkspaceHostState.Configured => "连接 SSH 主机",
            _ => "正在读取主机…"
        };
        WorkspaceWelcomeDetail.Text = state switch
        {
            WorkspaceHostState.Empty => canImport ? "填写 SSH 连接信息，或导入已有配置。" :
                $"填写 SSH 连接信息。{importUnavailable}",
            WorkspaceHostState.Failed => Service.Text,
            WorkspaceHostState.Configured => "",
            _ => "正在读取本机主机清单。"
        };
        WorkspaceWelcomeDetail.Visibility = configured ? Visibility.Collapsed : Visibility.Visible;
        WorkspaceRetry.Visibility = state == WorkspaceHostState.Failed ? Visibility.Visible : Visibility.Collapsed;

        WorkspaceAddHost.IsEnabled = !managementBusy && client?.Supports("hosts.write") == true;
        WorkspaceImport.IsEnabled = !managementBusy && canImport;
        WorkspaceImport.Content = (canImportSsh, canImportNetcatty) switch
        {
            (true, false) => "导入 OpenSSH 配置…",
            (false, true) => "导入 Netcatty 备份…",
            _ => "导入配置…"
        };
        AutomationProperties.SetHelpText(WorkspaceImport, canImport ? "" : importUnavailable);

        welcomeTarget = null;
        if (configured && client is { } source && inventory is { } snapshot)
        {
            var (host, context) = PreferredWorkspaceHost(source, snapshot);
            welcomeTarget = (source, host);
            WorkspaceHostAlias.Text = host.Name;
            WorkspaceHostAddress.Text = host.Address;
            WorkspaceWelcomeDetail.Text = context;
            WorkspaceWelcomeDetail.Visibility = context.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            bool existing = FindTerminalTab(host) != null;
            WorkspaceConnectHost.Content = existing ? "返回终端" : "连接";
            WorkspaceConnectHost.IsEnabled = existing || CanOpenNewTerminal();
            WorkspaceEditHost.IsEnabled = !managementBusy && source.Supports("hosts.write");
        }

        LayoutHostSidebar();
        SidebarBackdrop.Visibility = !ShowingFirstUse && overlay is { Region: LayoutRegion.Side, IsPeek: false }
            ? Visibility.Visible : Visibility.Collapsed;
        if (startupFocusPending) DispatcherQueue.TryEnqueue(TryFocusWorkspaceStartup);
    }

    private (HostEntry Host, string Context) PreferredWorkspaceHost(DaemonClient source, Inventory snapshot)
    {
        if (snapshot.Hosts.FirstOrDefault(host => host.Name == browsedHost) is { } selected)
            return (selected, "");
        if (snapshot.Hosts.FirstOrDefault(host => FindTerminalTab(host) != null) is { } open)
            return (open, "已打开的终端");
        if (snapshot.Hosts.FirstOrDefault(host =>
            snapshot.Connections.Any(row => row.Host == host.Name && row.Connected && row.Healthy)) is { } retained)
            return (retained, "已保持连接");
        if (!recentHostLoaded)
        {
            recentHostLoaded = true;
            try { recentHost = JsonSerializer.Deserialize<RecentLocalHost>(File.ReadAllText(RecentHostPath)); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            catch (JsonException) { }
        }
        if (recentHost is { } recent && string.Equals(recent.ConfigDirectory, source.BackupConfigDirectory, StringComparison.OrdinalIgnoreCase) &&
            snapshot.Hosts.FirstOrDefault(host => host.Name == recent.Alias && host.Address == recent.Address) is { } previous)
            return (previous, "最近连接");
        return (snapshot.Hosts[0], "");
    }

    private void RememberRecentHost(DaemonClient source, HostEntry host)
    {
        var current = new RecentLocalHost(source.BackupConfigDirectory, host.Name, host.Address);
        if (current == recentHost) return;
        recentHostLoaded = true;
        recentHost = current;
        string temporary = RecentHostPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            Directory.CreateDirectory(layoutStore.Directory);
            File.WriteAllText(temporary, JsonSerializer.Serialize(current));
            File.Move(temporary, RecentHostPath, overwrite: true);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        finally
        {
            try { File.Delete(temporary); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }

    private HostEntry? CurrentWorkspaceHost() =>
        welcomeTarget is { } target && client == target.Source &&
        inventory?.Hosts.FirstOrDefault(host => !host.ChangesConnection(target.Host)) is { } current ? current : null;

    private void WorkspaceConnectClick(object sender, RoutedEventArgs e)
    {
        if (CurrentWorkspaceHost() is { } host) OpenTerminal(host, alwaysNew: false);
    }

    private async void WorkspaceEditClick(object sender, RoutedEventArgs e)
    {
        if (CurrentWorkspaceHost() is { } host) await EditHostEntry(host);
    }

    private void WorkspaceBrowseClick(object sender, RoutedEventArgs e) => SetHostSidebar(true, focusSearch: true);

    private void WorkspaceImportClick(object sender, RoutedEventArgs e)
    {
        if (!ShowingFirstUse || managementBusy || client is not { } source) return;
        bool canImportSsh = source.Supports("hosts.import_path");
        bool canImportNetcatty = source.Supports("netcatty.import");
        if (canImportSsh && canImportNetcatty)
        {
            var menu = new MenuFlyout { Placement = Microsoft.UI.Xaml.Controls.Primitives.FlyoutPlacementMode.BottomEdgeAlignedLeft };
            var openSsh = new MenuFlyoutItem { Text = "导入 OpenSSH 配置…" };
            AutomationProperties.SetAutomationId(openSsh, "WorkspaceImportOpenSsh");
            openSsh.Click += (item, args) =>
            {
                if (client == source && ShowingFirstUse && !managementBusy) ImportHosts(item, args);
            };
            var netcatty = new MenuFlyoutItem { Text = "导入 Netcatty 备份…" };
            AutomationProperties.SetAutomationId(netcatty, "WorkspaceImportNetcatty");
            netcatty.Click += (item, args) =>
            {
                if (client == source && ShowingFirstUse && !managementBusy) ImportNetcatty(item, args);
            };
            menu.Items.Add(openSsh);
            menu.Items.Add(netcatty);
            menu.ShowAt(WorkspaceImport);
        }
        else if (canImportSsh) ImportHosts(sender, e);
        else if (canImportNetcatty) ImportNetcatty(sender, e);
    }

    internal void OpenOfflineDemo(object sender, RoutedEventArgs e)
    {
        if (closed || exiting || closeDialog || editDialogOpen) return;
        if (settingsOpen) CloseSettings();
        ActivateMainWindow();
        offlineDemoOpen = true;
        DemoTab.Header = "离线终端演示";
        SelectTerminalTab(null);
        SyncTerminalControls();
        PaintWorkspaceOnboarding();
        ApplyLayout();
        if (demoTerminal == null) Reset();
        else FocusTerminal();
    }

    private void CloseOfflineDemo(object sender, RoutedEventArgs e)
    {
        LeaveTerminalInput();
        offlineDemoOpen = false;
        demoTerminal?.Dispose();
        demoTerminal = null;
        demoSurface.Frame = null;
        frame = null;
        DemoTab.Header = "工作区";
        SelectTerminalTab(Panes.Where(pane => pane.CanReturn).MaxBy(pane => pane.LastActive));
        SyncTerminalControls();
        PaintWorkspaceOnboarding();
        ApplyLayout();
        if (!TerminalContentVisible) FocusWorkspaceAction();
    }
}
