using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private void PaintWorkspaceOnboarding()
    {
        if (WorkspaceWelcome == null || closed) return;
        var state = WorkspaceLayout.HostState(finding != null, inventory?.Hosts.Length, rediscoverFailures > 0);
        bool empty = state == WorkspaceHostState.Empty;
        WorkspaceWelcome.Visibility = currentPane == null && state is not (WorkspaceHostState.Configured or WorkspaceHostState.Waiting)
            ? Visibility.Visible : Visibility.Collapsed;
        WorkspaceFirstUse.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        WorkspaceWelcomeTitle.Text = state switch
        {
            WorkspaceHostState.Loading => "正在读取主机…",
            WorkspaceHostState.Failed => "无法读取主机",
            WorkspaceHostState.Empty => "添加第一台 SSH 主机",
            _ => ""
        };
        WorkspaceWelcomeDetail.Text = state switch
        {
            WorkspaceHostState.Loading => "正在连接本地 daemon 并读取主机清单。",
            WorkspaceHostState.Empty => "填写 SSH 连接信息，或导入已有配置。",
            WorkspaceHostState.Failed => Service.Text,
            _ => ""
        };
        WorkspaceRetry.Visibility = state == WorkspaceHostState.Failed ? Visibility.Visible : Visibility.Collapsed;
        bool canImportSsh = client?.Supports("hosts.import_path") == true;
        bool canImportNetcatty = client?.Supports("netcatty.import") == true;
        WorkspaceAddHost.IsEnabled = !managementBusy && client?.Supports("hosts.write") == true;
        WorkspaceImport.IsEnabled = !managementBusy && (canImportSsh || canImportNetcatty);
        WorkspaceImport.Content = canImportSsh ? "导入 OpenSSH 配置…" :
            canImportNetcatty ? "导入 Netcatty 备份…" : "导入配置…";
    }

    private void WorkspaceImportClick(object sender, RoutedEventArgs e)
    {
        if (client?.Supports("hosts.import_path") == true) ImportHosts(sender, e);
        else if (client?.Supports("netcatty.import") == true) ImportNetcatty(sender, e);
    }
}
