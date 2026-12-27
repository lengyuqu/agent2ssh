using System;
using System.Collections.Generic;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record ExpectedExecRoute(HostEntry[] Profiles, HostProxy[] Proxies);

internal sealed record ExecRequest(string Host, string Command,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Force = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? TimeoutSecs = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Stdin = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] long? MaxOutputBytes = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Reason = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChangeId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Source = null)
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? RequestId { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ExpectedExecRoute? ExpectedRoute { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ContainerCaptureTarget? ContainerTarget { get; init; }
}

internal sealed record ExecResult(string Host, string Command, int? ExitCode, string Stdout, string Stderr,
    long DurationMs, string RiskLevel, bool Truncated, long DroppedBytes,
    [property: JsonPropertyName("risk_unclassified")] bool RiskUnclassified)
{
    internal bool Ok => ExitCode == 0;
    internal string Outcome => ExitCode is { } code ? (code == 0 ? "成功" : $"退出码 {code}") : "无退出码";
}

internal sealed record ExecFailureEvidence
{
    public bool? Dispatched { get; init; }
    public bool? OutcomeUnknown { get; init; }
    public bool? ProcessStopped { get; init; }
    public bool? OutputComplete { get; init; }
    public string? Stdout { get; init; }
    public string? Stderr { get; init; }
    public bool? Truncated { get; init; }
    public int? DroppedBytes { get; init; }
}

internal sealed record ExecMultiResult(string Host, ExecResult? Result, string? Error)
{
    public ExecFailureEvidence? ErrorDetails { get; init; }
}

internal sealed record ExecMultiBatch(ExecMultiResult[] Results, int TotalHosts, int Successful, int Failed,
    int Skipped, bool StoppedEarly, int BatchesExecuted, long TotalDurationMs);

internal sealed record ExecMultiRequest(string[] Hosts, string Command,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Force = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? TimeoutSecs = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string[]? Tags = null)
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? RequestId { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ExpectedExecRoute[]? ExpectedRoutes { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? StrictPreflight { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Grouped { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Reason { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? ChangeId { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Source { get; init; }
}

internal sealed record ExitCodeGroup(int? ExitCode, string[] Hosts);
internal sealed record OutputDiff(string Host, string OutputSummary, bool DiffersFromFirst);
internal sealed record OutputComparison(bool Identical, string CommonPrefix, OutputDiff[] Diffs);

internal sealed record ExecComparison(int HostsCount, ExitCodeGroup[] ExitCodeGroups,
    OutputComparison StdoutComparison, OutputComparison StderrComparison, string Summary);

internal sealed record PingResult(string Host, bool Reachable, int? LatencyMs, string? Error);

internal sealed record PreviewTarget(string Host, string HostAddress, string Command, string RiskLevel,
    bool NeedsForce, bool Blocked, string? JumpHost, int TimeoutSecs);

internal sealed record ExecPreview(PreviewTarget[] Targets, string OverallRisk, bool RequiresApproval,
    string[] Warnings);

internal sealed record RiskCheck(string RiskLevel, string? MatchedRule);

internal sealed record HostPolicy(string Host, bool AiAllowed, string? RiskOverride, string Low, string Medium,
    string High, string[] Policies, string[] BlockedPatterns);

/// <summary>
/// PW03. Every route here is read-only except the four that execute; the compare view never
/// calls `/exec/compare` to look at a batch it already has, because that route runs the command
/// again. Comparison of captured results is computed locally instead.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<ExecResult> Exec(ExecRequest request, CancellationToken ct) =>
        Manage<ExecResult>(HttpMethod.Post, "exec", request, ct);

    internal Task<ExecResult> LocalExec(ExecRequest request, CancellationToken ct) =>
        Manage<ExecResult>(HttpMethod.Post, "local-exec", request, ct);

    internal async Task<ExecMultiBatch> ExecMulti(ExecMultiRequest request, CancellationToken ct)
    {
        var raw = await Manage<JsonElement>(HttpMethod.Post, "exec-multi", request, ct).ConfigureAwait(false);
        return ExecMultiParser.Parse(raw);
    }

    internal Task<PingResult[]> Ping(string[] hosts, int? timeoutSecs, CancellationToken ct) =>
        Manage<PingResult[]>(HttpMethod.Post, "ping", new { hosts, timeout_secs = timeoutSecs }, ct);

    internal Task<ExecPreview> Preview(object request, CancellationToken ct) =>
        Manage<ExecPreview>(HttpMethod.Post, "exec/preview", request, ct, readOnly: true);

    internal Task<RiskCheck> CheckRisk(string command, string? host, CancellationToken ct) =>
        Manage<RiskCheck>(HttpMethod.Post, "risk/check", new { command, host }, ct, readOnly: true);

    internal Task<HostPolicy> HostPolicy(string host, CancellationToken ct) =>
        Manage<HostPolicy>(HttpMethod.Get, $"hosts/{Uri.EscapeDataString(host)}/policy", null, ct, readOnly: true);
}
