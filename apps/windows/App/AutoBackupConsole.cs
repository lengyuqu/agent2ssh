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
    private AutoBackupPreference? autoBackupReviewed;
    private string? autoBackupNotice, autoBackupStorageError;
    private StackPanel? autoBackupPanel;
    private Button? autoBackupToggle, autoBackupReview, autoBackupAcknowledge;
    private TextBlock? autoBackupStatus;

    internal bool AutoBackupBusy { get; private set; }
    internal bool AutoBackupUnknown => autoBackupPreference.Pause == AutoBackupPause.OutcomeUnknown;

    private bool AutoBackupCanRead => !closed && !exiting && !closeDialog &&
        autoBackupSource != null && client == autoBackupSource && review is { Unreachable: false };

    internal void InitializeAutoBackup()
    {
        if (autoBackupTimer != null) return;

        autoBackupPanel = new StackPanel { Spacing = 6, Margin = new Thickness(0, 4, 0, 4) };
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        autoBackupToggle = new Button { IsEnabled = false };
        autoBackupReview = new Button { Content = "只读回查同步状态", Visibility = Visibility.Collapsed };
        autoBackupAcknowledge = new Button { Content = "核对后保持关闭…", Visibility = Visibility.Collapsed };
        autoBackupStatus = new TextBlock { TextWrapping = TextWrapping.Wrap, FontSize = 12 };
        AutomationProperties.SetAutomationId(autoBackupPanel, "WebDavAutoBackupPanel");
        AutomationProperties.SetAutomationId(autoBackupToggle, "WebDavAutoBackupToggle");
        AutomationProperties.SetAutomationId(autoBackupReview, "WebDavAutoBackupReview");
        AutomationProperties.SetAutomationId(autoBackupAcknowledge, "WebDavAutoBackupAcknowledge");
        AutomationProperties.SetAutomationId(autoBackupStatus, "WebDavAutoBackupStatus");
        AutomationProperties.SetLiveSetting(autoBackupStatus, AutomationLiveSetting.Polite);
        autoBackupToggle.Click += ChangeAutoBackupClick;
        autoBackupReview.Click += ReviewAutoBackupClick;
        autoBackupAcknowledge.Click += AcknowledgeAutoBackupClick;
        controls.Children.Add(autoBackupToggle);
        controls.Children.Add(autoBackupReview);
        controls.Children.Add(autoBackupAcknowledge);
        autoBackupPanel.Children.Add(UiTheme.SettingsSectionTitle("自动备份与同步"));
        var autoBody = Form(controls, autoBackupStatus);
        autoBody.Padding = new Thickness(16, 12, 16, 12);
        autoBackupPanel.Children.Add(UiTheme.SettingsGroup(autoBody));
        var host = WebDavControls.Parent as Panel ?? SettingsWebDavPane;
        int at = host.Children.IndexOf(WebDavControls);
        host.Children.Insert(at >= 0 ? at : host.Children.Count, autoBackupPanel);

        autoBackupTimer = DispatcherQueue.CreateTimer();
        autoBackupTimer.Interval = TimeSpan.FromMilliseconds(350);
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
        autoBackupReviewed = null;
        autoBackupNotice = null;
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
            if (autoBackupPreference.Dataset.HasValue || source.Supports("webdav.host_context.v1")) autoSchedule.Note("启动检查");
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
        {
            AutoBackupStorageFailed();
        }
    }

    private void OnAutoBackupMutation(DaemonClient source, string reason) => DispatcherQueue.TryEnqueue(() =>
    {
        if (source == autoBackupSource) NotifyBackupChange(reason);
    });

    internal void NotifyBackupChange(string reason)
    {
        if (autoBackupTimer == null || autoBackupSource == null || client != autoBackupSource || closed || exiting) return;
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
                if (current != autoBackupReviewed) autoBackupReviewed = null;
            }
            AdoptAutoBackupPreference(current);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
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

    private void PaintAutoBackup()
    {
        if (autoBackupPanel == null || autoBackupToggle == null || autoBackupReview == null ||
            autoBackupAcknowledge == null || autoBackupStatus == null) return;
        autoBackupPanel.Visibility = client is { Endpoint.IsLoopback: false } ? Visibility.Collapsed : Visibility.Visible;
        var preference = autoBackupPreference;
        bool unknown = preference.Pause == AutoBackupPause.OutcomeUnknown;
        bool enable = !preference.Scheduled && (!unknown || autoBackupReviewed == preference);
        string action = preference.Scheduled ? "关闭自动备份" : unknown ? "核对后重新启用…" : "启用自动备份…";
        if (!Equals(autoBackupToggle.Content, action)) autoBackupToggle.Content = action;
        autoBackupToggle.IsEnabled = !WebDavOperationBusy && !editDialogOpen && gateDialog == null &&
            autoBackupProfile != null && (preference.Dataset.HasValue ? preference.Scheduled : !enable
                ? preference.Scheduled
                : AutoBackupCanRead && !WebDavFormEdited() && !webDavNeedsRefresh &&
                    autoBackupSource!.Supports("webdav.expected_target") && webDavView is { } view && WebDavModel.UploadBlock(view) == null);
        autoBackupReview.Visibility = unknown && autoBackupReviewed != preference ? Visibility.Visible : Visibility.Collapsed;
        autoBackupReview.IsEnabled = !WebDavOperationBusy && AutoBackupCanRead;
        autoBackupAcknowledge.Visibility = unknown && autoBackupReviewed == preference ? Visibility.Visible : Visibility.Collapsed;
        autoBackupAcknowledge.IsEnabled = !WebDavOperationBusy && !editDialogOpen && gateDialog == null;

        string status = AutoBackupBusy ? autoBackupNotice ?? "正在核对自动备份目标…" :
            autoBackupStorageError ?? (preference.Pause switch
            {
                AutoBackupPause.OutcomeUnknown => autoBackupNotice ?? "上次 WebDAV 写入结果未知，自动备份已暂停。请只读回查并在原目标核对。",
                AutoBackupPause.TargetChanged => autoBackupNotice ?? "已保存的 WebDAV 目标已变更，自动备份已暂停。请核对后重新启用。",
                _ when preference.Scheduled && !AutoBackupCanRead => "自动备份已暂停。本机 daemon 当前离线。",
                _ when preference.Dataset.HasValue => autoBackupNotice ?? "本机 V2 自动同步已启用。打开 V2 查看目标、操作回执和待处理项目。",
                _ when preference.Scheduled && !autoBackupSource!.Supports("webdav.expected_target") =>
                    "自动备份已暂停。本机 daemon 版本过旧，请升级。",
                _ when preference.Scheduled && (WebDavFormEdited() || webDavNeedsRefresh) => WebDavModel.DraftNotice,
                _ when preference.Scheduled => autoBackupNotice ?? (autoSchedule.Queued
                    ? "已合并配置变更，正在等待自动备份。" : "自动备份已启用。配置变更后合并上传，每十分钟检查一次。"),
                _ => autoBackupNotice ?? "本机自动备份已关闭。"
            });
        if (autoBackupStatus.Text != status) ShowText(autoBackupStatus, status);
    }

    private async void AutoBackupTick(DispatcherQueueTimer sender, object args)
    {
        if (closed || exiting || closeDialog) return;
        if (!WebDavOperationBusy && AutoBackupCanRead && (!editDialogOpen || refreshSyncedContext != null) && gateDialog == null &&
            !WebDavFormEdited() && (autoBackupPreference.Dataset.HasValue || !webDavNeedsRefresh) && autoSchedule.Take() is { } reason)
        {
            await RunAutoBackup(reason);
        }
        else if (SettingsWebDavPane.Visibility == Visibility.Visible) PaintAutoBackup();
    }

    private sealed record AutoBackupBinding(MonitorHealth Health, Guid Instance, DesktopWebDavConfigView View);

    private async Task<AutoBackupBinding> ReadAutoBackupBinding(DaemonClient source, CancellationToken ct,
        MonitorHealth? expected = null)
    {
        var health = await source.ReadLocalMonitorHealth(ct, expected);
        if (!SupportsWebDavQuickSync(health) || health.Capabilities?.Contains("remote.workflow") != true ||
            health.InstanceId is not { } instance || instance == Guid.Empty)
            throw new NotSupportedException("本机 daemon 无法绑定自动备份目标，请升级 daemon。");
        var view = await source.WebDavConfig(instance, ct);
        return new AutoBackupBinding(health, instance, view);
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
            var binding = await ReadAutoBackupBinding(source, ct);
            if (!AutoBackupCurrent(source, ct) || WebDavFormEdited())
            {
                if (source == autoBackupSource && !ct.IsCancellationRequested)
                {
                    autoBackupNotice = null;
                    autoSchedule.Note(reason);
                }
                return;
            }
            var view = binding.View;
            if (AutoBackupProfile.Fingerprint(view.Target) != current.Target)
            {
                var paused = current with { Pause = AutoBackupPause.TargetChanged };
                lease.Save(paused);
                AdoptAutoBackupPreference(paused);
                webDavNeedsRefresh = true;
                autoBackupNotice = null;
                return;
            }
            if (WebDavModel.UploadBlock(view) is { } blocked)
            {
                autoBackupNotice = blocked;
                return;
            }

            // The expected instance and target are also enforced by the daemon at the write boundary.
            var write = new AutoBackupWrite(lease, view);
            int sent = 0;
            DesktopWebDavStatus? status = null;
            Exception? refusal = null;
            try
            {
                autoBackupNotice = $"正在检查云端并同步（{reason}）…";
                PaintAutoBackup();
                status = await source.PushWebDav(view.Target, ct, binding.Instance, sending: () =>
                {
                    ct.ThrowIfCancellationRequested();
                    Interlocked.Exchange(ref sent, 1);
                }, syncContext: binding.Health.Capabilities?.Contains("webdav.host_context.v1") == true);
            }
            catch (Exception error) { refusal = error; }
            bool targetChanged = refusal is HttpRequestException { StatusCode: HttpStatusCode.PreconditionFailed };
            bool synchronized = status != null && WebDavModel.SyncConfirmed(view.Target, status);
            bool definitive = synchronized || Volatile.Read(ref sent) == 0 || AutoBackupWrite.Refused(refusal);
            var outcome = write.Resolve(definitive, targetChanged);
            if (autoBackupProfile == profile)
            {
                AdoptAutoBackupPreference(outcome);
                autoBackupNotice = synchronized ? $"{WebDavModel.Effect(status!)} · {DateTime.Now:g}"
                    : targetChanged || !definitive ? null
                    : refusal is DaemonApiException error ? WebDavModel.DescribeActionError(error, "自动同步")
                    : "自动备份未上传。请检查本机 daemon、WebDAV 配置与访问权限。";
                if (AutoBackupCurrent(source, ct))
                {
                    if (targetChanged) webDavNeedsRefresh = true;
                    if (refusal is DaemonApiException { Code: "webdav_sync_conflict" })
                    {
                        webDavConflictTarget = view.Target;
                        await RefreshWebDavAfterAction(source);
                    }
                    if (synchronized)
                    {
                        webDavView = view with { Status = status! };
                        webDavConflictTarget = null;
                        ContextSyncCompleted(source, status!);
                    }
                }
            }
        }
        catch (NotSupportedException error)
        {
            if (AutoBackupCurrent(source, ct)) autoBackupNotice = error.Message;
        }
        catch (Exception)
        {
            if (autoBackupProfile == profile)
            {
                ReloadAutoBackupPreference();
                autoBackupNotice = autoBackupStorageError != null || AutoBackupUnknown ? null
                    : "自动备份暂停：无法核对本机 daemon 或读取已保存配置。";
            }
        }
        finally
        {
            AutoBackupBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async Task RunDatasetAutoBackup(DaemonClient source, AutoBackupProfile.Lease lease,
        AutoBackupPreference consent, string reason, CancellationToken ct)
    {
        try
        {
            var route = await source.BindLocalDataset(ct);
            var config = await source.DatasetConfigView(route, ct);
            if (!AutoBackupCurrent(source, ct) || WebDavFormEdited()) return;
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
            if (!AutoBackupCurrent(source, ct) || WebDavFormEdited()) return;
            if (plan.Changes.Deletions > 0)
            {
                autoBackupNotice = "V2 计划包含删除。请在 V2 预览并确认。\n" + plan.Changes.Display;
                return;
            }
            if (!plan.Changes.HasChanges)
            {
                autoBackupNotice = $"V2 {reason} · 未上传\n{plan.Changes.Display}";
                return;
            }
            if (await source.DatasetConfigView(route, ct) != config) throw new DaemonInstanceChangedException();
            if (!AutoBackupCurrent(source, ct) || WebDavFormEdited()) return;
            var request = plan.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow);
            var receipt = await journal.Apply(source, route, target, request, ct);
            if (!AutoBackupCurrent(source, ct)) return;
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

    private async void ChangeAutoBackupClick(object sender, RoutedEventArgs args)
    {
        if (WebDavOperationBusy || autoBackupProfile is not { } profile) return;
        if (autoBackupPreference.Scheduled)
        {
            try
            {
                using var lease = profile.Lock();
                if (lease.Read().Scheduled)
                {
                    lease.Save(AutoBackupPreference.Off);
                    AdoptAutoBackupPreference(AutoBackupPreference.Off);
                    autoBackupNotice = null;
                }
                else ReloadAutoBackupPreference();
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { AutoBackupStorageFailed(); }
            PaintAutoBackup();
            return;
        }

        if (!AutoBackupCanRead || autoBackupSource is not { } source || review is not { } connection ||
            WebDavFormEdited() || webDavNeedsRefresh || webDavView is not { } shown) return;
        var ct = connection.Token;
        AutoBackupBusy = true;
        autoBackupNotice = null;
        PaintWebDav();
        try
        {
            ReloadAutoBackupPreference();
            var previous = autoBackupPreference;
            if (previous.Pause == AutoBackupPause.OutcomeUnknown && autoBackupReviewed != previous) return;
            var original = await ReadAutoBackupBinding(source, ct);
            if (!AutoBackupCurrent(source, ct) || WebDavFormEdited()) return;
            if (!WebDavModel.SameUploadConfig(shown, original.View))
            {
                webDavNeedsRefresh = true;
                autoBackupNotice = "已保存的 WebDAV 目标或配置已变化。请刷新并核对后重新确认。";
                return;
            }
            if (WebDavModel.UploadBlock(original.View) is { } blocked)
            {
                autoBackupNotice = blocked;
                return;
            }

            var target = original.View.Target;
            WebDavModel.TryUploadDestination(target, out var destination);
            string targetText = $"服务器：{target.Url}\n账号：{(target.Username.Length == 0 ? "（未设置）" : target.Username)}\n" +
                $"远端路径：{target.RemotePath}\n备份地址：{destination}";
            string extra = previous.Pause == AutoBackupPause.OutcomeUnknown
                ? "\n请先在原目标核对上次可能已写入的备份。确认后，后续配置变更或周期会安排新的上传。" : "";
            string body = $"{targetText}\n\n本机便携配置变更后及每十分钟检查一次。上传会更新该路径的同名加密备份。{extra}";
            if (original.Health.Capabilities?.Contains("webdav.host_context.v1") == true)
                body += "\n自动合并同一连接的档案和共享记忆（含历史）。普通配置需手动恢复。";
            bool enabled = false;
            await ConfirmManagement("启用本机 WebDAV 自动备份？", "启用自动备份", body, async () =>
            {
                var confirm = DaemonClient.DialogCancellation.Value;
                var fresh = await ReadAutoBackupBinding(source, confirm, original.Health);
                if (!AutoBackupCurrent(source, ct) || WebDavFormEdited()) return;
                if (!WebDavModel.SameUploadConfig(original.View, fresh.View) || WebDavModel.UploadBlock(fresh.View) != null)
                {
                    webDavNeedsRefresh = true;
                    autoBackupNotice = "已保存的 WebDAV 目标或配置已变化。请刷新并核对后重新确认。";
                    return;
                }
                using var lease = profile.Lock();
                if (lease.Read() != previous)
                {
                    autoBackupNotice = "自动备份状态已由其他窗口更新，请重新核对。";
                    return;
                }
                var consent = new AutoBackupPreference(AutoBackupProfile.Fingerprint(target), true, AutoBackupPause.None);
                lease.Save(consent);
                AdoptAutoBackupPreference(consent);
                if (source.Supports("webdav.host_context.v1")) autoSchedule.Note("启用检查");
                autoBackupReviewed = null;
                WebDavQuickSyncUnknown = false;
                enabled = true;
            }, ct, target: targetText);
            if (enabled) autoBackupNotice = "自动备份已启用。配置变更后合并上传，每十分钟检查一次。";
        }
        catch (Exception error)
        {
            if (AutoBackupCurrent(source, ct)) autoBackupNotice = error is NotSupportedException
                ? error.Message : "无法核对已保存的 WebDAV 配置，自动备份未启用。";
        }
        finally
        {
            AutoBackupBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async void ReviewAutoBackupClick(object sender, RoutedEventArgs args)
    {
        if (WebDavOperationBusy || !AutoBackupCanRead || autoBackupSource is not { } source ||
            autoBackupProfile is not { } profile || review is not { } connection) return;
        var ct = connection.Token;
        AutoBackupBusy = true;
        autoBackupNotice = "正在只读回查 WebDAV 状态…";
        PaintWebDav();
        try
        {
            using var lease = profile.Lock();
            var preference = lease.Read();
            if (preference.Pause != AutoBackupPause.OutcomeUnknown) return;
            var binding = await ReadAutoBackupBinding(source, ct);
            if (!AutoBackupCurrent(source, ct)) return;
            var view = binding.View;
            var status = view.Status;
            string readback = AutoBackupProfile.Fingerprint(view.Target) != preference.PendingTarget
                ? "原目标与当前保存目标不同。请在原目标核对。"
                : WebDavModel.Readback(view.Target, preference.PreviousStatusAt, status);
            autoBackupNotice = "只读回查完成。" + readback + " 核对后可选择保持关闭或重新启用自动备份。";
            autoBackupReviewed = preference;
            if (!WebDavFormEdited())
            {
                webDavView = view;
                FillWebDavFields(view);
                webDavNeedsRefresh = false;
            }
        }
        catch (Exception)
        {
            if (AutoBackupCurrent(source, ct)) autoBackupNotice = "无法只读回查。自动备份仍暂停，请检查本机 daemon。";
        }
        finally
        {
            AutoBackupBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async void AcknowledgeAutoBackupClick(object sender, RoutedEventArgs args)
    {
        if (WebDavOperationBusy || autoBackupProfile is not { } profile || autoBackupReviewed is not { } reviewed ||
            reviewed != autoBackupPreference || reviewed.Pause != AutoBackupPause.OutcomeUnknown) return;
        AutoBackupBusy = true;
        var ct = review?.Token ?? CancellationToken.None;
        PaintWebDav();
        try
        {
            await ConfirmManagement("确认已核对上次 WebDAV 写入？", "保持自动备份关闭",
                "请确认你已在原目标核对备份。清除待核对状态后，可以继续手动上传或恢复。", () =>
            {
                using var lease = profile.Lock();
                if (lease.Read() == reviewed)
                {
                    lease.Save(AutoBackupPreference.Off);
                    AdoptAutoBackupPreference(AutoBackupPreference.Off);
                    autoBackupReviewed = null;
                    WebDavQuickSyncUnknown = false;
                    autoBackupNotice = null;
                }
                else ReloadAutoBackupPreference();
                return Task.CompletedTask;
            }, ct);
        }
        finally
        {
            AutoBackupBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private void ObserveAutoBackupTarget(DaemonClient source, DesktopWebDavConfigView view)
    {
        if (source != autoBackupSource || autoBackupProfile is not { } profile || !autoBackupPreference.Scheduled ||
            autoBackupPreference.Dataset.HasValue ||
            autoBackupPreference.Target == AutoBackupProfile.Fingerprint(view.Target)) return;
        try
        {
            using var lease = profile.Lock();
            var current = lease.Read();
            if (current.Scheduled && !current.Dataset.HasValue && current.Target != AutoBackupProfile.Fingerprint(view.Target))
            {
                current = current with { Pause = AutoBackupPause.TargetChanged };
                lease.Save(current);
            }
            AdoptAutoBackupPreference(current);
            autoBackupNotice = null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { AutoBackupStorageFailed(); }
    }

    private AutoBackupWrite? BeginManualWebDavWrite(DaemonClient source, DesktopWebDavConfigView view)
    {
        if (source != autoBackupSource || autoBackupProfile is not { } profile) return null;
        var lease = profile.Lock();
        try
        {
            if (lease.Read() is { Scheduled: true, Dataset: not null })
                throw new InvalidOperationException("先关闭本机 V2 自动同步，再写入旧版备份。");
            return new AutoBackupWrite(lease, view);
        }
        catch
        {
            lease.Dispose();
            throw;
        }
    }

    private void FinishManualWebDavWrite(DaemonClient source, AutoBackupWrite? write, bool definitive, bool targetChanged = false)
    {
        if (write == null || write.Completed) return;
        try
        {
            var outcome = write.Resolve(definitive, targetChanged);
            if (source == autoBackupSource)
            {
                AdoptAutoBackupPreference(outcome);
                if (targetChanged || !definitive) autoBackupNotice = null;
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            if (source == autoBackupSource) ReloadAutoBackupPreference();
        }
    }
}
