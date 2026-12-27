using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One rule's live state, from `GET /forwards/stats`. This is the only source of a tunnel's
/// counters and of the port it is actually listening on: `effective_port` is null unless the
/// listener is live, so a stopped rule can never be shown as bound.
/// </summary>
internal sealed record ForwardSavedPolicy(bool AutoStart, bool DesiredRunning);
internal sealed record ForwardProbe(bool Reachable, DateTimeOffset? CheckedAt, string? Error);
internal sealed record ForwardControlResult(bool Ok, ForwardProbe? TargetProbe);
internal sealed record ForwardStatus(Guid Id, string Host, string State, bool Connected, bool Listening,
    int Connections, long BytesTx, long BytesRx, int? EffectivePort)
{
    public bool? Configured { get; init; }
    public ForwardSavedPolicy? Saved { get; init; }
    public ForwardProbe? TargetProbe { get; init; }

    internal string SavedLabel => Saved is not { } policy ? ""
        : policy.AutoStart
            ? (policy.DesiredRunning ? "服务重启时恢复" : "已保存规则 · 启动后随服务恢复")
            : "已保存规则";

    internal string ProbeLabel => TargetProbe is not { } probe ? ""
        : (probe.Reachable ? "上次检测目标可达" : $"上次检测目标不可达 · {probe.Error}") +
          (probe.CheckedAt is { } at ? $" · {at.ToLocalTime():yyyy-MM-dd HH:mm:ss}" : "");

    internal string StateLabel => State switch
    {
        "active" => Listening ? "监听中" : "已连接，未监听",
        "starting" => "正在启动",
        "stopped" => "已停止",
        "error" => "出错",
        "stopping_error" => "停止出错",
        _ => State
    };

    internal string Traffic => $"{Connections} 连接 · ↑ {Bytes(BytesTx)} · ↓ {Bytes(BytesRx)}";

    internal static string Bytes(long value) => value switch
    {
        < 1024 => $"{value} B",
        < 1024 * 1024 => $"{value / 1024.0:N1} KiB",
        < 1024L * 1024 * 1024 => $"{value / (1024.0 * 1024):N1} MiB",
        _ => $"{value / (1024.0 * 1024 * 1024):N2} GiB"
    };
}

/// <summary>The read-only text preview of one remote file (PA02).</summary>
internal sealed record TerminalFilePreview(bool Ok, long Size, bool Truncated, bool Binary, string? Content)
{
    internal string Summary => Binary ? $"二进制文件 · {ForwardStatus.Bytes(Size)}"
        : Truncated ? $"文件超过预览上限 · {ForwardStatus.Bytes(Size)}"
        : $"文本 · {ForwardStatus.Bytes(Size)}";
}

/// <summary>
/// PW01 statistics (F39). `forwards.stats` is a separate capability: an older daemon answers
/// 404, and the console then says the counters are unavailable instead of inventing them.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<ForwardStatus[]> ForwardStats(CancellationToken ct) =>
        ReadReview<ForwardStatus[]>("forwards/stats", ct);
}

/// <summary>PW05 Netcatty import (F15). `dryRun` maps and counts without writing anything.</summary>
internal sealed record ForwardControlRequest(string Action,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] Guid[]? Ids = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] ForwardRule? Rule = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? AutoStart = null);
internal sealed record ForwardControlRow(Guid Id, ForwardControlResult? Result, int? Status, DaemonOperationError? Error)
{
    internal string Outcome => Error != null ? Error.Text
        : Result?.TargetProbe is { } probe
            ? (probe.Reachable ? "目标可达" : $"目标不可达 · {probe.Error}")
            : Result?.Ok == true ? "操作成功" : "结果待确认";
}
internal sealed record ForwardControlReport(ForwardControlRow[] Results);
internal sealed record ForwardSaveResult(ForwardRule Rule, bool AutoStart);

internal sealed partial class DaemonClient
{
    internal Task<ForwardControlReport> ForwardControl(string action, Guid[] ids, CancellationToken ct, Guid? expectedInstance = null) =>
        Manage<ForwardControlReport>(HttpMethod.Post, "forwards/control",
            new ForwardControlRequest(action, Ids: ids), ct, workflowInstance: expectedInstance);

    internal Task<ForwardSaveResult> SaveCurrentForward(ForwardRule rule, bool autoStart, CancellationToken ct, Guid? expectedInstance = null) =>
        Manage<ForwardSaveResult>(HttpMethod.Post, "forwards/control",
            new ForwardControlRequest("save_current", Rule: rule, AutoStart: autoStart), ct, workflowInstance: expectedInstance);
}

internal sealed record NetcattyRequest(string Path,
    [property: JsonPropertyName("dryRun")] bool DryRun,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Service = null,
    [property: JsonPropertyName("skipCredentials")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? SkipCredentials = null,
    [property: JsonPropertyName("incremental")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Incremental = null,
    [property: JsonPropertyName("expectedPlan")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ExpectedPlan = null,
    [property: JsonPropertyName("selectedIndices")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int[]? SelectedIndices = null,
    [property: JsonPropertyName("overwriteConflicts")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int[]? OverwriteConflicts = null,
    [property: JsonPropertyName("copyConflicts")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int[]? CopyConflicts = null);

internal sealed record NetcattyReport(
    [property: JsonPropertyName("dryRun")] bool DryRun,
    [property: JsonPropertyName("hostsPlanned")] int HostsPlanned,
    [property: JsonPropertyName("hostsImported")] string[]? HostsImported,
    [property: JsonPropertyName("hostsSkippedExisting")] string[]? HostsSkippedExisting,
    [property: JsonPropertyName("hostsRenamed")] string[][]? HostsRenamed,
    [property: JsonPropertyName("keysWritten")] string[]? KeysWritten,
    [property: JsonPropertyName("keysSkippedExisting")] string[]? KeysSkippedExisting,
    [property: JsonPropertyName("passwordsSealed")] int PasswordsSealed,
    [property: JsonPropertyName("groupsCreated")] string[]? GroupsCreated,
    [property: JsonPropertyName("snippetsImported")] string[]? SnippetsImported,
    [property: JsonPropertyName("snippetsSkippedExisting")] string[]? SnippetsSkippedExisting,
    [property: JsonPropertyName("jumpHostsLinked")] int JumpHostsLinked,
    [property: JsonPropertyName("warnings")] string[]? Warnings,
    [property: JsonPropertyName("forwardsNotImported")] string[]? ForwardsNotImported)
{
    // The report lists names rather than counts, so a dry run and a real import share one shape
    // and the dialog can show exactly which hosts are involved.
    internal string[] Imported => HostsImported ?? [];
    internal string[] Skipped => HostsSkippedExisting ?? [];

    /// <summary>The one-line summary the dialog shows above the detail.</summary>
    [property: JsonPropertyName("planToken")] public string? PlanToken { get; init; }
    [property: JsonPropertyName("incremental")] public bool? Incremental { get; init; }
    [property: JsonPropertyName("hostsUpdated")] public string[]? HostsUpdated { get; init; }
    [property: JsonPropertyName("hostsConflicts")] public int[]? HostsConflicts { get; init; }
    [property: JsonPropertyName("hostsFailed")] public int[]? HostsFailed { get; init; }
    [property: JsonPropertyName("hostsNotSelected")] public int[]? HostsNotSelected { get; init; }
    [property: JsonPropertyName("passphrasesSealed")] public int? PassphrasesSealed { get; init; }
    [property: JsonPropertyName("hostsDispositions")] public NetcattyDisposition[]? HostsDispositions { get; init; }

    internal string Headline => DryRun
        ? $"预览：将导入 {HostsPlanned} 台主机"
        : $"已导入 {Imported.Length} 台主机" + (Skipped.Length == 0 ? "" : $" · 跳过已存在 {Skipped.Length} 台");
}

internal sealed record NetcattyImportTarget(
    [property: JsonPropertyName("alias")] string Alias,
    [property: JsonPropertyName("hostname")] string Hostname,
    [property: JsonPropertyName("port")] int Port,
    [property: JsonPropertyName("username")] string? Username,
    [property: JsonPropertyName("group")] string Group,
    [property: JsonPropertyName("jumpAlias")] string? JumpAlias,
    [property: JsonPropertyName("keyPath")] string? KeyPath,
    [property: JsonPropertyName("proxyId")] string? ProxyId);

internal sealed record NetcattyDisposition(
    [property: JsonPropertyName("recordIndex")] int RecordIndex,
    [property: JsonPropertyName("sourceLabel")] string SourceLabel,
    [property: JsonPropertyName("hostname")] string Hostname,
    [property: JsonPropertyName("port")] int Port,
    [property: JsonPropertyName("alias")] string Alias,
    [property: JsonPropertyName("disposition")] string Disposition,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("changes")] string[]? Changes,
    [property: JsonPropertyName("conflictAlias")] string? ConflictAlias,
    [property: JsonPropertyName("target")] NetcattyImportTarget? Target)
{
    public int Id => RecordIndex;
    internal bool Selectable => Disposition is "imported" or "updated" or "conflict";
    internal string TargetSummary => Target is not { } target ? "" :
        $"{target.Alias} · {(target.Username is { Length: > 0 } user ? user + "@" : "")}{target.Hostname}:{target.Port} · {target.Group}" +
        (target.JumpAlias is { Length: > 0 } jump ? $" · 跳板 {jump}" : "") +
        (target.ProxyId is { Length: > 0 } proxy ? $" · 代理 {proxy}" : "") +
        (target.KeyPath is { Length: > 0 } key ? $" · 密钥 {key}" : "");
}

internal sealed record DaemonOperationError
{
    public string? Code { get; init; }
    public string? Message { get; init; }
    public string? Error { get; init; }
    public JsonElement? Details { get; init; }
    internal string Text => string.Join(" · ", new[] { Code, Message ?? Error }.Where(item => !string.IsNullOrEmpty(item)));
    internal ExecFailureEvidence? ExecutionEvidence => Details is { ValueKind: JsonValueKind.Object } details
        ? JsonSerializer.Deserialize<ExecFailureEvidence>(details.GetRawText(), DaemonClient.ReviewJson) : null;
}

internal sealed partial class DaemonClient
{
    internal Task<NetcattyReport> ImportNetcatty(NetcattyRequest request, CancellationToken ct) =>
        Manage<NetcattyReport>(HttpMethod.Post, "hosts/import-netcatty", request, ct, readOnly: request.DryRun);
}
