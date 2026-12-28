using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

/// <summary>
/// WA04 C6: after a config import, snapshot/template restore, WebDAV restore or an SSE
/// <c>config_changed</c> notification, re-read every runtime view that a config mutation can
/// invalidate: host inventory, groups, proxies, connection state, risk/redact/highlight/webhook
/// rules, recording settings, Gate and approval posture, and the execution/tasks entry points.
/// Never touches Playbook drafts, expected_target / expected_playbook bindings or running jobs.
/// </summary>
public sealed partial class MainWindow
{
    private DispatcherTimer? configRefreshTimer;
    private int runtimeRefreshSeq;

    private void ScheduleRuntimeRefreshAfterConfigChange(ReviewConnection connection)
    {
        if (closed || !IsCurrentReview(connection)) return;
        InvalidateManagementReferences(ReferencesStale);
        if (configRefreshTimer == null)
        {
            configRefreshTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1000) };
            configRefreshTimer.Tick += (_, _) =>
            {
                configRefreshTimer?.Stop();
                if (!closed && client is { } source)
                    _ = RefreshRuntimeAfterConfigChangeAsync(source, "SSE config_changed");
            };
        }
        // Restarting the single timer coalesces bursts of config_changed events into one refresh.
        configRefreshTimer.Stop();
        configRefreshTimer.Start();
    }

    internal async Task RefreshRuntimeAfterConfigChangeAsync(DaemonClient source, string reason,
        bool reloadSnapshots = false, bool clearImportPreview = false)
    {
        if (closed || client != source) return;
        int seq = ++runtimeRefreshSeq;
        algoState = null;
        redactRules = [];
        webhookConfig = null;
        webhookSecretKept = null;
        highlightRules = [];
        algoNotice = redactNotice = webhookNotice = highlightNotice = null;
        if (clearImportPreview)
        {
            configBundle = null;
            configPreview = null;
            configPreviewPath = null;
            configPreviewHash = null;
            configNotice = reason + "：已清除旧导入预览并重新读取运行时配置。";
            configReadback = null;
        }

        // 1. Re-discover (read-only: never starts a second daemon) so hosts, connections and Gate
        //    summary reflect the daemon's current inventory; concurrently await in-flight reads.
        try { await DiscoverHosts(allowStart: false); }
        catch (Exception) { /* DiscoverHosts reports its own status */ }
        if (closed || client != source) return;
        int clientPid = source.Pid;
        if (seq != runtimeRefreshSeq) return; // A newer refresh superseded this one.

        // 2. Host groups and management directory, plus explicit proxy list refresh.
        if (review is { } connection && connection.Client == source) await ReadReview(connection);
        await LoadManagement(source, directoryOnly: false);
        try
        {
            var proxies = await source.Proxies(CancellationToken.None);
            if (closed || client != source || seq != runtimeRefreshSeq) return;
            SetItems(ProxyList, proxies, (ProxyList.SelectedItem as HostProxy)?.Id, item => item.Id);
            if (ExecutionWindow.Open is { } execWindow)
                execWindow.RefreshOpenHosts(inventory?.Hosts ?? [], proxies);
        }
        catch (Exception)
        {
            if (closed || client != source) return;
        }

        // 3. Recording settings, algorithm/redaction/highlight/webhook rules, approval posture and Gate.
        await LoadRecordings(source);
        if (!closed && client == source) PaintRecordings();
        if (algoState == null || AlgoFromFields() == algoState.Prefs) await LoadAlgo(source);
        await LoadRedact(source);
        await LoadHighlight(source);
        if (!IsWebhookDraftDirty()) await LoadWebhook(source);
        if (closed || client != source || client.Pid != clientPid) return;
        PaintRules();
        PaintConfig();

        if (reloadSnapshots || settingsCategory is "config" or "webdav")
        {
            try { await LoadSnapshots(source); } catch (Exception) { }
        }
        if (settingsCategory == "webdav") { try { await LoadWebDav(source); } catch (Exception) { } }

        // Approval posture and Gate are re-read from the daemon, never assumed unchanged.
        _ = LoadApprovalMode(source);
        if (review is { } live && live.Client == source) await ReadReview(live);
        if (inventory != null && client == source)
        {
            inventory = inventory with { Paused = review?.Snapshot?.Gate.Paused ?? inventory.Paused };
            UpdateService();
        }
        _ = RefreshJobs(force: true);
        PaintRules();
        PaintWebDav();
    }
}
