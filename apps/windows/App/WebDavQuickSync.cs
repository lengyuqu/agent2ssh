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

    internal async void OpenWebDavQuickSync(bool legacy = false, bool dataset = false, string? legacyDownload = null)
    {
        if (closed || exiting || closeDialog || WebDavQuickSyncBusy) return;
        ClosePalette();
        if (WebDavOperationBusy || editDialogOpen || gateDialog != null)
        {
            ReportWebDavQuickSync("请先完成当前操作，再打开 WebDAV 立即同步。");
            return;
        }
        if (WebDavFormEdited())
        {
            ReportWebDavQuickSync(WebDavModel.DraftNotice, openSettings: true);
            return;
        }
        if (AutoBackupUnknown && !dataset)
        {
            ReportWebDavQuickSync("上次 WebDAV 写入结果未知。请在 WebDAV 设置中只读回查后再继续。", openSettings: true);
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
            if (!legacy && (dataset || autoBackupPreference.Dataset.HasValue || DaemonClient.SupportsDataset(health)))
            {
                var route = await source.BindLocalDataset(lifecycle, health);
                if (dataset || autoBackupPreference.Dataset.HasValue || await source.DatasetConfigView(route, lifecycle) != null)
                {
                    if (Current()) await ShowLocalDataset(source, route, Current, lifecycle, legacyDownload);
                    return;
                }
            }
            if (!SupportsWebDavQuickSync(health) || health.InstanceId is not { } instance || instance == Guid.Empty)
            {
                ReportWebDavQuickSync("本机 daemon 无法绑定 WebDAV 上传目标。请升级 daemon 后再试。", openSettings: true);
                return;
            }
            if (Array.IndexOf(health.Capabilities!, "webdav.host_context.v1") < 0)
            {
                ReportWebDavQuickSync("当前服务不支持合并同步。请升级服务，或在设置中单独选择覆盖上传。", openSettings: true);
                return;
            }

            var view = await source.WebDavConfig(instance, lifecycle);
            if (!Current()) return;
            if (WebDavFormEdited())
            {
                ReportWebDavQuickSync(WebDavModel.DraftNotice, openSettings: true);
                return;
            }
            webDavView = view;
            webDavNeedsRefresh = webDavUnavailable = false;
            FillWebDavFields(view);
            ObserveAutoBackupTarget(source, view);
            if (WebDavModel.UploadBlock(view) is { } reason)
            {
                ReportWebDavQuickSync(reason, openSettings: true);
                return;
            }
            if (editDialogOpen || gateDialog != null)
            {
                ReportWebDavQuickSync("请先完成当前操作，再打开 WebDAV 立即同步。");
                return;
            }
            await ConfirmWebDavSync(source, health, instance, view, Current, lifecycle);
        }
        catch (Exception error)
        {
            if (!closed && !exiting && !closeDialog)
                ReportWebDavQuickSync(dataset || autoBackupPreference.Dataset.HasValue ? DatasetModel.Error(error) : WebDavQuickReadFailure(error),
                    openSettings: Current());
        }
        finally
        {
            WebDavQuickSyncBusy = false;
            if (client == source) ShowWebDavResult();
        }
    }

    private async Task ConfirmWebDavSync(DaemonClient source, MonitorHealth health, Guid instance,
        DesktopWebDavConfigView view, Func<bool> current, CancellationToken lifecycle)
    {
        var target = view.Target;
        if (!WebDavModel.TryUploadDestination(target, out var destination)) return;
        string targetText = $"服务器：{target.Url}\n账号：{(target.Username.Length == 0 ? "（未设置）" : target.Username)}\n" +
            $"远端路径：{target.RemotePath}\n备份地址：{destination}";
        string body = $"{targetText}\n\n先核对云端备份，再合并同一连接的档案和共享记忆（含历史）。" +
            "本机有更新时会上传加密备份。普通配置不会自动恢复到本机。发生冲突时请先下载并查看差异。";

        DesktopWebDavConfigView beforeSend = view;
        DesktopWebDavStatus? uploaded = null;
        string? refusal = null;
        bool stale = false;
        int sent = 0;
        const string staleNotice = "WebDAV 目标或配置状态已变更，本次未同步。请刷新配置，核对目标后重新确认。";
        await ConfirmManagement("立即同步 WebDAV？", "确认同步", body, async () =>
        {
            var ct = DaemonClient.DialogCancellation.Value;
            AutoBackupWrite? write = null;
            bool definitive = false;
            try
            {
                if (!current()) throw new DaemonInstanceChangedException();
                var now = await source.ReadLocalMonitorHealth(ct, health);
                var fresh = await source.WebDavConfig(instance, ct);
                if (!current()) throw new DaemonInstanceChangedException();
                if (WebDavFormEdited())
                {
                    refusal = WebDavModel.DraftNotice;
                    return;
                }
                if (!SupportsWebDavQuickSync(now) || Array.IndexOf(now.Capabilities!, "webdav.host_context.v1") < 0 ||
                    !WebDavModel.SameUploadConfig(view, fresh) ||
                    WebDavModel.UploadBlock(fresh) != null)
                {
                    stale = true;
                    refusal = staleNotice;
                    return;
                }

                beforeSend = fresh;
                write = BeginManualWebDavWrite(source, fresh);
                var result = await source.PushWebDav(target, ct, instance, sending: () =>
                {
                    ct.ThrowIfCancellationRequested();
                    Interlocked.Exchange(ref sent, 1);
                }, syncContext: true);
                if (WebDavModel.SyncConfirmed(target, result))
                {
                    uploaded = result;
                    definitive = true;
                }
            }
            catch (ManagementResultUnknownException) { }
            catch (OperationCanceledException) { throw; }
            catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                stale = true;
                definitive = true;
                refusal = "WebDAV 目标已变更（412），本次未上传。请刷新配置，核对目标后重新确认。";
            }
            catch (Exception ex) when (Volatile.Read(ref sent) == 0)
            {
                refusal = WebDavQuickReadFailure(ex);
            }
            catch (DaemonApiException ex) when (ex.Code == "remote_instance_changed")
            {
                definitive = true;
                refusal = WebDavQuickReadFailure(ex);
            }
            catch (HttpRequestException ex) when (AutoBackupWrite.Refused(ex) && ex.StatusCode.HasValue)
            {
                definitive = true;
                refusal = WebDavModel.DescribeActionError(ex, "同步");
                if (ex is DaemonApiException { Code: "webdav_sync_conflict" } && current())
                    webDavConflictTarget = target;
            }
            catch (Exception) { }
            finally
            {
                FinishManualWebDavWrite(source, write, definitive || Volatile.Read(ref sent) == 0, stale);
                write?.Dispose();
            }
        }, lifecycle, target: targetText);

        if (refusal != null)
        {
            if (!current()) return;
            if (stale) webDavNeedsRefresh = true;
            else if (webDavConflictTarget == target) await RefreshWebDavAfterAction(source);
            if (!current()) return;
            ReportWebDavQuickSync(refusal, openSettings: current());
        }
        else if (uploaded != null)
        {
            WebDavQuickSyncUnknown = false;
            if (!current()) return;
            webDavView = beforeSend with { Status = uploaded };
            webDavConflictTarget = null;
            autoBackupNotice = null;
            ContextSyncCompleted(source, uploaded);
            ReportWebDavQuickSync($"{WebDavModel.Effect(uploaded)} · {destination}");
        }
        else if (Volatile.Read(ref sent) != 0)
        {
            WebDavQuickSyncUnknown = true;
            const string unknown = "WebDAV 同步结果未知。请求可能已生效，未自动重发。";
            ReportWebDavQuickSync(unknown);
            var readback = await ReadWebDavUploadResult(source, health, instance, beforeSend, current, lifecycle);
            ReportWebDavQuickSync(unknown + readback);
        }
        else
        {
            ReportWebDavQuickSync(current()
                ? "已取消 WebDAV 同步。"
                : "本机 daemon 已变更，本次未同步。请重新连接后核对配置。");
        }
    }

    private async Task<string> ReadWebDavUploadResult(DaemonClient source, MonitorHealth health, Guid instance,
        DesktopWebDavConfigView before, Func<bool> current, CancellationToken lifecycle)
    {
        const string unavailable = "未能只读核对原实例，请在原目标核对备份。";
        if (!current()) return unavailable;
        try
        {
            await source.ReadLocalMonitorHealth(lifecycle, health);
            var after = await source.WebDavConfig(instance, lifecycle);
            if (!current()) return unavailable;
            webDavView = after;
            if (!WebDavFormEdited()) FillWebDavFields(after);
            return WebDavModel.DescribeUploadReadback(before, after);
        }
        catch (Exception) { return unavailable; }
    }

    private static bool SupportsWebDavQuickSync(MonitorHealth health) => health.Capabilities is { } capabilities &&
        Array.IndexOf(capabilities, "webdav.sync") >= 0 && Array.IndexOf(capabilities, "webdav.expected_target") >= 0;

    private static string WebDavQuickReadFailure(Exception error) => error switch
    {
        DaemonInstanceChangedException or MonitorReadException { Issue: MonitorIssue.Changed } or
            DaemonApiException { Code: "remote_instance_changed" } =>
            "本机 daemon 实例已变更，本次未上传。请重新连接后核对配置。",
        HttpRequestException { StatusCode: HttpStatusCode.Forbidden or HttpStatusCode.Unauthorized } =>
            "本机 daemon 拒绝读取 WebDAV 配置。请检查访问权限。",
        HttpRequestException { StatusCode: HttpStatusCode.NotFound } =>
            "本机 daemon 没有 WebDAV 配置接口。请升级 daemon。",
        _ => "无法核对本机 WebDAV 配置，本次未上传。请检查本机 daemon 后重试。"
    };

    private void ReportWebDavQuickSync(string notice, bool openSettings = false)
    {
        if (closed || exiting || closeDialog) return;
        webDavNotice = notice;
        if (openSettings) OpenSettings("webdav");
        SetStatusMessage(notice);
        if (!remotePage && !TerminalContentVisible && !settingsOpen) WorkspaceHostNotice.Text = notice;
        ShowText(WebDavNotice, notice);
        PaintWebDav();
    }
}
