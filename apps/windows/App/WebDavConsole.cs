using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private int webDavRead;
    private WebDavDatasetPanel? localWebDavPanel;
    private DaemonClient? localWebDavClient;
    private CancellationTokenSource? localWebDavLifetime;
    private bool localWebDavLoading;

    private bool WebDavOperationBusy => (localWebDavPanel?.IsBusy == true) || localWebDavLoading || WebDavQuickSyncBusy || AutoBackupBusy;
    private bool HasWebDavDraft => localWebDavPanel?.HasUnsavedDraft == true;

    private async Task EnsureLocalWebDavLoaded(DaemonClient source)
    {
        if (closed || exiting || closeDialog) return;
        if (localWebDavClient == source && localWebDavPanel != null)
        {
            WebDavDatasetHost.Visibility = Visibility.Visible;
            WebDavDisconnectedCard.Visibility = Visibility.Collapsed;
            PaintWebDav();
            return;
        }
        if (localWebDavLoading && localWebDavClient == source) return;

        DisposeLocalWebDavPanel();
        int generation = webDavRead;
        var hostLifetime = review?.Token ?? CancellationToken.None;
        var panelLifetime = CancellationTokenSource.CreateLinkedTokenSource(hostLifetime);
        localWebDavClient = source;
        localWebDavLifetime = panelLifetime;
        localWebDavLoading = true;
        PaintWebDav();

        bool Current() => !closed && !exiting && !closeDialog && client == source &&
            webDavRead == generation && !panelLifetime.IsCancellationRequested;
        try
        {
            if (!source.Endpoint.IsLoopback)
                throw new InvalidOperationException("请连接本机 daemon 后使用 WebDAV 同步。");

            var health = await source.ReadLocalMonitorHealth(panelLifetime.Token);
            if (!Current()) return;
            var route = await source.BindLocalDataset(panelLifetime.Token, health);
            if (!Current()) return;

            var journal = new DatasetJournal(source.BackupConfigDirectory);
            var panel = new WebDavDatasetPanel(source, route, journal, Current,
                () => DatasetApplied(source), panelLifetime.Token, autoBackupProfile,
                () => OnLocalWebDavAutoBackupChanged(source),
                () => ClearAutoBackupAttention(resumeIfScheduled: true));
            localWebDavPanel = panel;
            WebDavDatasetHost.Content = panel.Root;
            WebDavDatasetHost.Visibility = Visibility.Visible;
            WebDavDisconnectedCard.Visibility = Visibility.Collapsed;
            PaintWebDav();
            SettingsOverlayViewHost.DispatcherQueue.TryEnqueue(HookSettingsComposition);
            await panel.LoadAsync(preserveDraft: false);
        }
        catch (Exception error)
        {
            if (Current())
            {
                localWebDavPanel = null;
                localWebDavClient = null;
                WebDavDatasetHost.Content = null;
                WebDavDatasetHost.Visibility = Visibility.Collapsed;
                WebDavDisconnectedCard.Visibility = Visibility.Visible;
                autoBackupNotice = DatasetModel.Error(error);
                ShowText(WebDavNotice, autoBackupNotice);
            }
        }
        finally
        {
            if (webDavRead == generation) localWebDavLoading = false;
            if (!closed && localWebDavLifetime == panelLifetime && localWebDavPanel == null)
            {
                try { panelLifetime.Cancel(); } catch { }
                panelLifetime.Dispose();
                localWebDavLifetime = null;
            }
            if (!closed) PaintWebDav();
        }
    }

    private void OnLocalWebDavAutoBackupChanged(DaemonClient source)
    {
        if (closed || autoBackupSource != source) return;
        ReloadAutoBackupPreference();
        if (autoBackupPreference.Dataset != null && autoBackupPreference.Scheduled)
            autoSchedule.Note("启用检查");
        PaintAutoBackup();
    }

    private async Task DatasetApplied(DaemonClient source)
    {
        if (closed || client != source) return;
        await RefreshRuntimeAfterConfigChangeAsync(source, "WebDAV V2");
        if (closed || client != source) return;
        QueueHostContextSummaries(refresh: true);
        refreshSyncedContext?.Invoke();
    }

    private void DisposeLocalWebDavPanel()
    {
        localWebDavLoading = false;
        localWebDavClient = null;
        localWebDavPanel?.CancelAndDispose();
        localWebDavPanel = null;
        if (localWebDavLifetime is { } lifetime)
        {
            try { lifetime.Cancel(); } catch { }
            lifetime.Dispose();
            localWebDavLifetime = null;
        }
        WebDavDatasetHost.Content = null;
        WebDavDatasetHost.Visibility = Visibility.Collapsed;
        WebDavDisconnectedCard.Visibility = Visibility.Visible;
    }

    private void ResetWebDavState()
    {
        webDavRead++;
        DisposeLocalWebDavPanel();
        BindAutoBackupClient(null);
    }

    private void PaintWebDav() => PaintAutoBackup();
}
