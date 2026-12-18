using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// A persistent PTY session as `GET /sessions` actually returns it: identity only. The route
/// carries no liveness flag, so "closed" cannot be inferred from a missing field.
/// </summary>
internal sealed record DaemonSession(string Id, string Host)
{
    public override string ToString() => $"{Host} · {Id[..Math.Min(8, Id.Length)]}";
}

/// <summary>
/// A resident shell summary. The wire carries `dead`, not `alive` — treating a missing `alive`
/// as "dead" would report every live shell as exited.
/// </summary>
internal sealed record ResidentSummary(string Id, string Host, string Label, long IdleSecs, bool Dead)
{
    internal bool Alive => !Dead;
    internal string Detail => $"{Host} · {(Dead ? "已退出" : "存活")} · 空闲 {IdleSecs}s";
    public override string ToString() => $"{Label} · {Id[..Math.Min(8, Id.Length)]}";
}

/// <summary>
/// The non-consuming detail read for a resident shell: identity plus its rolling buffer. This is
/// the only read that does not take output away from another client.
/// </summary>
internal sealed record ResidentDetail(string Id, string Host, string Label, long IdleSecs, bool Dead,
    string Output, bool Truncated, long DroppedBytes)
{
    internal string State => Dead ? "已退出" : "存活";
}

/// <summary>
/// `GET /sessions/{id}/read` — note that this route <b>consumes</b> the buffered output (the
/// daemon's `read_session_handle` drains it), so it must never be used as a background poll.
/// It is only called when the user explicitly asks for one read.
/// </summary>
internal sealed record SessionReadOutput(string Output);

/// <summary>
/// PW15. The two session kinds have different shapes and different read semantics, and the
/// client has to respect both: persistent PTY sessions can only be read destructively, resident
/// shells have a non-consuming detail route.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<DaemonSession[]> Sessions(CancellationToken ct) =>
        ReadReview<DaemonSession[]>("sessions", ct);

    /// <summary>Drains buffered output. Call only on an explicit user action, never on a timer.</summary>
    internal Task<SessionReadOutput> ReadSessionOnce(string id, int timeoutMs, CancellationToken ct) =>
        ReadReview<SessionReadOutput>($"sessions/{Uri.EscapeDataString(id)}/read?timeout_ms={timeoutMs}", ct);

    internal Task<JsonElement> WriteSession(string id, string input, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"sessions/{Uri.EscapeDataString(id)}/write", new { input }, ct);

    internal Task<JsonElement> CloseSession(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"sessions/{Uri.EscapeDataString(id)}", null, ct);

    internal Task<ResidentSummary[]> ResidentSessions(CancellationToken ct) =>
        ReadReview<ResidentSummary[]>("resident-sessions", ct);

    /// <summary>The non-consuming read: safe to poll, and it does not count as idle activity.</summary>
    internal Task<ResidentDetail> ResidentDetail(string id, CancellationToken ct) =>
        ReadReview<ResidentDetail>($"resident-sessions/{Uri.EscapeDataString(id)}", ct);

    internal Task<JsonElement> CloseResident(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"resident-sessions/{Uri.EscapeDataString(id)}", null, ct);
}

/// <summary>One broadcast target: a terminal instance and the host it is connected to.</summary>
internal sealed record BroadcastTarget(string TerminalId, string Host);

/// <summary>
/// One per-target verdict. Both routes return the same shape; only `/terminal/broadcast` fills
/// <see cref="Sent"/> and <see cref="ApprovalGranted"/>.
/// </summary>
internal sealed record BroadcastTargetResult(
    [property: JsonPropertyName("terminal_id")] string TerminalId,
    string Host,
    [property: JsonPropertyName("risk_level")] string RiskLevel,
    [property: JsonPropertyName("requires_approval")] bool RequiresApproval,
    [property: JsonPropertyName("matched_policy")] string? MatchedPolicy,
    bool Authorized,
    [property: JsonPropertyName("approval_granted")] bool ApprovalGranted,
    bool Sent,
    string? Error);

/// <summary>
/// The single response type both broadcast routes return. A refusal is reported inside it with
/// HTTP 200, so `Error` is a per-target field, not an exception.
/// </summary>
internal sealed record BroadcastResult(
    [property: JsonPropertyName("broadcast_id")] Guid? BroadcastId,
    [property: JsonPropertyName("enqueued_any")] bool EnqueuedAny,
    [property: JsonPropertyName("all_or_nothing")] bool AllOrNothing,
    BroadcastTargetResult[] Targets)
{
    internal int Sent => Targets.Count(item => item.Sent);
    internal int Rejected => Targets.Count(item => !item.Sent);
    internal bool AnyRefused => Targets.Any(item => !item.Authorized);
    internal string OverallRisk => Targets
        .Select(item => item.RiskLevel)
        .OrderByDescending(Rank).FirstOrDefault() ?? "low";
    internal bool RequiresApproval => Targets.Any(item => item.RequiresApproval);

    private static int Rank(string risk) => risk switch
    {
        "blocked" => 3, "high" => 2, "medium" => 1, _ => 0
    };
}

/// <summary>
/// PW17. Both routes take the same body and return the same shape; the preview grants nothing.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<BroadcastResult> PreviewBroadcast(string command, BroadcastTarget[] targets,
        CancellationToken ct) =>
        Manage<BroadcastResult>(HttpMethod.Post, "terminal/broadcast/preview",
            BroadcastBody(command, targets, allOrNothing: true), ct, readOnly: true);

    internal Task<BroadcastResult> Broadcast(string command, BroadcastTarget[] targets, CancellationToken ct) =>
        Manage<BroadcastResult>(HttpMethod.Post, "terminal/broadcast",
            BroadcastBody(command, targets, allOrNothing: true), ct);

    private static object BroadcastBody(string command, BroadcastTarget[] targets, bool allOrNothing) => new
    {
        targets = targets.Select(item => new { terminal_id = item.TerminalId, host = item.Host }).ToArray(),
        command,
        all_or_nothing = allOrNothing
    };
}
