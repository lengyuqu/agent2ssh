using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative.Views;

public sealed partial class RegisteredHubView : UserControl
{
    private MainWindow? owner;
    private int refreshVersion;
    private bool loading;

    public RegisteredHubView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    internal async Task RefreshAsync()
    {
        if (loading || owner == null) return;
        int version = ++refreshVersion;
        if (owner.RegisteredBroker is not { } source)
        {
            HubServiceList.ItemsSource = Array.Empty<string>();
            HubCountBadge.Text = "0";
            HubEmptyHint.Text = "本机 daemon 未连接。连接后可自动列出已登记的远端服务。";
            HubEmptyHint.Visibility = Visibility.Visible;
            HubRegistryStatus.Text = "本机 daemon 未连接";
            return;
        }

        loading = true;
        HubRefreshButton.IsEnabled = false;
        HubRegistryStatus.Text = "正在读取已登记服务…";
        try
        {
            using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            var registry = await DaemonClient.ReadMonitorRegistry(cancel.Token);
            if (version != refreshVersion || owner.RegisteredBroker != source) return;
            var aliases = registry.Entries.Select(entry => entry.Alias).ToArray();
            HubServiceList.ItemsSource = aliases;
            HubCountBadge.Text = aliases.Length.ToString();
            HubEmptyHint.Visibility = aliases.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
            HubEmptyHint.Text = "本机尚未登记任何远端 daemon 服务。";
            HubRegistryStatus.Text = aliases.Length == 0
                ? "本机在线 · 暂无登记服务"
                : $"已发现 {aliases.Length} 个登记服务 · 点击下方卡片进入对应工作区";
        }
        catch (Exception ex)
        {
            if (version != refreshVersion) return;
            HubServiceList.ItemsSource = Array.Empty<string>();
            HubCountBadge.Text = "0";
            HubEmptyHint.Visibility = Visibility.Visible;
            HubEmptyHint.Text = "暂时无法读取登记服务列表，仍可直接点击下方入口尝试连接。";
            HubRegistryStatus.Text = DaemonClient.MonitorFailure(ex).Message();
        }
        finally
        {
            loading = false;
            HubRefreshButton.IsEnabled = true;
        }
    }

    private void RefreshClick(object sender, RoutedEventArgs e) => _ = RefreshAsync();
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
