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

    internal static string DescribeUploadReadback(DesktopWebDavConfigView before, DesktopWebDavConfigView after)
    {
        if (!SameUploadConfig(before, after)) return "只读核对发现已保存的配置发生变化，请在原目标核对备份。";
        var status = after.Status;
        if (status.LastSyncAt != before.Status.LastSyncAt && UploadConfirmed(before.Target, status))
            return "只读核对读到该路径有较新的上传成功记录，当前请求仍缺少可关联的回执。";
        if (status.LastSyncAt != before.Status.LastSyncAt && status.LastAction == "upload" &&
            status.LastSuccess == false && status.LastRemotePath == before.RemotePath)
            return "只读核对读到该路径有较新的上传失败记录，请在原目标核对备份。";
        return "只读核对未发现该路径的新上传结果，请在原目标核对备份。";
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

    internal static string DescribeStatus(DesktopWebDavStatus? status)
    {
        if (status == null) return "尚未读取 WebDAV 桌面备份状态";
        string result = status.LastSuccess switch
        {
            true => "成功",
            false => "失败",
            null => "尚无记录"
        };
        string action = string.IsNullOrWhiteSpace(status.LastAction) ? "无" : status.LastAction;
        var parts = new List<string>
        {
            $"上次动作：{action} · {result}",
            string.IsNullOrWhiteSpace(status.LastSyncAt) ? "时间：—" : $"时间：{status.LastSyncAt}",
            $"同步状态：{(string.IsNullOrWhiteSpace(status.SyncState) ? "未知" : status.SyncState)}"
        };
        if (status.LastUploadedBytes is { } bytes) parts.Add($"上次上传 {bytes} 字节");
        if (!string.IsNullOrWhiteSpace(status.LastRemotePath)) parts.Add($"远端 {status.LastRemotePath}");
        string summary = string.IsNullOrWhiteSpace(status.SyncSummary) ? "" : "\n" + status.SyncSummary;
        string message = string.IsNullOrWhiteSpace(status.LastMessage) ? "" : "\n上次结果说明：" + status.LastMessage;
        return string.Join(" · ", parts) + summary + message;
    }

    internal static string DescribeConfig(DesktopWebDavConfigView view) =>
        $"配置：{(view.Configured ? "URL 与远端路径已填写" : "尚未填写完整")} · 已启用 {(view.Enabled ? "是" : "否")} · " +
        $"WebDAV 密码 {(view.PasswordConfigured ? "已设置" : "未设置")} · 同步加密密码 {(view.SyncPasswordConfigured ? "已设置" : "未设置")}";

    internal static string DescribePull(DesktopWebDavPullResult pull) =>
        $"已下载并校验备份 {pull.Id}：{pull.FileCount} 个配置文件，{pull.Bytes} 字节，来自 {pull.RemotePath}；" +
        $"本地保存于 {pull.Path}。本机配置未被修改。daemon 不提供下载列表接口，仅保留本次会话最近一次下载。";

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
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.Conflict })
            return $"{action}未执行：凭据库已锁定（409）。请先在「管理 → 凭据」解锁后重试；本次未保存任何内容。";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadGateway })
            return $"{action}失败（远端不可达、认证失败或超时）· {error.Message}";
        if (error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadRequest })
            return $"{action}被拒绝 · {error.Message}";
        if (error is System.Net.Http.HttpRequestException { StatusCode: (System.Net.HttpStatusCode)413 })
            return $"{action}失败：数据超过 daemon 限制 · {error.Message}";
        return $"{action}失败 · {error.Message}";
    }
}
