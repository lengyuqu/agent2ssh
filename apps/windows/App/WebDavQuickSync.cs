namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal bool WebDavQuickSyncBusy { get; private set; }

    internal void OpenWebDavQuickSync()
    {
        if (closed || exiting || closeDialog) return;
        ClosePalette();
        if (editDialogOpen || gateDialog != null)
        {
            ReportWebDavQuickSync("请先完成当前操作，再打开 WebDAV 同步。");
            return;
        }
        if (client is not { Endpoint.IsLoopback: true })
        {
            ReportWebDavQuickSync("请连接本机 daemon 后使用 WebDAV 同步。", openSettings: true);
            return;
        }
        OpenSettings("webdav");
    }

    private void ReportWebDavQuickSync(string notice, bool openSettings = false)
    {
        if (closed || exiting || closeDialog) return;
        if (openSettings) OpenSettings("webdav");
        SetStatusMessage(notice);
        if (!remotePage && !TerminalContentVisible && !settingsOpen) WorkspaceHostNotice.Text = notice;
        autoBackupNotice = notice;
        PaintAutoBackup();
    }
}
