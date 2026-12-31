using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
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

internal sealed record RiskCheck(string RiskLevel, bool? RequiresApproval = null);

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

    internal const string PingBindingUnsupported = "当前 daemon 不支持绑定 Ping 检测目标，请升级 daemon。";
    internal const string TerminalBindingUnsupported = "当前 daemon 不支持按已核对路由打开终端，请升级 daemon。";

    // Project only the public route fields expected by the daemon. The terminal header
    // and the Ping request carry the same route without unrelated host metadata.
    internal static object PublicConnectionRoute(ExpectedExecRoute route) => new
    {
        profiles = route.Profiles.Select(host => new
        {
            host.Name, host.Host, host.User, host.Port, host.KeyPath, host.JumpHost, host.ProxyId
        }),
        proxies = route.Proxies.Select(proxy => new
        {
            proxy.Id, proxy.Name, proxy.Protocol, proxy.Host, proxy.Port, proxy.Username
        })
    };

    internal static string BoundTerminalRouteHeader(ExpectedExecRoute route) =>
        Convert.ToBase64String(JsonSerializer.SerializeToUtf8Bytes(PublicConnectionRoute(route), ReviewJson));

    private async Task<Guid> ReadRouteInstance(string capability, string unsupported,
        Guid? expected, CancellationToken ct)
    {
        var health = await VerifyHealth(ct).ConfigureAwait(false);
        if (!Supports("remote.workflow") || !Supports(capability) ||
            !health.TryGetProperty("instance_id", out var field) || field.ValueKind != JsonValueKind.String ||
            !field.TryGetGuid(out var instance) || instance == Guid.Empty)
            throw new InvalidDataException(unsupported);
        if (expected is { } pinned && pinned != instance) throw new DaemonInstanceChangedException();
        return instance;
    }

    internal Task<Guid> PingInstance(CancellationToken ct, Guid? expected = null) =>
        ReadRouteInstance("remote.workflow.advanced", PingBindingUnsupported, expected, ct);

    internal Task<Guid> BoundTerminalInstance(CancellationToken ct, Guid? expected = null) =>
        ReadRouteInstance("terminal.bound_route", TerminalBindingUnsupported, expected, ct);

    internal async Task<(HostEntry[] Hosts, HostProxy[] Proxies)> PingDirectory(Guid instance, CancellationToken ct)
    {
        var hosts = MonitorGet<HostEntry[]>("hosts", instance, ct);
        var proxies = MonitorGet<HostProxy[]>("proxies", instance, ct);
        await Task.WhenAll(hosts, proxies).ConfigureAwait(false);
        await PingInstance(ct, instance).ConfigureAwait(false);
        return (await hosts.ConfigureAwait(false), await proxies.ConfigureAwait(false));
    }

    internal Task<PingResult[]> Ping(string[] hosts, int? timeoutSecs, ExpectedExecRoute[] routes,
        Guid instance, CancellationToken ct) =>
        Manage<PingResult[]>(HttpMethod.Post, "ping", new
        {
            hosts,
            timeout_secs = timeoutSecs,
            expected_routes = routes.Select(PublicConnectionRoute)
        }, ct, readOnly: true, transport: filesHttp, workflowInstance: instance, sending: () =>
        {
            if (!Supports("remote.workflow") || !Supports("remote.workflow.advanced"))
                throw new InvalidDataException(PingBindingUnsupported);
        });

    internal Task<ExecPreview> Preview(object request, CancellationToken ct) =>
        Manage<ExecPreview>(HttpMethod.Post, "exec/preview", request, ct, readOnly: true);

    internal Task<RiskCheck> CheckApproval(string command, string host, CancellationToken ct) =>
        Manage<RiskCheck>(HttpMethod.Post, "approval/check", new { command, host }, ct, readOnly: true);

    internal Task<HostPolicy> HostPolicy(string host, CancellationToken ct) =>
        Manage<HostPolicy>(HttpMethod.Get, $"hosts/{Uri.EscapeDataString(host)}/policy", null, ct, readOnly: true);
}
