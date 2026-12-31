using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.Json.Nodes;

namespace Agent2SSHNative;

/// <summary>PW19 / PA10 pure rules: update payload shape, secret retention/clear validation and
/// status wording. The two WebDAV passwords are write-only; a blank field keeps the stored
/// secret and clearing requires the explicit checkbox.</summary>
internal static class WebDavModel
{
    internal const string DraftNotice = "有未保存的 WebDAV 修改。请保存，或用「刷新」放弃修改并重新载入已保存配置。";

    internal static bool FormEdited(WebDavTarget original, WebDavTarget current, bool typedSecret, bool clearSecret) =>
        original != current || typedSecret || clearSecret;

    internal static string? UploadBlock(DesktopWebDavConfigView view)
    {
        if (!view.Configured) return "WebDAV 尚未配置，请填写服务器和远端路径后保存。";
        if (!view.Enabled) return "WebDAV 尚未启用，请启用并保存配置。";
        if (!view.SyncPasswordConfigured) return "请设置并保存同步加密密码。";
        if (!TryUploadDestination(view.Target, out _)) return "无法核对 WebDAV 上传地址，请检查服务器和远端路径。";
        return null;
    }

    internal static bool SameUploadConfig(DesktopWebDavConfigView original, DesktopWebDavConfigView current) =>
        original.Target == current.Target && original.Configured == current.Configured &&
        original.PasswordConfigured == current.PasswordConfigured &&
        original.SyncPasswordConfigured == current.SyncPasswordConfigured;

    internal static bool TryUploadDestination(WebDavTarget target, out Uri? destination)
    {
        destination = null;
        if (string.IsNullOrWhiteSpace(target.Url) || string.IsNullOrWhiteSpace(target.RemotePath) ||
            !Uri.TryCreate(target.Url.Trim().TrimEnd('/') + "/", UriKind.Absolute, out var server) ||
            server.Scheme is not ("http" or "https") || server.UserInfo.Length > 0 ||
            server.Query.Length > 0 || server.Fragment.Length > 0 ||
            !Uri.TryCreate(server, target.RemotePath.TrimStart('/'), out var file) ||
            server.GetLeftPart(UriPartial.Authority) != file.GetLeftPart(UriPartial.Authority) ||
            file.UserInfo.Length > 0 || file.Query.Length > 0 || file.Fragment.Length > 0) return false;
        destination = file;
        return true;
    }

    internal static bool UploadConfirmed(WebDavTarget target, DesktopWebDavStatus status) =>
        status.LastSuccess == true && status.LastAction == "upload" &&
        status.LastRemotePath == target.RemotePath && status.LastUploadedBytes is > 0;

    internal static bool SyncConfirmed(WebDavTarget target, DesktopWebDavStatus status) =>
        UploadConfirmed(target, status) || status is { LastSuccess: true, LastAction: "sync" } &&
        status.LastRemotePath == target.RemotePath;

    internal const string ConflictNotice = "同步冲突，已保留两端数据。请先下载并查看差异，再决定保留本机还是恢复云端备份。";

    internal static string Effect(DesktopWebDavStatus status) => status.SyncEffect switch
    {
        "unchanged" => "两端一致，无需上传",
        "received" => "云端 → 本机 · 已接收连接档案和记忆变更",
        "merged" => "双向合并 · 已更新本机并上传备份",
        "uploaded" => "本机 → 云端 · 已上传加密备份",
        _ => status.LastAction switch
        {
            "upload" => "本机 → 云端 · 上传备份",
            "sync" => "已同步连接档案与共享记忆",
            "download" => "云端 → 本机 · 下载并校验",
            "restore" => "云端 → 本机 · 恢复备份",
            "test" => "测试连接",
            _ => "尚无操作记录"
        }
    };

    internal static string State(string? state) => state switch
    {
        "in_sync" => "本机与上次同步的备份一致",
        "local_ahead" => "本机有待同步的更改",
        "diverged" => "两端存在冲突",
        "remote_ahead" => "云端有更新",
        _ => "尚未确认同步状态"
    };

    internal static string Readback(WebDavTarget target, string? previous, DesktopWebDavStatus status)
    {
        if (status.LastSyncAt != null && status.LastSyncAt != previous && status.LastRemotePath == target.RemotePath)
        {
            if (SyncConfirmed(target, status))
                return $"只读核对发现较新的成功记录（{Effect(status)}），当前请求仍缺少可关联的回执。";
            if (status.LastAction is "sync" or "upload" && status.LastSuccess == false)
                return status.SyncState == "diverged" ? ConflictNotice : "该路径有较新的失败记录，请核对原目标。";
        }
        return "只读核对未发现该路径的新同步结果，请在原目标核对备份。";
    }

    internal static string DescribeUploadReadback(DesktopWebDavConfigView before, DesktopWebDavConfigView after)
    {
        if (!SameUploadConfig(before, after)) return "只读核对发现已保存的配置发生变化，请在原目标核对备份。";
        return Readback(before.Target, before.Status.LastSyncAt, after.Status);
    }

    internal static JsonObject BuildUpdate(bool enabled, string url, string username, string remotePath,
        string password, bool clearPassword, string syncPassword, bool clearSyncPassword)
    {
        string trimmedUrl = url.Trim(), trimmedRemote = remotePath.Trim(), trimmedUser = username.Trim();
        if (clearPassword && password.Length > 0)
            throw new ArgumentException("不能同时输入新的 WebDAV 密码并勾选「清除已保存密码」。");
        if (clearSyncPassword && syncPassword.Length > 0)
            throw new ArgumentException("不能同时输入新的同步加密密码并勾选「清除已保存同步加密密码」。");
        var body = new JsonObject
        {
            ["enabled"] = enabled,
            ["url"] = trimmedUrl,
            ["username"] = trimmedUser,
            ["remote_path"] = trimmedRemote
        };
        if (password.Length > 0) body["password"] = password;
        if (clearPassword) body["clear_password"] = true;
        if (syncPassword.Length > 0) body["sync_password"] = syncPassword;
        if (clearSyncPassword) body["clear_sync_password"] = true;
        return body;
    }

    internal static string SecretState(bool configured, string typed, bool clear)
    {
        if (clear) return configured ? "将清除已保存的密钥" : "当前未设置，无需清除";
        if (typed.Length > 0) return configured ? "已输入新值，保存后替换" : "已输入新值，保存后设置";
        return configured ? "已设置（留空保留，不回显）" : "未设置";
    }

    internal static string LastOperation(DesktopWebDavStatus status)
    {
        if (status.LastSuccess == null) return "尚无同步记录";
        string result = status.LastSuccess switch
        {
            true => "成功",
            false => "失败",
            null => "尚无记录"
        };
        string time = DateTimeOffset.TryParse(status.LastSyncAt, CultureInfo.InvariantCulture, DateTimeStyles.None,
            out var stamp) ? stamp.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") : "—";
        return $"{Effect(status)} · {result} · {time}";
    }

    internal static string DescribeStatus(DesktopWebDavStatus? status)
    {
        if (status == null) return "尚未读取 WebDAV 桌面备份状态";
        var parts = new List<string>
        {
            State(status.SyncState),
            $"最近操作：{LastOperation(status)}"
        };
        if (status.LastUploadedBytes is { } bytes) parts.Add($"上次上传 {bytes} 字节");
        if (!string.IsNullOrWhiteSpace(status.LastRemotePath)) parts.Add($"远端 {status.LastRemotePath}");
        if (status.SyncState == "diverged") parts.Add(ConflictNotice);
        else if (status.LastSuccess == false && !string.IsNullOrWhiteSpace(status.LastMessage))
            parts.Add("失败详情：" + status.LastMessage);
        return string.Join("\n", parts);
    }

    internal static string DescribeConfig(DesktopWebDavConfigView view) =>
        $"配置：{(view.Configured ? "URL 与远端路径已填写" : "尚未填写完整")} · 已启用 {(view.Enabled ? "是" : "否")} · " +
        $"WebDAV 密码 {(view.PasswordConfigured ? "已设置" : "未设置")} · 同步加密密码 {(view.SyncPasswordConfigured ? "已设置" : "未设置")}";

    internal static string DescribePull(DesktopWebDavPullResult pull) =>
        $"已下载并校验备份 {pull.Id}：{pull.FileCount} 个配置文件，{pull.Bytes} 字节，来自 {pull.RemotePath}；" +
        $"本地保存于 {pull.Path}。本机配置未被修改。daemon 不提供下载列表接口，仅保留本次会话最近一次下载。";

    internal static string DescribeComparison(WebDavComparison? diff)
    {
        if (diff is not { LocalOnly: not null, RemoteOnly: not null, Changed: not null })
            return "本次下载未提供差异摘要，请先核对备份。";
        var lines = new List<string>();
        if (diff.LocalOnly.Length > 0) lines.Add("仅本机有（恢复时移除）：" + string.Join("、", diff.LocalOnly));
        if (diff.RemoteOnly.Length > 0) lines.Add("仅备份有：" + string.Join("、", diff.RemoteOnly));
        if (diff.Changed.Length > 0) lines.Add("内容不同：" + string.Join("、", diff.Changed));
        if (lines.Count == 0) return "下载时两端的便携配置内容一致。";
        lines.Add($"下载时的差异：连接档案 {diff.Profiles} 个 · 记忆条目 {diff.Memories} 条（含历史和归档）");
        return string.Join("\n", lines);
    }

    internal static string DescribeRestore(DesktopWebDavRestoreResult result)
    {
        string source = result.Source == "download"
            ? $"已下载备份 {result.DownloadId ?? "（ID 缺失）"}"
            : "重新下载的云端最新备份";
        return $"已从{source}恢复 {result.FileCount} 个配置文件；恢复前自动创建了回退快照 {result.BackupId}，可撤销。";
    }

    /// <summary>Choosing a specific downloaded backup requires a non-empty id; missing means stop
    /// instead of falling back to the remote latest backup.</summary>
    internal static bool RestoreDownloadIdUsable(string? id, out string? error)
    {
        string trimmed = (id ?? "").Trim();
        if (trimmed.Length == 0)
        {
            error = "没有可用的下载 ID：请先下载并校验备份；本次未恢复，也不会改为恢复云端最新备份。";
            return false;
        }
        if (trimmed.Contains('/') || trimmed.Contains('\\') || trimmed.Contains(".."))
        {
            error = "下载 ID 含非法路径字符；本次未恢复。";
            return false;
        }
        error = null;
        return true;
    }

    internal static string DescribeActionError(Exception error, string action)
    {
        if (error is DaemonApiException { Code: "webdav_sync_conflict" }) return ConflictNotice;
        if (error is DaemonApiException { Code: "credential_store_locked" })
            return $"{action}未执行：凭据库已锁定（409）。请先解锁后重新确认。";
        if (error is DaemonApiException { Code: "webdav_check_failed" })
            return "云端预检失败，未上传。请检查网络、地址和访问权限。";
        if (error is DaemonApiException { Code: "remote_instance_changed" })
            return "服务实例已切换。请重新连接并核对同步目标。";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.PreconditionFailed })
            return "WebDAV 目标已变更（412），请刷新配置后重新确认。";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.Conflict })
            return $"{action}被拒绝（409）。请刷新并核对服务状态。";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadGateway })
            return $"{action}失败（远端不可达、认证失败或超时）· {error.Message}";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadRequest })
            return $"{action}被拒绝 · {error.Message}";
        if (error is System.Net.Http.HttpRequestException { StatusCode: (System.Net.HttpStatusCode)413 })
            return $"{action}失败：数据超过 daemon 限制 · {error.Message}";
        return $"{action}失败 · {error.Message}";
    }
}
