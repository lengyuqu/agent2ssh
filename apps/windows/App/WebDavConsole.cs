using System;
using System.Net;
using System.Net.Http;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;
public sealed partial class MainWindow
{
    private int webDavRead;
    private bool WebDavOperationBusy => WebDavQuickSyncBusy || AutoBackupBusy;

    private async Task ShowLocalDataset(DaemonClient source, DatasetRoute route, Func<bool> current,
        CancellationToken ct)
    {
        if (DialogXamlRoot() is not { } root) return;
        var journal = new DatasetJournal(source.BackupConfigDirectory);
        var dialog = new WebDavDatasetDialog(source, route, journal, root, current,
            () => DatasetApplied(source), ct, autoBackupProfile);
        await dialog.Show();
        if (autoBackupSource == source)
        {
            ReloadAutoBackupPreference();
            if (autoBackupPreference.Dataset != null && autoBackupPreference.Scheduled) autoSchedule.Note("启用检查");
        }
    }

    private async Task DatasetApplied(DaemonClient source)
    {
        if (closed || client != source) return;
        await RefreshRuntimeAfterConfigChangeAsync(source, "WebDAV V2");
        if (closed || client != source) return;
        QueueHostContextSummaries(refresh: true);
        refreshSyncedContext?.Invoke();
    }

    private void ResetWebDavState()
    {
        webDavRead++;
        BindAutoBackupClient(null);
        WebDavQuickSyncUnknown = false;
    }

    private void PaintWebDav() => PaintAutoBackup();
}
