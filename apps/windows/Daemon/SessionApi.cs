using System;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>A persistent PTY session the daemon owns (F40).</summary>
internal sealed record DaemonSession(string Id, string Host, string? Source, DateTimeOffset? OpenedAt,
    bool Alive, string? Label)
{
    internal string Detail => $"{Host}{(Source == null ? "" : $" · {Source}")} · {(Alive ? "活动" : "已关闭")}";
    public override string ToString() => $"{Host} · {Id[..Math.Min(8, Id.Length)]}";
}

/// <summary>A resident shell the daemon keeps warm (F41).</summary>
internal sealed record ResidentSession(string Id, string Host, string? Label, bool Alive, int IdleSecs,
    string? Status)
{
    internal string Detail => $"{Host} · {(Alive ? "存活" : "已退出")} · 空闲 {IdleSecs}s";
    public override string ToString() => $"{Label ?? Host} · {Id[..Math.Min(8, Id.Length)]}";
}

/// <summary>The tail a read returns: buffered output plus the session's own state.</summary>
internal sealed record SessionRead(string Id, string Output, bool Alive, string? State);

/// <summary>PW15. Both session kinds are daemon-owned, so this surface only observes and closes.</summary>
internal sealed partial class DaemonClient
{
    internal Task<DaemonSession[]> Sessions(CancellationToken ct) =>
        ReadReview<DaemonSession[]>("sessions", ct);

    internal Task<SessionRead> ReadSession(string id, CancellationToken ct) =>
        ReadReview<SessionRead>($"sessions/{Uri.EscapeDataString(id)}/read", ct);

    internal Task<JsonElement> WriteSession(string id, string input, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Post, $"sessions/{Uri.EscapeDataString(id)}/write", new { input }, ct);

    internal Task<JsonElement> CloseSession(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"sessions/{Uri.EscapeDataString(id)}", null, ct);

    internal Task<ResidentSession[]> ResidentSessions(CancellationToken ct) =>
        ReadReview<ResidentSession[]>("resident-sessions", ct);

    internal Task<JsonElement> CloseResident(string id, CancellationToken ct) =>
        Manage<JsonElement>(HttpMethod.Delete, $"resident-sessions/{Uri.EscapeDataString(id)}", null, ct);
}

/// <summary>One broadcast target: a terminal id plus the host it belongs to.</summary>
internal sealed record BroadcastTarget(string TerminalId, string Host);

internal sealed record BroadcastPreviewTarget(string Host, string? TerminalId, string RiskLevel,
    bool NeedsApproval, bool Blocked, string? Reason);

internal sealed record BroadcastPreview(BroadcastPreviewTarget[] Targets, string OverallRisk,
    bool RequiresApproval, string[] Warnings);

internal sealed record BroadcastResult(int Sent, int Rejected, string[] Hosts, string? Error);

/// <summary>
/// PW17. Preview first, then submit: the daemon authorizes the whole batch and rejects it as a
/// unit, so a refusal must leave every terminal untouched.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<BroadcastPreview> PreviewBroadcast(string command, BroadcastTarget[] targets,
        CancellationToken ct) =>
        Manage<BroadcastPreview>(HttpMethod.Post, "terminal/broadcast/preview",
            new { command, targets = targets.Select(item => new { terminal_id = item.TerminalId, host = item.Host }) },
            ct, readOnly: true);

    internal Task<BroadcastResult> Broadcast(string command, BroadcastTarget[] targets, CancellationToken ct) =>
        Manage<BroadcastResult>(HttpMethod.Post, "terminal/broadcast",
            new { command, targets = targets.Select(item => new { terminal_id = item.TerminalId, host = item.Host }) },
            ct);
}
