using System;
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
    private DesktopWebDavConfigView? webDavView;
    private DesktopWebDavPullResult? lastWebDavPull;
    private bool webDavBusy, webDavUnavailable;
    private int webDavRead;
    private string? webDavNotice;

    private void ResetWebDavState()
    {
        webDavView = null;
        lastWebDavPull = null;
        webDavBusy = false;
        webDavUnavailable = false;
        webDavRead++;
        webDavNotice = null;
        if (closed || WebDavStatusText == null) return;
        WebDavPassword.Password = "";
        WebDavSyncPassword.Password = "";
        WebDavClearPassword.IsChecked = false;
        WebDavClearSyncPassword.IsChecked = false;
        PaintWebDav();
    }

    private void PaintWebDav()
    {
        if (WebDavStatusText == null) return;
        bool connected = client != null;
        bool supported = connected && client!.Supports("webdav.sync") && !webDavUnavailable;
        WebDavMissingNote.Visibility = connected && !supported ? Visibility.Visible : Visibility.Collapsed;
        WebDavMissingNote.Text = "当前 daemon 未声明 webdav.sync 能力（旧版本），WebDAV 备份配置与操作已禁用。";
        WebDavControls.Visibility = supported ? Visibility.Visible : Visibility.Collapsed;
        if (!supported)
        {
            ShowText(WebDavNotice, connected
                ? "当前 daemon 不支持桌面 WebDAV 备份（缺少 webdav.sync）。"
                : "尚未连接本地 daemon。");
            return;
        }
        var view = webDavView;
        bool ready = supported && !webDavBusy;
        bool hasPull = lastWebDavPull is { } pull && !string.IsNullOrWhiteSpace(pull.Id);
        WebDavSave.IsEnabled = ready;
        WebDavRefresh.IsEnabled = ready;
        WebDavTest.IsEnabled = ready && view?.Configured == true;
        WebDavPush.IsEnabled = ready && view is { Enabled: true, Configured: true, SyncPasswordConfigured: true };
        WebDavPull.IsEnabled = ready && view is { Configured: true, SyncPasswordConfigured: true };
        WebDavRestoreDownload.IsEnabled = ready && hasPull;
        WebDavRestoreLatest.IsEnabled = ready && view is { Configured: true, SyncPasswordConfigured: true };
        WebDavEnabled.IsEnabled = WebDavUrl.IsEnabled = WebDavUsername.IsEnabled = WebDavRemotePath.IsEnabled =
            WebDavPassword.IsEnabled = WebDavSyncPassword.IsEnabled = WebDavClearPassword.IsEnabled =
            WebDavClearSyncPassword.IsEnabled = ready;
        ShowText(WebDavStatusText, view == null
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
        WebDavEnabled.IsChecked = view.Enabled;
        WebDavUrl.Text = view.Url;
        WebDavUsername.Text = view.Username ?? "";
        WebDavRemotePath.Text = view.RemotePath;
        WebDavPassword.Password = "";
        WebDavSyncPassword.Password = "";
        WebDavClearPassword.IsChecked = false;
        WebDavClearSyncPassword.IsChecked = false;
    }

    private async Task LoadWebDav(DaemonClient source)
    {
        if (client != source) return;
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
            webDavView = view;
            webDavNotice = null;
            FillWebDavFields(view);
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
            webDavBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async void RefreshWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadWebDav(source);
    }

    private async void SaveWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || !source.Supports("webdav.sync")) return;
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
            if (!closed && client == source) webDavView = view;
        }
        catch { /* the action message already reports the outcome; status refresh is best effort */ }
    }

    private async void TestWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || !source.Supports("webdav.sync")) return;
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

    private async void PushWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || webDavView is not { } view || !source.Supports("webdav.sync")) return;
        webDavBusy = true;
        PaintWebDav();
        DesktopWebDavStatus? result = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        string target = $"{view.Url} · 远端 {view.RemotePath}";
        try
        {
            applied = await ConfirmManagement("上传加密备份到 WebDAV？", "上传备份",
                $"将把本机便携配置打包为加密备份并上传到：\n{view.Url}\n远端路径：{view.RemotePath}\n\n" +
                "远端同名备份会被覆盖；上传前本地配置不会改变。取消不会上传。",
                async () =>
                {
                    attempted = true;
                    try { result = await source.PushWebDav(CancellationToken.None); }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: target);
            if (applied && !closed && client == source)
            {
                webDavNotice = "上传成功（备份已写入远端）。" + (result == null ? "" : WebDavModel.DescribeStatus(result));
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    webDavNotice = "daemon 实例在确认上传期间已更换：上传请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对。";
                else if (stopped)
                    webDavNotice = "已停止等待上传：请求可能已发送并生效，结果未知；不会自动重试，正在刷新 WebDAV 状态供核对。";
                else if (attempted)
                    webDavNotice = "上传未确认：请求可能已发送并生效，请刷新状态核对实际结果（不会自动重试）。";
                else
                    webDavNotice = "已取消上传，未修改远端备份。";
            }
        }
        finally
        {
            if (!closed && client == source && !lifecycle.IsCancellationRequested)
                await RefreshWebDavAfterAction(source);
            webDavBusy = false;
            if (!closed) PaintWebDav();
        }
    }

    private async void PullWebDavClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || !source.Supports("webdav.sync")) return;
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

    private async void RestoreWebDavDownloadClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || !source.Supports("webdav.sync")) return;
        string? id = lastWebDavPull?.Id;
        if (!WebDavModel.RestoreDownloadIdUsable(id, out string? idError) || lastWebDavPull is not { } pull)
        {
            webDavNotice = idError;
            PaintWebDav();
            return;
        }
        string downloadId = id!;
        webDavBusy = true;
        PaintWebDav();
        DesktopWebDavRestoreResult? restored = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        string target = $"已下载备份 {downloadId} · {pull.Path}";
        try
        {
            applied = await ConfirmManagement($"恢复已下载的备份 {downloadId}？", "恢复此备份",
                $"来源：本次会话下载的备份（download_id {downloadId}）\n本地文件：{pull.Path}\n" +
                $"远端路径：{pull.RemotePath} · {pull.FileCount} 个配置文件 · {pull.Bytes} 字节\n\n" +
                "恢复将覆盖本机便携配置（主机、规则、Playbook、策略与执行限额等），并移除备份中不存在的便携文件。" +
                "恢复前会自动创建 pre-cloud-restore 回退快照，成功后可用它撤销恢复。\n" +
                "如果此 download_id 已不可用，daemon 会拒绝，不会改为恢复云端最新备份。取消不会写入任何内容。",
                async () =>
                {
                    attempted = true;
                    try { restored = await source.RestoreWebDav(downloadId, CancellationToken.None); }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: target);
            if (applied && restored is { } outcome && !closed && client == source)
            {
                lastRollbackId = outcome.BackupId;
                lastRollbackReason = $"WebDAV 恢复（已下载 {downloadId}）";
                await AfterConfigDataChanged(source);
                webDavNotice = WebDavModel.DescribeRestore(outcome) + " 可在「配置与同步」中用回退快照撤销。";
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    webDavNotice = "daemon 实例在确认恢复期间已更换：恢复请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对当前配置与快照。";
                else if (stopped)
                {
                    webDavNotice = "已停止等待恢复：请求可能已发送并可能已修改本机配置，结果未知；不会自动重试，正在刷新配置与回退快照供核对。";
                    _ = DiscoverHosts();
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    webDavNotice = "恢复未确认：请求可能已发送并生效，请核对当前配置与回退快照（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else webDavNotice = "已取消恢复，本机配置未改变。";
            }
        }
        finally
        {
            if (!closed && client == source && !lifecycle.IsCancellationRequested)
                await RefreshWebDavAfterAction(source);
            webDavBusy = false;
            if (!closed) { PaintWebDav(); PaintConfig(); }
        }
    }

    private async void RestoreWebDavLatestClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webDavBusy || webDavView is not { } view || !source.Supports("webdav.sync")) return;
        webDavBusy = true;
        PaintWebDav();
        DesktopWebDavRestoreResult? restored = null;
        bool applied = false, attempted = false, stopped = false;
        CancellationToken lifecycle = review?.Token ?? CancellationToken.None;
        string target = $"云端最新备份 · {view.Url} / {view.RemotePath}";
        try
        {
            applied = await ConfirmManagement("恢复云端最新备份？", "下载并恢复",
                $"将重新从以下地址下载云端当前最新备份并恢复：\n{view.Url}\n远端路径：{view.RemotePath}\n\n" +
                "这不是已下载的指定版本：会使用云端现在的内容覆盖本机便携配置（主机、规则、Playbook、策略与执行限额等），" +
                "并移除备份中不存在的便携文件。恢复前会自动创建 pre-cloud-restore 回退快照，成功后可用它撤销。\n" +
                "如需恢复之前下载校验过的指定版本，请使用「恢复已下载备份…」。取消不会写入任何内容。",
                async () =>
                {
                    attempted = true;
                    try { restored = await source.RestoreWebDav(null, CancellationToken.None); }
                    catch (OperationCanceledException)
                    {
                        if (!lifecycle.IsCancellationRequested) stopped = true;
                        throw;
                    }
                }, lifecycle, target: target);
            if (applied && restored is { } outcome && !closed && client == source)
            {
                lastRollbackId = outcome.BackupId;
                lastRollbackReason = "WebDAV 恢复（云端最新）";
                await AfterConfigDataChanged(source);
                webDavNotice = WebDavModel.DescribeRestore(outcome) + " 可在「配置与同步」中用回退快照撤销。";
            }
            else if (!closed)
            {
                if (lifecycle.IsCancellationRequested || client != source)
                    webDavNotice = "daemon 实例在确认恢复期间已更换：恢复请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对当前配置与快照。";
                else if (stopped)
                {
                    webDavNotice = "已停止等待恢复：请求可能已发送并可能已修改本机配置，结果未知；不会自动重试，正在刷新配置与回退快照供核对。";
                    _ = DiscoverHosts();
                    await LoadSnapshots(source);
                }
                else if (attempted)
                {
                    webDavNotice = "恢复未确认：请求可能已发送并生效，请核对当前配置与回退快照（不会自动重试）。";
                    await LoadSnapshots(source);
                }
                else webDavNotice = "已取消恢复，本机配置未改变。";
            }
        }
        finally
        {
            if (!closed && client == source && !lifecycle.IsCancellationRequested)
                await RefreshWebDavAfterAction(source);
            webDavBusy = false;
            if (!closed) { PaintWebDav(); PaintConfig(); }
        }
    }
}
