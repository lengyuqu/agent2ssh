using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative.Views;

public sealed partial class RegisteredHubView : UserControl
{
    private MainWindow? owner;
    private DaemonClient? registrySource;
    private int refreshVersion;
    private bool loading;

    public RegisteredHubView()
    {
        InitializeComponent();
        HubRegistrationExample.Text = """
            [[remotes]]
            alias = "office"
            url = "https://daemon.example.com:7722"
            token_env = "AGENT2SSH_OFFICE_TOKEN"
            """;
    }

    internal void Bind(MainWindow main) => owner = main;

    internal void RefreshSource()
    {
        if (owner?.RegisteredBroker != registrySource) _ = RefreshAsync();
    }

    internal async Task RefreshAsync()
    {
        if (owner == null) return;
        var source = owner.RegisteredBroker;
        if (loading && registrySource == source) return;
        int version = ++refreshVersion;
        registrySource = source;
        HubServiceList.Items.Clear();
        HubWorkspaces.Visibility = Visibility.Collapsed;
        HubGuideScroll.Visibility = Visibility.Collapsed;
        HubConfigStatus.Visibility = Visibility.Collapsed;
        loading = source != null;
        HubRefreshButton.IsEnabled = !loading;
        if (source == null)
        {
            ShowGuide("本机服务未连接", "连接本机 Agent2SSH 服务后，刷新即可核对登记列表。");
            return;
        }

        HubRegistryStatus.Text = "正在读取登记服务…";
        try
        {
            using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            var registry = await DaemonClient.ReadMonitorRegistry(cancel.Token);
            if (version != refreshVersion || owner.RegisteredBroker != source) return;
            if (registry.Entries.Length == 0)
            {
                ShowGuide("本机在线 · 暂无登记服务",
                    "打开配置目录，创建 remotes.toml 并添加首个远端服务，保存后返回此页刷新。");
                return;
            }

            foreach (var entry in registry.Entries.OrderBy(entry => entry.Alias, StringComparer.OrdinalIgnoreCase))
            {
                var alias = entry.Alias;
                var button = new Button
                {
                    Content = alias,
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left
                };
                AutomationProperties.SetAutomationId(button, "RegisteredHubSource-" + alias);
                AutomationProperties.SetName(button, $"浏览登记服务「{alias}」的主机");
                button.Click += async (_, _) =>
                {
                    if (owner.RegisteredBroker != source || version != refreshVersion) return;
                    var failure = await owner.OpenRegisteredConnectionsForAlias(alias, registry.Revision);
                    if (failure != null && version == refreshVersion) HubRegistryStatus.Text = failure;
                };
                HubServiceList.Items.Add(button);
            }
            HubRegistryStatus.Text = $"已读取 {registry.Entries.Length} 个登记服务";
            HubWorkspaces.Visibility = Visibility.Visible;
        }
        catch (Exception error)
        {
            if (version == refreshVersion && owner.RegisteredBroker == source)
                ShowGuide("无法读取登记服务", $"{DaemonClient.MonitorFailure(error).Message()}\n检查 remotes.toml 格式和读取权限后重试。");
        }
        finally
        {
            if (version == refreshVersion)
            {
                loading = false;
                HubRefreshButton.IsEnabled = true;
                RefreshSource();
            }
        }
    }

    private void ShowGuide(string title, string instructions)
    {
        HubRegistryStatus.Text = title;
        HubGuideText.Text = instructions;
        HubGuideScroll.Visibility = Visibility.Visible;
    }

    private async void RefreshClick(object sender, RoutedEventArgs e)
    {
        if (owner is not { } main) return;
        HubRefreshButton.IsEnabled = false;
        try
        {
            await main.RefreshRegisteredHubBroker();
            await RefreshAsync();
        }
        finally { HubRefreshButton.IsEnabled = !loading; }
    }

    private void OpenRegistryFolder(object sender, RoutedEventArgs e)
    {
        if (owner == null) return;
        string path = owner.RegisteredRegistryDirectory;
        HubConfigStatus.Visibility = Visibility.Visible;
        try
        {
            Directory.CreateDirectory(path);
            var explorer = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe"));
            explorer.ArgumentList.Add(path);
            using var launched = Process.Start(explorer);
            HubConfigStatus.Text = Path.Combine(path, "remotes.toml");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.ComponentModel.Win32Exception)
        {
            HubConfigStatus.Text = $"无法打开登记配置目录。可手动打开 {path}。";
        }
    }

    private void OpenMonitorClick(object sender, RoutedEventArgs e) => owner?.OpenServiceMonitor();
    private void OpenWebDavClick(object sender, RoutedEventArgs e) => owner?.OpenWebDavQuickSync();
    private void OpenConnectionsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredConnections();
    private void OpenPaletteClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredPalette();
    private void OpenFilesClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredFiles();
    private void OpenActivityClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredActivity();
    private void OpenCredentialsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredCredentials();
    private void OpenNotificationsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredNotifications();
    private void OpenKeysClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredKeys();
    private void OpenTunnelsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredTunnels();
    private void OpenManagementClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredManagement();
    private void OpenTeamClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredTeam();
    private void OpenSyncClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredSync();
    private void OpenSettingsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredSettings();
}
