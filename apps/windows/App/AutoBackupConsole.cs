using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly AutoBackupSchedule autoSchedule = new(TimeProvider.System);
    private DispatcherQueueTimer? autoBackupTimer;
    private DaemonClient? autoBackupSource;
    private AutoBackupProfile? autoBackupProfile;
    private AutoBackupPreference autoBackupPreference = AutoBackupPreference.Off;
    private string? autoBackupNotice, autoBackupStorageError;
    private bool autoBackupNeedsDeletionReview;
    private int autoBackupConflictCount;
    internal bool AutoBackupBusy { get; private set; }
    private bool WebDavSyncUnknown => autoBackupSource is { } source &&
        new DatasetJournal(source.BackupConfigDirectory).HasUnresolvedOperation();

    private bool AutoBackupCanRead => !closed && !exiting && !closeDialog &&
        autoBackupSource != null && client == autoBackupSource && review is { Unreachable: false };

    internal void InitializeAutoBackup()
    {
        if (autoBackupTimer != null) return;

        autoBackupTimer = DispatcherQueue.CreateTimer();
        autoBackupTimer.Interval = autoSchedule.NextTick;
        autoBackupTimer.Tick += AutoBackupTick;
        BindAutoBackupClient(client);
        autoBackupTimer.Start();
        PaintAutoBackup();
    }

    internal void StopAutoBackup()
    {
        if (autoBackupTimer == null) return;
        autoBackupTimer.Stop();
        autoBackupTimer.Tick -= AutoBackupTick;
        autoBackupTimer = null;
        BindAutoBackupClient(null);
    }

    private void BindAutoBackupClient(DaemonClient? source)
    {
        if (autoBackupSource != null) autoBackupSource.BackupConfigurationChanged -= OnAutoBackupMutation;
        autoBackupSource = null;
        autoSchedule.Configure(false);
        autoBackupNotice = null;
        autoBackupNeedsDeletionReview = false;
        autoBackupConflictCount = 0;
        if (source != null)
        {
            autoBackupProfile = null;
            autoBackupPreference = AutoBackupPreference.Off;
            autoBackupStorageError = null;
        }
        if (autoBackupTimer == null || source?.Endpoint.IsLoopback != true) return;

        autoBackupSource = source;
        source.BackupConfigurationChanged += OnAutoBackupMutation;
        try
        {
            autoBackupProfile = new AutoBackupProfile(source.BackupConfigDirectory);
            ReloadAutoBackupPreference();
            if (autoBackupPreference.Scheduled) autoSchedule.Note("启动检查");
        }
        catch (Exception error) when (error is InvalidDataException or IOException or UnauthorizedAccessException or ArgumentException)
        {
            AutoBackupStorageFailed();
        }
    }

    private void OnAutoBackupMutation(DaemonClient source, string reason) => DispatcherQueue.TryEnqueue(() =>
    {
        if (source != autoBackupSource) return;
        NotifyBackupChange(reason);
    });

    internal void NotifyBackupChange(string reason)
    {
        if (autoBackupTimer == null || autoBackupSource == null || client != autoBackupSource || closed || exiting) return;
        if (review?.Live == true && autoBackupSource.Supports(AutoBackupSchedule.ChangeCapability)) return;
        autoSchedule.Note(reason);
    }

    private void ReloadAutoBackupPreference()
    {
        if (autoBackupProfile is not { } profile) return;
        try
        {
            var current = profile.Read();
            if ((current with { Scope = null }) != (autoBackupPreference with { Scope = null }) ||
                !(current.Scope ?? []).SequenceEqual(autoBackupPreference.Scope ?? []))
            {
                autoBackupNotice = null;
                autoBackupNeedsDeletionReview = false;
                autoBackupConflictCount = 0;
            }
            AdoptAutoBackupPreference(current);
        }
        catch (Exception error) when (error is InvalidDataException or IOException or UnauthorizedAccessException)
        {
            AutoBackupStorageFailed();
        }
    }

    private void AdoptAutoBackupPreference(AutoBackupPreference preference)
    {
        autoBackupStorageError = null;
        autoBackupPreference = preference;
        autoSchedule.Configure(autoBackupSource != null && preference.Scheduled);
    }

    private void AutoBackupStorageFailed()
    {
        autoBackupStorageError = "无法读取或保存本配置目录的自动备份状态。请检查目录权限或其他窗口中的备份任务。";
        autoSchedule.Configure(false);
    }

    internal void ClearAutoBackupAttention(bool resumeIfScheduled)
    {
        autoBackupNeedsDeletionReview = false;
        autoBackupConflictCount = 0;
        if (resumeIfScheduled && autoBackupPreference.Scheduled)
            autoSchedule.Note("确认后恢复");
        PaintAutoBackup();
    }

    private void PaintAutoBackup()
    {
        var text = autoBackupStorageError ?? autoBackupNotice ??
            (autoBackupPreference.Scheduled ? "自动同步已开启" : "自动同步已关闭");
        if (localWebDavPanel != null)
        {
            localWebDavPanel.SetAutoBackupNotice(text);
            localWebDavPanel.SetAutoBackupAttention(autoBackupNeedsDeletionReview, autoBackupConflictCount);
        }
        else
            ShowText(WebDavNotice, text);
    }

    private async void AutoBackupTick(DispatcherQueueTimer sender, object args)
    {
        var interval = autoSchedule.NextTick;
        if (sender.Interval != interval) sender.Interval = interval;
        if (closed || exiting || closeDialog) return;
        if (!WebDavOperationBusy && !HasWebDavDraft && !autoBackupNeedsDeletionReview &&
            AutoBackupCanRead && (!editDialogOpen || refreshSyncedContext != null) && gateDialog == null &&
            autoSchedule.Take() is { } reason)
        {
            await RunAutoBackup(reason);
        }
        else if (SettingsWebDavPane.Visibility == Visibility.Visible) PaintAutoBackup();
    }
    private bool AutoBackupCurrent(DaemonClient source, CancellationToken ct) => autoBackupTimer != null &&
        AutoBackupCanRead && client == source && !ct.IsCancellationRequested;

    private async Task RunAutoBackup(string reason)
    {
        if (autoBackupSource is not { } source || autoBackupProfile is not { } profile || review is not { } connection)
            return;
        var ct = connection.Token;
        AutoBackupBusy = true;
        autoBackupNotice = $"正在核对自动备份目标（{reason}）…";
        PaintWebDav();
        try
        {
            using var lease = profile.Lock();
            var current = lease.Read();
            if (!current.Scheduled)
            {
                AdoptAutoBackupPreference(current);
                autoBackupNotice = null;
                return;
            }
            if (current.Dataset.HasValue)
            {
                await RunDatasetAutoBackup(source, lease, current, reason, ct);
                return;
            }
        }
        catch (Exception error)
        {
            if (AutoBackupCurrent(source, ct)) autoBackupNotice = DatasetModel.Error(error);
        }
        finally
        {
            AutoBackupBusy = false;
            if (!closed)
            {
                PaintWebDav();
                if (localWebDavPanel != null && !localWebDavPanel.IsBusy && !localWebDavPanel.HasUnsavedDraft &&
                    SettingsWebDavPane.Visibility == Visibility.Visible)
                {
                    _ = localWebDavPanel.RefreshStatusIfIdleAsync();
                }
            }
        }
    }

    private async Task RunDatasetAutoBackup(DaemonClient source, AutoBackupProfile.Lease lease,
        AutoBackupPreference consent, string reason, CancellationToken ct)
    {
        try
        {
            var route = await source.BindLocalDataset(ct);
            var config = await source.DatasetConfigView(route, ct);
            if (!AutoBackupCurrent(source, ct)) return;
            if (config == null || consent.Target != config.ExpectedTarget.Fingerprint ||
                consent.DatasetService != route.ServiceBinding)
            {
                var paused = consent with { Pause = AutoBackupPause.TargetChanged };
                lease.Save(paused);
                AdoptAutoBackupPreference(paused);
                autoBackupNotice = "V2 自动同步已暂停。请在 V2 核对目标和范围并重新启用。";
                return;
            }
            var journal = new DatasetJournal(source.BackupConfigDirectory);
            if (journal.Read() is { } pending)
            {
                autoBackupNotice = $"V2 自动同步暂停。请在原目标回查操作 {pending.OperationId}。";
                return;
            }
            if (!config.Ready)
            {
                autoBackupNotice = "V2 自动同步暂停。请启用目标并保存同步口令。";
                return;
            }
            var target = config.ExpectedTarget;
            var plan = await source.PlanDataset(route, new("sync", target, consent.Scope!, consent.Dataset), ct);
            if (!AutoBackupCurrent(source, ct)) return;
            if (plan.Changes.Deletions > 0)
            {
                autoBackupNeedsDeletionReview = true;
                autoBackupConflictCount = plan.Changes.Conflicts;
                autoBackupNotice = "V2 计划包含删除，自动同步已暂停。请在设置中预览并确认后继续。";
                return;
            }
            if (!plan.Changes.HasChanges)
            {
                if (plan.Changes.Conflicts > 0)
                {
                    autoBackupConflictCount = plan.Changes.Conflicts;
                    autoBackupNotice = $"检测到 {plan.Changes.Conflicts} 项同步冲突，请在设置中预览并处理。";
                }
                else
                {
                    autoBackupConflictCount = 0;
                    autoBackupNotice = $"V2 {reason} · 已是最新";
                }
                return;
            }
            if (await source.DatasetConfigView(route, ct) != config) throw new DaemonInstanceChangedException();
            if (!AutoBackupCurrent(source, ct)) return;
            var request = plan.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow);
            var receipt = await journal.Apply(source, route, target, request, ct);
            if (!AutoBackupCurrent(source, ct)) return;
            autoBackupNeedsDeletionReview = false;
            autoBackupConflictCount = receipt.Remaining.Conflicts;
            autoBackupNotice = receipt.Display;
            if (receipt.Applied) await DatasetApplied(source);
        }
        catch (Exception error)
        {
            if (!AutoBackupCurrent(source, ct)) return;
            if (error is DaemonApiException { Code: "target_changed" or "remote_missing" })
            {
                var paused = consent with { Pause = AutoBackupPause.TargetChanged };
                lease.Save(paused);
                AdoptAutoBackupPreference(paused);
            }
            autoBackupNotice = DatasetModel.Error(error);
        }
    }

}
