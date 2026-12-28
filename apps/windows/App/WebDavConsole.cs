using System;
using System.Net;
using System.Net.Http;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW19 / PA10: desktop WebDAV backup. The desktop format lives behind /webdav/config, /test,
/// /push, /pull and /restore; GET /webdav/status remains the separate CLI multi-file sync and is
/// not used here. Pull never overwrites local configuration; only an explicit restore does, and
/// restoring a specific downloaded backup never falls back to the remote latest backup.
/// </summary>
public sealed partial class MainWindow
{
    private static readonly WebDavTarget EmptyWebDavForm = new("", "", "", false);
    private DesktopWebDavConfigView? webDavView;
    private WebDavTarget webDavFormTarget = EmptyWebDavForm;
    private DesktopWebDavPullResult? lastWebDavPull;
    private bool webDavBusy, webDavUnavailable, webDavNeedsRefresh;
    private int webDavRead;
    private string? webDavNotice;

    private bool WebDavOperationBusy => webDavBusy || WebDavQuickSyncBusy || AutoBackupBusy;

    private bool WebDavFormEdited() => WebDavModel.FormEdited(webDavFormTarget,
        new WebDavTarget(WebDavUrl.Text, WebDavUsername.Text, WebDavRemotePath.Text, WebDavEnabled.IsChecked == true),
        WebDavPassword.Password.Length > 0 || WebDavSyncPassword.Password.Length > 0,
        WebDavClearPassword.IsChecked == true || WebDavClearSyncPassword.IsChecked == true);

    private void ResetWebDavState()
    {
        BindAutoBackupClient(null);
        webDavView = null;
        lastWebDavPull = null;
        webDavBusy = false;
        webDavUnavailable = false;
        webDavNeedsRefresh = false;
        webDavRead++;
        webDavNotice = null;
        if (closed || WebDavStatusText == null) return;
        webDavFormTarget = EmptyWebDavForm;
        WebDavEnabled.IsChecked = false;
        WebDavUrl.Text = "";
        WebDavUsername.Text = "";
        WebDavRemotePath.Text = "";
        WebDavPassword.Password = "";
        WebDavSyncPassword.Password = "";
        WebDavClearPassword.IsChecked = false;
        WebDavClearSyncPassword.IsChecked = false;
        PaintWebDav();
    }

    private void PaintWebDav()
    {
        if (WebDavStatusText == null) return;
        PaintAutoBackup();
        bool connected = client != null;
        bool supported = connected && client!.Supports("webdav.sync") && !webDavUnavailable;
        bool canBind = supported && client!.Supports("webdav.expected_target");
        WebDavMissingNote.Visibility = connected && !canBind ? Visibility.Visible : Visibility.Collapsed;
        WebDavMissingNote.Text = supported
            ? "当前 daemon 不支持校验确认目标（webdav.expected_target）。请升级后再上传或恢复。"
            : "当前 daemon 未声明 webdav.sync 能力（旧版本），WebDAV 备份配置与操作已禁用。";
        WebDavControls.Visibility = supported ? Visibility.Visible : Visibility.Collapsed;
        if (!supported)
        {
            ShowText(WebDavNotice, webDavNotice ?? (connected
                ? "当前 daemon 不支持桌面 WebDAV 备份（缺少 webdav.sync）。"
                : "尚未连接本地 daemon。"));
            return;
        }
        var view = webDavView;
        bool ready = !WebDavOperationBusy && !webDavNeedsRefresh;
        bool canWrite = ready && canBind && view != null && !AutoBackupUnknown;
        bool hasPull = lastWebDavPull is { } pull && !string.IsNullOrWhiteSpace(pull.Id);
        WebDavSave.IsEnabled = ready;
        WebDavRefresh.IsEnabled = !WebDavOperationBusy;
        WebDavTest.IsEnabled = ready && view?.Configured == true;
        WebDavPush.IsEnabled = canWrite && view is { Enabled: true, Configured: true, SyncPasswordConfigured: true };
        WebDavPull.IsEnabled = ready && view is { Configured: true, SyncPasswordConfigured: true };
        WebDavRestoreDownload.IsEnabled = canWrite && hasPull;
        WebDavRestoreLatest.IsEnabled = canWrite && view is { Configured: true, SyncPasswordConfigured: true };
        WebDavEnabled.IsEnabled = WebDavUrl.IsEnabled = WebDavUsername.IsEnabled = WebDavRemotePath.IsEnabled =
            WebDavPassword.IsEnabled = WebDavSyncPassword.IsEnabled = WebDavClearPassword.IsEnabled =
            WebDavClearSyncPassword.IsEnabled = ready;
        ShowText(WebDavStatusText, webDavNeedsRefresh ? "目标已变更，请刷新配置。" : view == null
            ? "正在读取 WebDAV 备份配置…"
            : WebDavModel.DescribeConfig(view) + "\n" + WebDavModel.DescribeStatus(view.Status));
        ShowText(WebDavSecretsState, view == null ? "" :
            $"WebDAV 密码：{WebDavModel.SecretState(view.PasswordConfigured, WebDavPassword.Password, WebDavClearPassword.IsChecked == true)}\n" +
            $"同步加密密码：{WebDavModel.SecretState(view.SyncPasswordConfigured, WebDavSyncPassword.Password, WebDavClearSyncPassword.IsChecked == true)}\n" +
            "两个口令只写不读，daemon 不会回显；留空保留，勾选「清除」才会删除，输入新值会替换。");
        ShowText(WebDavPullText, lastWebDavPull is { } last
            ? WebDavModel.DescribePull(last) + "\n恢复已下载版本时使用此 download_id；若 ID 缺失将停止，不会改为恢复云端最新备份。"
            : "本次会话尚未下载备份。恢复云端最新备份会重新下载云端当前内容，不会使用任何已下载记录；daemon 不提供下载历史列表接口。");
        ShowText(WebDavNotice, webDavNotice ?? (view == null
            ? "尚未读取 WebDAV 配置。"
            : view.Configured
                ? "下载只保存并校验备份，不修改本机配置；恢复会先自动创建回退快照，且需要明确确认。"
                : "请先填写 WebDAV URL、远端路径与口令并保存。"));
    }

    private void FillWebDavFields(DesktopWebDavConfigView view)
    {
        webDavFormTarget = view.Target;
        WebDavEnabled.IsChecked = view.Enabled;
        WebDavUrl.Text = view.Url;
        WebDavUsername.Text = view.Username ?? "";
        WebDavRemotePath.Text = view.RemotePath;
        WebDavPassword.Password = "";
        WebDavSyncPassword.Password = "";
        WebDavClearPassword.IsChecked = false;
        WebDavClearSyncPassword.IsChecked = false;
    }

    private async Task LoadWebDav(DaemonClient source, bool replaceDraft = false)
    {
        if (client != source || WebDavOperationBusy) return;
        if (source == autoBackupSource) ReloadAutoBackupPreference();
        if (!source.Supports("webdav.sync"))
        {
            webDavView = null;
            webDavUnavailable = false;
            PaintWebDav();
            return;
        }
        int request = ++webDavRead;
        webDavBusy = true;
        PaintWebDav();
        try
        {
            var view = await source.WebDavConfig(CancellationToken.None);
            if (closed || client != source || request != webDavRead) return;
            webDavUnavailable = false;
            webDavNeedsRefresh = false;
            webDavView = view;
            ObserveAutoBackupTarget(source, view);
            if (replaceDraft) webDavNotice = null;
            if (replaceDraft || !WebDavFormEdited()) FillWebDavFields(view);
        }
        catch (Exception error)
        {
            if (!closed && client == source && request == webDavRead)
            {
                webDavView = null;
                if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.NotFound })
                {
                    webDavUnavailable = true;
                    webDavNotice = "当前 daemon 未提供 /webdav/config（404），WebDAV 操作已禁用。";
                }
                else webDavNotice = $"读取 WebDAV 配置失败 · {error.Message}";
            }
        }
        finally
        {
            if (!closed && client == source && request == webDavRead)
            {
                webDavBusy = false;
                PaintWebDav();
            }
        }
    }

    internal async void RefreshWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadWebDav(source, replaceDraft: true);
    }

    internal async void SaveWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || WebDavOperationBusy || !source.Supports("webdav.sync")) return;
        JsonObject body;
        try
        {
            body = WebDavModel.BuildUpdate(WebDavEnabled.IsChecked == true, WebDavUrl.Text, WebDavUsername.Text,
                WebDavRemotePath.Text, WebDavPassword.Password, WebDavClearPassword.IsChecked == true,
                WebDavSyncPassword.Password, WebDavClearSyncPassword.IsChecked == true);
        }
        catch (ArgumentException error)
        {
            webDavNotice = error.Message;
            PaintWebDav();
            return;
        }
        webDavBusy = true;
        webDavNotice = "正在保存 WebDAV 配置…";
        PaintWebDav();
        try
        {
            var view = await source.SaveWebDavConfig(body, CancellationToken.None);
            if (closed || client != source) return;
            webDavUnavailable = false;
            webDavView = view;
            FillWebDavFields(view);
            ObserveAutoBackupTarget(source, view);
            webDavNotice = "已保存 WebDAV 配置（保存成功不代表连接已测试或备份已上传）。" +
                (view.Enabled ? "" : " 当前未启用，上传/恢复被 daemon 拒绝。") +
                (view.Enabled && !view.SyncPasswordConfigured ? " 启用需要设置同步加密密码。" : "");
        }
        catch (Exception error)
        {
            if (!closed) webDavNotice = WebDavModel.DescribeActionError(error, "保存 WebDAV 配置");
        }
        finally
        {
            webDavBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async Task RefreshWebDavAfterAction(DaemonClient source)
    {
        try
        {
            var view = await source.WebDavConfig(CancellationToken.None);
            if (!closed && client == source)
            {
                webDavView = view;
                ObserveAutoBackupTarget(source, view);
            }
        }
        catch { /* the action message already reports the outcome; status refresh is best effort */ }
    }

    internal async void TestWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || WebDavOperationBusy || !source.Supports("webdav.sync")) return;
        webDavBusy = true;
        webDavNotice = "正在测试 WebDAV 连接…";
        PaintWebDav();
        try
        {
            var status = await source.TestWebDav(CancellationToken.None);
            if (closed || client != source) return;
            webDavNotice = "连接测试成功。" + WebDavModel.DescribeStatus(status);
        }
        catch (Exception error)
        {
            if (!closed) webDavNotice = WebDavModel.DescribeActionError(error, "WebDAV 连接测试");
        }
        finally
        {
            if (!closed && client == source) await RefreshWebDavAfterAction(source);
            webDavBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    internal async void PushWebDavClick(object sender, RoutedEventArgs e) =>
        await ConfirmWebDavWrite(WebDavWrite.Upload);

    internal async void PullWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || WebDavOperationBusy || !source.Supports("webdav.sync")) return;
        webDavBusy = true;
        webDavNotice = "正在下载并校验云端备份（不修改本机配置）…";
        PaintWebDav();
        try
        {
            var pull = await source.PullWebDav(CancellationToken.None);
            if (closed || client != source) return;
            lastWebDavPull = pull;
            webDavNotice = WebDavModel.DescribePull(pull);
        }
        catch (Exception error)
        {
            if (!closed) webDavNotice = WebDavModel.DescribeActionError(error, "下载备份");
        }
        finally
        {
            if (!closed && client == source) await RefreshWebDavAfterAction(source);
            webDavBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    internal async void RestoreWebDavDownloadClick(object sender, RoutedEventArgs e) =>
        await ConfirmWebDavWrite(WebDavWrite.RestoreDownload);

    internal async void RestoreWebDavLatestClick(object sender, RoutedEventArgs e) =>
        await ConfirmWebDavWrite(WebDavWrite.RestoreLatest);

    private enum WebDavWrite { Upload, RestoreDownload, RestoreLatest }

    private async Task ConfirmWebDavWrite(WebDavWrite operation)
    {
        if (client is not { } source || WebDavOperationBusy || webDavNeedsRefresh || webDavView is not { } view ||
            !source.Supports("webdav.sync") || !source.Supports("webdav.expected_target")) return;
        if (AutoBackupUnknown)
        {
            webDavNotice = "上次 WebDAV 写入结果未知，请先只读回查并核对。";
            PaintWebDav();
            return;
        }

        // Freeze the exact saved values before opening the dialog. A later read must never
        // substitute another client's settings for the destination the operator saw.
        var target = view.Target;
        if (WebDavFormEdited() || webDavFormTarget != target)
        {
            webDavNotice = "表单与已保存的 WebDAV 配置不同。请先保存修改或刷新配置，再确认上传或恢复。";
            PaintWebDav();
            return;
        }

        string targetText = $"{target.Url}\n远端路径：{target.RemotePath}\n用户名：" +
            (target.Username.Length == 0 ? "（未设置）" : target.Username) +
            (target.Enabled ? " · 已启用" : " · 未启用");
        const string restoreWarning = "恢复将覆盖本机便携配置，并移除备份中不存在的便携文件。" +
            "恢复前会自动创建 pre-cloud-restore 回退快照，成功后可撤销。取消不会写入任何内容。";
        string title, primary, body;
        string? downloadId = null;
        bool upload = operation == WebDavWrite.Upload;
        if (upload)
        {
            title = "上传加密备份到 WebDAV？";
            primary = "上传备份";
            body = $"将把本机便携配置打包为加密备份并上传到：\n{targetText}\n\n" +
                "远端同名备份会被覆盖；上传前本地配置不会改变。取消不会上传。";
        }
        else if (operation == WebDavWrite.RestoreDownload)
        {
            if (!WebDavModel.RestoreDownloadIdUsable(lastWebDavPull?.Id, out string? error) ||
                lastWebDavPull is not { } pull)
            {
                webDavNotice = error;
                PaintWebDav();
                return;
            }
            downloadId = pull.Id;
            title = $"恢复已下载的备份 {downloadId}？";
            primary = "恢复此备份";
            body = $"来源：本次会话下载的备份（download_id {downloadId}）\n本地文件：{pull.Path}\n" +
                $"下载路径：{pull.RemotePath} · {pull.FileCount} 个配置文件 · {pull.Bytes} 字节\n" +
                $"核对已保存的目标：{targetText}\n\n" + restoreWarning +
                "如果此 download_id 已不可用，daemon 会拒绝，不会改为恢复云端最新备份。";
        }
        else
        {
            title = "恢复云端最新备份？";
            primary = "下载并恢复";
            body = $"将重新从以下地址下载云端当前最新备份并恢复：\n{targetText}\n\n" +
                "这不是已下载的指定版本。" + restoreWarning +
                "如需恢复之前下载校验过的指定版本，请使用「恢复已下载备份…」。";
        }

        webDavBusy = true;
        PaintWebDav();
        DesktopWebDavStatus? uploaded = null;
        DesktopWebDavRestoreResult? restored = null;
        bool attempted = false, stopped = false, targetChanged = false;
        int sent = 0;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        try
        {
            bool accepted = await ConfirmManagement(title, primary, body, async () =>
            {
                attempted = true;
                var ct = DaemonClient.DialogCancellation.Value;
                AutoBackupWrite? write = null;
                bool definitive = false;
                try
                {
                    Guid? instance = null;
                    if (source.Supports("remote.workflow") && source.Endpoint.IsLoopback)
                        instance = (await source.ReadLocalMonitorHealth(ct)).InstanceId;
                    ct.ThrowIfCancellationRequested();
                    if (client != source) throw new DaemonInstanceChangedException();
                    write = BeginManualWebDavWrite(source, view);
                    void Sending()
                    {
                        ct.ThrowIfCancellationRequested();
                        Interlocked.Exchange(ref sent, 1);
                    }
                    if (upload) uploaded = await source.PushWebDav(target, ct, instance, Sending);
                    else restored = await source.RestoreWebDav(target, downloadId, ct, instance, Sending);
                    definitive = upload ? WebDavModel.UploadConfirmed(target, uploaded!) : restored != null;
                    if (!definitive) uploaded = null;
                }
                catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
                {
                    // A definitive refusal. Dismiss this stale confirmation instead of offering
                    // to retry it or reporting the result of the last successful transfer.
                    targetChanged = true;
                    definitive = true;
                }
                catch (HttpRequestException error) when (AutoBackupWrite.Refused(error))
                {
                    definitive = true;
                    throw;
                }
                catch (OperationCanceledException)
                {
                    if (!lifecycle.IsCancellationRequested) stopped = true;
                    throw;
                }
                finally
                {
                    FinishManualWebDavWrite(source, write, definitive || Volatile.Read(ref sent) == 0, targetChanged);
                    write?.Dispose();
                }
            }, lifecycle, target: downloadId == null ? targetText : $"已下载备份 {downloadId}");

            if (closed || client != source) return;
            string action = upload ? "上传" : "恢复";
            if (targetChanged)
            {
                webDavNeedsRefresh = true;
                webDavView = null;
                webDavNotice = $"WebDAV 目标已变更（412），本次未{action}。请刷新配置，核对目标后重新确认。";
            }
            else if (lifecycle.IsCancellationRequested)
                webDavNotice = $"daemon 实例在确认{action}期间已更换，请重新连接后核对。不会自动重试。";
            else if (accepted && uploaded != null)
                webDavNotice = "上传成功（备份已写入远端）。" + WebDavModel.DescribeStatus(uploaded);
            else if (accepted && restored != null)
            {
                lastRollbackId = restored.BackupId;
                lastRollbackReason = downloadId == null ? "WebDAV 恢复（云端最新）" : $"WebDAV 恢复（已下载 {downloadId}）";
                await AfterConfigDataChanged(source);
                if (!closed && client == source)
                    webDavNotice = WebDavModel.DescribeRestore(restored) + " 可在「同步与配置」中用回退快照撤销。";
            }
            else if (!attempted)
                webDavNotice = upload ? "已取消上传，未修改远端备份。" : "已取消恢复，本机配置未改变。";
            else if (Volatile.Read(ref sent) == 0)
                webDavNotice = $"未提交 WebDAV {action}。请刷新配置与本机 daemon 状态后再试。";
            else
            {
                webDavNotice = (stopped ? $"已停止等待{action}" : $"{action}未确认") +
                    "：请求可能已发送并生效，结果未知。请刷新核对实际状态，不会自动重试。";
                if (!upload)
                {
                    if (stopped) await RefreshRuntimeAfterConfigChangeAsync(source, "WebDAV 恢复已停止等待");
                    else await LoadSnapshots(source);
                }
            }
        }
        finally
        {
            if (!closed && client == source && !lifecycle.IsCancellationRequested && !targetChanged)
                await RefreshWebDavAfterAction(source);
            if (!closed && client == source)
            {
                webDavBusy = false;
                PaintWebDav();
                if (!upload) PaintConfig();
            }
        }
    }
}
