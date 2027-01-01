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

/// <summary>P3 batch 2 records: local config snapshots, built-in templates,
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
/// daemon capabilities config.snapshots, config.templates, containers.discover and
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
