using System;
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
internal sealed record ForwardStatus(Guid Id, string Host, string State, bool Connected, bool Listening,
    int Connections, long BytesTx, long BytesRx, int? EffectivePort)
{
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
internal sealed record NetcattyRequest(string Path,
    [property: JsonPropertyName("dryRun")] bool DryRun,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Service = null,
    [property: JsonPropertyName("skipCredentials")]
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? SkipCredentials = null);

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
    internal string Headline => DryRun
        ? $"预览：将导入 {HostsPlanned} 台主机"
        : $"已导入 {Imported.Length} 台主机" + (Skipped.Length == 0 ? "" : $" · 跳过已存在 {Skipped.Length} 台");
}

internal sealed partial class DaemonClient
{
    internal Task<NetcattyReport> ImportNetcatty(NetcattyRequest request, CancellationToken ct) =>
        Manage<NetcattyReport>(HttpMethod.Post, "hosts/import-netcatty", request, ct, readOnly: request.DryRun);
}
