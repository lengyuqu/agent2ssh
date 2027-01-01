using System;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal bool WebDavQuickSyncBusy { get; private set; }
    internal bool WebDavQuickSyncUnknown { get; private set; }

    internal async void OpenWebDavQuickSync()
    {
        if (closed || exiting || closeDialog || WebDavQuickSyncBusy) return;
        ClosePalette();
        if (WebDavOperationBusy || editDialogOpen || gateDialog != null)
        {
            ReportWebDavQuickSync("请先完成当前操作，再打开 WebDAV 立即同步。");
            return;
        }
        if (client is not { Endpoint.IsLoopback: true } source)
        {
            ReportWebDavQuickSync("请连接本机 daemon 后使用 WebDAV 立即同步。", openSettings: client == null);
            return;
        }

        WebDavQuickSyncBusy = true;
        PaintWebDav();
        var lifecycle = review?.Token ?? CancellationToken.None;
        int generation = webDavRead;
        bool Current() => !closed && !exiting && !closeDialog && client == source &&
            webDavRead == generation && !lifecycle.IsCancellationRequested;
        try
        {
            var health = await source.ReadLocalMonitorHealth(lifecycle);
            if (!Current()) return;
            var route = await source.BindLocalDataset(lifecycle, health);
            if (Current()) await ShowLocalDataset(source, route, Current, lifecycle);
        }
        catch (Exception error)
        {
            if (Current()) ReportWebDavQuickSync(DatasetModel.Error(error));
        }
        finally
        {
            WebDavQuickSyncBusy = false;
            if (Current())
            {
                try { WebDavQuickSyncUnknown = new DatasetJournal(source.BackupConfigDirectory).Read() != null; }
                catch (Exception) { WebDavQuickSyncUnknown = true; }
                PaintWebDav();
            }
        }
    }

    private void ReportWebDavQuickSync(string notice, bool openSettings = false)
    {
        if (closed || exiting || closeDialog) return;
        if (openSettings) OpenSettings("webdav");
        SetStatusMessage(notice);
        if (!remotePage && !TerminalContentVisible && !settingsOpen) WorkspaceHostNotice.Text = notice;
        ShowText(WebDavNotice, notice);
    }
}
