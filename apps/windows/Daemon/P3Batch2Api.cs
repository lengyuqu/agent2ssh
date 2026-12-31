using System;
using System.Collections.Generic;
using System.Globalization;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>P3 batch 2 records: local config snapshots, built-in templates, desktop WebDAV backup,
/// container discovery and clipboard redaction. Every shape mirrors docs/api.yaml field by field.</summary>
internal sealed record ConfigSnapshotInfo(
    string Id,
    string? Label,
    [property: JsonPropertyName("created_at")] DateTimeOffset? CreatedAt,
    string[] Files)
{
    public string DisplayLabel => string.IsNullOrWhiteSpace(Label) ? "未命名快照" : Label!;
    public string DisplayMeta => $"{(CreatedAt?.ToLocalTime().ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture) ?? "时间未知")} · {Files.Length} 个文件";
    public override string ToString()
    {
        string when = CreatedAt?.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) ?? "时间未知";
        return $"{Label ?? "（无标签）"} · {Id} · {when} · {Files.Length} 个文件（{string.Join("、", Files)}）";
    }
}

internal sealed record ConfigSnapshotRestoreResponse(
    ConfigSnapshotInfo Restored,
    [property: JsonPropertyName("rollback_snapshot_id")] string RollbackSnapshotId,
    [property: JsonPropertyName("rollback_snapshot")] ConfigSnapshotInfo RollbackSnapshot);

internal sealed record DeletedResult(bool Deleted);

internal sealed record ConfigTemplateInfo(string Id, string Name, string Description, string[] Files)
{
    public string DisplayFiles => string.Join(" · ", Files);
    public override string ToString() => $"{Name}（{Id}）· {Description}";
}

internal sealed record ConfigTemplateApplyResponse(
    [property: JsonPropertyName("template_id")] string TemplateId,
    [property: JsonPropertyName("applied_files")] string[] AppliedFiles,
    [property: JsonPropertyName("rollback_snapshot_id")] string RollbackSnapshotId,
    [property: JsonPropertyName("rollback_snapshot")] ConfigSnapshotInfo RollbackSnapshot);

internal sealed record DesktopWebDavStatus(
    bool Configured,
    bool Enabled,
    [property: JsonPropertyName("last_action")] string? LastAction,
    [property: JsonPropertyName("last_success")] bool? LastSuccess,
    [property: JsonPropertyName("last_message")] string? LastMessage,
    [property: JsonPropertyName("last_sync_at")] string? LastSyncAt,
    [property: JsonPropertyName("last_uploaded_bytes")] long? LastUploadedBytes,
    [property: JsonPropertyName("last_remote_path")] string? LastRemotePath,
    [property: JsonPropertyName("portable_digest")] string? PortableDigest,
    [property: JsonPropertyName("sync_state")] string? SyncState,
    [property: JsonPropertyName("sync_summary")] string? SyncSummary,
    [property: JsonPropertyName("sync_effect")] string? SyncEffect = null);

internal sealed record DesktopWebDavConfigView(
    bool Enabled,
    bool Configured,
    string Url,
    string? Username,
    [property: JsonPropertyName("remote_path")] string RemotePath,
    [property: JsonPropertyName("password_configured")] bool PasswordConfigured,
    [property: JsonPropertyName("sync_password_configured")] bool SyncPasswordConfigured,
    DesktopWebDavStatus Status)
{
    internal WebDavTarget Target => new(Url, Username ?? "", RemotePath, Enabled);
}

// Only the four non-secret, saved values compared by desktop_webdav::confirmed_config.
internal sealed record WebDavTarget(string Url, string Username, string RemotePath, bool Enabled)
{
    internal JsonObject Request(string? downloadId = null, bool syncContext = false)
    {
        var body = new JsonObject
        {
            ["expected_target"] = new JsonObject
            {
                ["url"] = Url, ["username"] = Username, ["remote_path"] = RemotePath, ["enabled"] = Enabled
            }
        };
        if (syncContext) body["sync_context"] = true;
        if (downloadId != null)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(downloadId);
            body["download_id"] = downloadId;
        }
        return body;
    }
}

internal sealed record WebDavComparison(
    [property: JsonPropertyName("local_only")] string[] LocalOnly,
    [property: JsonPropertyName("remote_only")] string[] RemoteOnly,
    string[] Changed, int Profiles, int Memories);

internal sealed record DesktopWebDavPullResult(
    string Id,
    string Path,
    long Bytes,
    [property: JsonPropertyName("file_count")] int FileCount,
    [property: JsonPropertyName("remote_path")] string RemotePath,
    WebDavComparison? Comparison = null);

internal sealed record DesktopWebDavRestoreResult(
    [property: JsonPropertyName("backup_id")] string BackupId,
    [property: JsonPropertyName("file_count")] int FileCount,
    string Source,
    [property: JsonPropertyName("download_id")] string? DownloadId,
    [property: JsonPropertyName("remote_path")] string RemotePath);

internal sealed record ContainerRuntimeInfo(
    string Runtime,
    [property: JsonPropertyName("display_name")] string DisplayName,
    string? Binary,
    bool Supported,
    bool Available,
    bool Selected,
    [property: JsonPropertyName("unsupported_reason")] string? UnsupportedReason,
    [property: JsonPropertyName("service_running")] bool? ServiceRunning,
    [property: JsonPropertyName("start_command")] string? StartCommand)
{
    public override string ToString() => $"{DisplayName}（{Runtime}）";
}

internal sealed record ContainerRuntimesResponse(ContainerRuntimeInfo[] Runtimes, string? Selected, string? Reason);

internal sealed record ContainerDiscoveryTarget(
    string Id,
    string Platform,
    string Context,
    [property: JsonPropertyName("container_id")] string ContainerId,
    [property: JsonPropertyName("container_name")] string ContainerName,
    string Image,
    string Status,
    [property: JsonPropertyName("exec_args")] string[] ExecArgs,
    [property: JsonPropertyName("exec_binary")] string ExecBinary,
    string? Namespace)
{
    [JsonPropertyName("instance_id")]
    public string? InstanceId { get; init; }

    internal string ShortId => ContainerId.Length <= 12 ? ContainerId : ContainerId[..12];
    public string Display => $"{ContainerName} · {Platform}{(string.IsNullOrEmpty(Namespace) ? "" : " / " + Namespace)} · {Status} · {Image} · {ShortId}";
    public override string ToString() => Display;
}

internal sealed record ContainerCaptureTarget(string Platform, string Context, string TargetId,
    string ContainerId, string? Namespace, string? InstanceId, string ExecBinary, string[] ExecArgs)
{
    [JsonIgnore]
    internal string Host => $"local:{Platform}:{ContainerId}";

    internal static ContainerCaptureTarget From(ContainerDiscoveryTarget target) =>
        new(target.Platform, target.Context, target.Id, target.ContainerId, target.Namespace,
            target.InstanceId, target.ExecBinary, (string[])target.ExecArgs.Clone());
}

internal sealed record ContainersResponse(ContainerDiscoveryTarget[] Containers, string? Reason);

internal sealed record ContainerStartOutcome(
    string Runtime,
    [property: JsonPropertyName("display_name")] string DisplayName,
    bool Started,
    [property: JsonPropertyName("start_command")] string? StartCommand);

internal sealed record ClipboardRedaction(string Redacted);

/// <summary>P3 batch 2 / PW18, PW19, PW21, PW22. These routes are admin-only and covered by the
/// daemon capabilities config.snapshots, config.templates, webdav.sync, containers.discover and
/// redact.clipboard; the UI checks those before enabling a control.</summary>
internal sealed partial class DaemonClient
{
    internal Task<ConfigSnapshotInfo[]> ConfigSnapshots(CancellationToken ct) =>
        ReadReview<ConfigSnapshotInfo[]>("config/snapshots", ct);

    internal Task<ConfigSnapshotInfo> CreateConfigSnapshot(string? label, CancellationToken ct) =>
        Manage<ConfigSnapshotInfo>(HttpMethod.Post, "config/snapshots",
            new JsonObject { ["label"] = string.IsNullOrWhiteSpace(label) ? null : label.Trim() }, ct);

    internal Task<ConfigSnapshotRestoreResponse> RestoreConfigSnapshot(string id, CancellationToken ct) =>
        Manage<ConfigSnapshotRestoreResponse>(HttpMethod.Post,
            $"config/snapshots/{Uri.EscapeDataString(id)}/restore", new JsonObject(), ct);

    internal async Task<bool> DeleteConfigSnapshot(string id, CancellationToken ct)
    {
        var answer = await Manage<DeletedResult>(HttpMethod.Delete,
            $"config/snapshots/{Uri.EscapeDataString(id)}", null, ct).ConfigureAwait(false);
        return answer.Deleted;
    }

    internal Task<ConfigTemplateInfo[]> ConfigTemplates(CancellationToken ct) =>
        ReadReview<ConfigTemplateInfo[]>("config/templates", ct);

    internal Task<ConfigTemplateApplyResponse> ApplyConfigTemplate(string templateId, CancellationToken ct) =>
        Manage<ConfigTemplateApplyResponse>(HttpMethod.Post, "config/templates/apply",
            new JsonObject { ["templateId"] = templateId }, ct);

    internal Task<DesktopWebDavConfigView> WebDavConfig(CancellationToken ct) =>
        ReadReview<DesktopWebDavConfigView>("webdav/config", ct);

    internal Task<DesktopWebDavConfigView> SaveWebDavConfig(JsonObject body, CancellationToken ct) =>
        Manage<DesktopWebDavConfigView>(HttpMethod.Put, "webdav/config", body, ct);

    internal Task<DesktopWebDavStatus> TestWebDav(CancellationToken ct) =>
        Manage<DesktopWebDavStatus>(HttpMethod.Post, "webdav/test", new JsonObject(), ct, readOnly: true);

    internal Task<DesktopWebDavConfigView> WebDavConfig(Guid instance, CancellationToken ct) =>
        Manage<DesktopWebDavConfigView>(HttpMethod.Get, "webdav/config", null, ct, readOnly: true,
            workflowInstance: instance);

    internal Task<DesktopWebDavStatus> PushWebDav(WebDavTarget target, CancellationToken ct,
        Guid? instance = null, Action? sending = null, bool syncContext = false)
    {
        var request = target.Request(syncContext: syncContext);
        return Manage<DesktopWebDavStatus>(HttpMethod.Post, "webdav/push", request, ct,
            workflowInstance: instance, sending: sending);
    }

    internal Task<DesktopWebDavPullResult> PullWebDav(WebDavTarget target, CancellationToken ct) =>
        Manage<DesktopWebDavPullResult>(HttpMethod.Post, "webdav/pull", target.Request(), ct);

    /// <summary>With a download id restores that exact pulled backup; with null re-fetches the
    /// current remote backup. Never fall back to the remote backup when an id was selected.</summary>
    internal Task<DesktopWebDavRestoreResult> RestoreWebDav(WebDavTarget target, string? downloadId, CancellationToken ct,
        Guid? instance = null, Action? sending = null) =>
        Manage<DesktopWebDavRestoreResult>(HttpMethod.Post, "webdav/restore", target.Request(downloadId), ct,
            workflowInstance: instance, sending: sending);

    internal Task<ContainerRuntimesResponse> ContainerRuntimes(CancellationToken ct) =>
        ReadReview<ContainerRuntimesResponse>("containers/runtimes", ct);

    internal Task<ContainersResponse> Containers(bool includeStopped, string? runtime, CancellationToken ct)
    {
        string query = $"containers?includeStopped={(includeStopped ? "true" : "false")}";
        if (!string.IsNullOrWhiteSpace(runtime)) query += "&runtime=" + Uri.EscapeDataString(runtime);
        return ReadReview<ContainersResponse>(query, ct);
    }

    internal Task<ContainerStartOutcome> StartContainerService(string runtime, CancellationToken ct) =>
        Manage<ContainerStartOutcome>(HttpMethod.Post, "containers/start-service", new JsonObject { ["runtime"] = runtime }, ct);

    /// <summary>Read-only at the daemon: applies the copy-redaction rules and returns the text to
    /// place on the clipboard. A failure (413, 500, 401) never returns the original text.</summary>
    internal Task<ClipboardRedaction> RedactClipboard(string text, CancellationToken ct) =>
        Manage<ClipboardRedaction>(HttpMethod.Post, "redact/clipboard", new JsonObject { ["text"] = text }, ct, readOnly: true);
}
