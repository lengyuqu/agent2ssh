using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Agent2SSHNative;

/// <summary>
/// Shared file actions offered from the terminal file panel: ordered remote batch operations
/// and daemon-owned background transfers. The host/jump/proxy route is frozen before opening
/// the operation and re-verified against the daemon, so an edited profile cannot turn a
/// confirmed operation into a request for another target.
/// </summary>
public sealed partial class MainWindow
{
    private bool SharedFileHostCurrent(TerminalPane tab)
    {
        if (tab.Host == null) return false;
        var current = inventory?.Hosts.FirstOrDefault(host => host.Name == tab.Session.Alias);
        if (current == null || !SharedHostRoute.SameConnection(current, tab.Host))
        {
            ReportFileStatus(tab, "主机连接配置自终端打开后已变化，请重新打开终端后再使用共享文件操作");
            return false;
        }
        return true;
    }

    internal void OpenSharedFileMenu(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || !FilesVisible(tab) || client is not { } source) return;
        var files = tab.Files;
        var menu = new MenuFlyout();
        var heading = new MenuFlyoutItem { Text = "共享文件操作", IsEnabled = false };
        AutomationProperties.SetAutomationId(heading, "SharedFilesMenuHeading");
        menu.Items.Add(heading);
        bool any = false;
        if (source.Supports("sftp.batch"))
        {
            any = true;
            var selected = SelectedFiles(FileRemoteList);
            var item = new MenuFlyoutItem
            {
                Text = "远程文件批处理…",
                IsEnabled = !files.Working && files.Remote.Settled && selected.Length is > 0 and <= 32
            };
            AutomationProperties.SetAutomationId(item, "SharedFileBatchItem");
            item.Click += async (_, _) => await PrepareSharedBatch(tab, selected);
            menu.Items.Add(item);
        }
        if (source.Supports("sftp.managed_transfers"))
        {
            any = true;
            var local = SelectedFiles(FileLocalList);
            var remote = SelectedFiles(FileRemoteList);
            var upload = new MenuFlyoutItem
            {
                Text = "后台上传所选文件…",
                IsEnabled = !files.Working && files.Local.Settled && files.Remote.Settled &&
                    local.Length == 1 && local[0].Regular
            };
            AutomationProperties.SetAutomationId(upload, "SharedFileManagedUpload");
            upload.Click += async (_, _) => await StartManagedFromPanel(tab, upload: true);
            menu.Items.Add(upload);
            var download = new MenuFlyoutItem
            {
                Text = "后台下载所选文件…",
                IsEnabled = !files.Working && files.Local.Settled && files.Remote.Settled &&
                    remote.Length == 1 && remote[0].Regular
            };
            AutomationProperties.SetAutomationId(download, "SharedFileManagedDownload");
            download.Click += async (_, _) => await StartManagedFromPanel(tab, upload: false);
            menu.Items.Add(download);
        }
        if (source.Supports("sftp.managed_exchange"))
        {
            any = true;
            var remoteSelected = SelectedFiles(FileRemoteList);
            var exchange = new MenuFlyoutItem
            {
                Text = "复制到其他主机…",
                IsEnabled = !files.Working && files.Remote.Settled && remoteSelected.Length > 0 &&
                    remoteSelected.All(entry => entry.Transferable)
            };
            AutomationProperties.SetAutomationId(exchange, "SharedFileCrossHostCopy");
            exchange.Click += async (_, _) => await StartCrossHostCopy(tab);
            menu.Items.Add(exchange);
        }
        else if (source.Supports("sftp.managed_transfers"))
        {
            any = true;
            var disabled = new MenuFlyoutItem
            {
                Text = "复制到其他主机…（当前 daemon 未声明 sftp.managed_exchange）",
                IsEnabled = false
            };
            AutomationProperties.SetAutomationId(disabled, "SharedFileCrossHostCopyDisabled");
            menu.Items.Add(disabled);
        }
        if (!any)
        {
            menu.Items.Add(new MenuFlyoutItem
            {
                Text = "当前 daemon 未声明 sftp.batch / sftp.managed_transfers 能力",
                IsEnabled = false
            });
        }
        menu.ShowAt(SharedFilesButton, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight });
    }

    private async Task PrepareSharedBatch(TerminalPane tab, TerminalFileEntry[] entries)
    {
        if (client is not { } source || !source.Supports("sftp.batch") || entries.Length is 0 or > 32) return;
        if (!SharedFileHostCurrent(tab)) return;
        try
        {
            var hosts = inventory?.Hosts ?? [];
            var proxies = await source.Proxies(CancellationToken.None);
            if (closed || client != source) return;
            var route = SharedHostRoute.Create(tab.Session.Alias, hosts, proxies) ??
                throw new InvalidOperationException("主机或跳板/代理配置无法解析");
            SharedFileBatchWindow.Show(source, route, tab.Files.Remote.Path, entries);
        }
        catch (Exception error) { ReportFileStatus(tab, $"无法打开批处理 · {SharedCoreModel.ErrorText(error)}"); }
    }

    private async Task StartManagedFromPanel(TerminalPane tab, bool upload)
    {
        if (client is not { } source || !source.Supports("sftp.managed_transfers") ||
            tab.Files.Working || !SharedFileHostCurrent(tab)) return;
        var files = tab.Files;
        try
        {
            string operation, remotePath, localPath;
            bool replace;
            if (upload)
            {
                if (SelectedFiles(FileLocalList) is not [var local] || !local.Regular)
                    throw new InvalidOperationException("请选择一个本机常规文件");
                var existing = files.Remote.Entries.FirstOrDefault(item => item.Name == local.Name);
                if (existing != null && !existing.Regular)
                    throw new InvalidOperationException($"远端已有同名目录或链接 · {local.Name}");
                operation = "upload";
                localPath = WindowsTerminalFiles.Join(false, files.Local.Path, local.Name);
                remotePath = WindowsTerminalFiles.Join(true, files.Remote.Path, local.Name);
                replace = existing != null;
            }
            else
            {
                if (SelectedFiles(FileRemoteList) is not [var remote] || !remote.Regular)
                    throw new InvalidOperationException("请选择一个远端常规文件");
                var existing = files.Local.Entries.FirstOrDefault(item =>
                    StringComparer.OrdinalIgnoreCase.Equals(item.Name, remote.Name));
                if (existing != null && !existing.Regular)
                    throw new InvalidOperationException($"本机已有同名目录或链接 · {remote.Name}");
                operation = "download";
                remotePath = WindowsTerminalFiles.Join(true, files.Remote.Path, remote.Name);
                localPath = WindowsTerminalFiles.Join(false, files.Local.Path, remote.Name);
                replace = existing != null;
            }
            await ManagedTransferDialog(tab.Session.Alias, operation, remotePath, localPath, replace);
        }
        catch (Exception error) { ReportFileStatus(tab, error.Message); }
    }
}
