using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed class DaemonInstanceChangedException() : IOException("daemon 实例、配置目录或版本不一致，请重新发现");

internal sealed record ApprovalContext(string? HostAddress, string? Source, string? Reason, string? ChangeId,
    ApprovalRisk? RiskDetails, bool? Rewritable = null);
internal sealed record ApprovalRisk(string? MatchedPolicy, bool RiskUnclassified);
internal sealed record Approval(Guid Id, string Host, string Command, string RiskLevel, DateTimeOffset RequestedAt,
    long TtlSecs, string Status, ApprovalContext? Context, string? RewrittenCommand = null)
{
    internal DateTimeOffset ExpiresAt => RequestedAt.AddSeconds(TtlSecs);
}

internal sealed record GateStatus(string Mode, string? Reason, string? UpdatedBy, DateTimeOffset? UpdatedAt)
{
    internal bool Paused => Mode == "paused";
}

internal sealed record AuditEntry(DateTimeOffset Ts, string Host, string Command, string RiskLevel, string? Source,
    string? Action, string? Outcome, string? Decision, string? DecidedBy, int? ExitCode, double DurationMs,
    string? Reason, string? ChangeId, string? OriginalCommand, bool RiskUnclassified)
{
    public Guid Id { get; init; }
    [System.Text.Json.Serialization.JsonIgnore]
    internal JsonElement Raw { get; init; }
    internal bool TerminalInput => Action == "terminal_send" ||
        (Action == null && DurationMs == 0 && Command.StartsWith("terminal command ", StringComparison.Ordinal));
    internal string InsertableCommand => TerminalInput && Command.StartsWith("terminal command ", StringComparison.Ordinal)
        ? Command["terminal command ".Length..] : Command;
    internal string? TargetKind => Raw.ValueKind == JsonValueKind.Object && Raw.TryGetProperty("target_kind", out var kind)
        && kind.ValueKind == JsonValueKind.String ? kind.GetString() : null;
    internal bool Prevented => Decision is "rejected" or "timed_out" or "blocked";
}

internal sealed record DaemonEvent(Guid Id, string EventType, DateTimeOffset Timestamp, JsonElement Data)
{
    internal bool Visible => EventType is not ("session_input" or "session_output" or "exec_output");
    internal string? Detail(string key) => Data.ValueKind == JsonValueKind.Object && Data.TryGetProperty(key, out var value)
        && value.ValueKind == JsonValueKind.String ? value.GetString() : null;

    internal Guid? ApprovalId => EventType is "approval_requested" or "approval_responded"
        ? DetailId("id") : DetailId("approval_id");
    internal Guid? AuditId => DetailId("audit_id");
    private Guid? DetailId(string key) => Guid.TryParse(Detail(key), out var id) && id != Guid.Empty ? id : null;
}

internal sealed record ReviewSnapshot(Approval[] Approvals, GateStatus Gate, Guid? ApprovalInstance = null);

/// <summary>Keep request identity for the lifetime of a review connection, including SSE reconnects.</summary>
internal sealed class ApprovalArrivals
{
    private readonly HashSet<Guid> seen = new();

    internal Approval[] Observe(IEnumerable<Approval> approvals, DateTimeOffset now) => approvals
        .Where(item => item.Status == "pending" && item.ExpiresAt > now && seen.Add(item.Id))
        .OrderBy(item => item.RequestedAt).ToArray();
}

internal static class ApprovalHistory
{
    internal static Approval[] Select(IEnumerable<Approval> approvals, bool today, DateTimeOffset now, TimeZoneInfo zone) =>
        approvals.Where(item => item.Status != "pending" && (!today ||
            TimeZoneInfo.ConvertTime(item.RequestedAt, zone).Date == TimeZoneInfo.ConvertTime(now, zone).Date))
            .DistinctBy(item => item.Id).OrderByDescending(item => item.RequestedAt).ThenBy(item => item.Id).ToArray();
}

internal enum AuditFormat { Jsonl, Csv }

internal sealed record AuditQuery(string Host, string Agent, string Decision, string Search,
    DateTimeOffset? Since, DateTimeOffset? Until, int Limit)
{
    internal string Path(AuditFormat? format = null)
    {
        (string Key, string? Value)[] fields =
        [
            ("host", Host), ("agent", Agent), ("decision", Decision), ("search", Search),
            ("since", Since?.UtcDateTime.ToString("O")), ("until", Until?.UtcDateTime.ToString("O")),
            ("limit", Limit.ToString(System.Globalization.CultureInfo.InvariantCulture)),
            ("format", format?.ToString().ToLowerInvariant())
        ];
        return (format == null ? "audit?" : "audit/export?") + string.Join('&', fields
            .Where(field => !string.IsNullOrEmpty(field.Value))
            .Select(field => field.Key + "=" + Uri.EscapeDataString(field.Value!)));
    }
}

internal sealed partial class DaemonClient
{
    internal static readonly JsonSerializerOptions ReviewJson = new(JsonSerializerDefaults.Web)
    {
        PropertyNamingPolicy = JsonNamingPolicy.SnakeCaseLower
    };

    internal async Task<ReviewSnapshot> Review(CancellationToken ct, Guid? expectedInstance = null)
    {
        var instance = ApprovalInstance(await VerifyHealth(ct).ConfigureAwait(false));
        if (expectedInstance != null && instance != expectedInstance) throw new DaemonInstanceChangedException();
        var approvals = ReadReview<Approval[]>("approvals", ct);
        var gate = ReadReview<GateStatus>("gate", ct);
        await Task.WhenAll(approvals, gate).ConfigureAwait(false);
        if (expectedInstance != null &&
            ApprovalInstance(await VerifyHealth(ct).ConfigureAwait(false)) != expectedInstance)
            throw new DaemonInstanceChangedException();
        return new(await approvals.ConfigureAwait(false), await gate.ConfigureAwait(false), instance);
    }

    private Guid? ApprovalInstance(JsonElement health) =>
        Supports("approval.notification_instance") && health.TryGetProperty("instance_id", out var value) &&
        value.ValueKind == JsonValueKind.String && value.TryGetGuid(out var id) && id != Guid.Empty ? id : null;

    internal async Task<AuditEntry[]> Audit(AuditQuery query, CancellationToken ct)
    {
        await Verify(ct).ConfigureAwait(false);
        var raw = await ReadReview<JsonElement[]>(query.Path(), ct).ConfigureAwait(false);
        await Verify(ct).ConfigureAwait(false);
        return raw.Select(item => (item.Deserialize<AuditEntry>(ReviewJson) ??
            throw new InvalidDataException("无效的审计记录")) with { Raw = item }).ToArray();
    }

    internal async Task<byte[]> ExportAudit(AuditQuery query, AuditFormat format, CancellationToken ct)
    {
        await Verify(ct).ConfigureAwait(false);
        using var response = await http.GetAsync(query.Path(format), ct).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        var data = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        await Verify(ct).ConfigureAwait(false);
        return data;
    }

    internal Task Decide(Guid id, bool approve, CancellationToken ct) =>
        Write($"approvals/{id:D}/{(approve ? "approve" : "reject")}", new ByteArrayContent([]), ct);

    private sealed record ApprovalAcknowledgment(bool Ok);

    internal async Task DecideConfirmed(Guid id, bool approve, Guid instance, CancellationToken ct, Action sending)
    {
        var ack = await Manage<ApprovalAcknowledgment>(HttpMethod.Post,
            $"approvals/{id:D}/{(approve ? "approve" : "reject")}", new { }, ct,
            approvalInstance: instance, sending: sending).ConfigureAwait(false);
        if (!ack.Ok)
            throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认审批决定"));
    }

    internal async Task RewriteApproval(Guid id, string command, Guid instance, CancellationToken ct, Action sending)
    {
        var ack = await Manage<ApprovalAcknowledgment>(HttpMethod.Post, $"approvals/{id:D}/approve",
            new { command }, ct, approvalInstance: instance, sending: sending).ConfigureAwait(false);
        if (!ack.Ok)
            throw new ManagementResultUnknownException(new InvalidDataException("daemon 未确认审批改写"));
    }

    // Approval history can be unavailable even when the Gate is healthy. Retry only the
    // independent reads, within one deadline, and reject a daemon switch during the read.
    internal async Task<GateStatus> ReadGateAfterChange(CancellationToken ct)
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(10));
        for (int attempt = 0; ; attempt++)
        {
            using var read = CancellationTokenSource.CreateLinkedTokenSource(budget.Token);
            read.CancelAfter(TimeSpan.FromSeconds(3));
            try
            {
                await Verify(read.Token).ConfigureAwait(false);
                var gate = await ReadReview<GateStatus>("gate", read.Token).ConfigureAwait(false);
                await Verify(read.Token).ConfigureAwait(false);
                return gate;
            }
            catch (Exception ex) when (attempt < 2 && !budget.IsCancellationRequested &&
                (ex is OperationCanceledException ||
                 ex is HttpRequestException httpError && (int?)httpError.StatusCode is null or 408 or >= 500))
            {
                await Task.Delay(attempt == 0 ? 120 : 300, budget.Token).ConfigureAwait(false);
            }
        }
    }

    /// <summary>WA04 C4: returns what daemon actually persisted (Manage&lt;T&gt; throws
    /// ManagementResultUnknownException for lost replies/5xx and DaemonApiException for 4xx,
    /// so the caller can classify refusal vs unknown without guessing).</summary>
    internal Task<GateStatus> SetGate(bool pause, string? reason, CancellationToken ct) =>
        Manage<GateStatus>(HttpMethod.Post, pause ? "gate/pause" : "gate/resume",
            new { source = "native", reason }, ct);

    /// <summary>
    /// PW11: the operator's approval posture. `ask` shows a card for what the policy flags,
    /// `auto` lets the risk engine pass low and medium on its own, `full` raises no cards at all.
    /// `blocked` rules still refuse in every posture — "full" is not "no oversight".
    /// </summary>
    internal Task<ApprovalMode> ReadApprovalMode(CancellationToken ct) =>
        ReadReview<ApprovalMode>("approval/mode", ct);

    /// <summary>Sets the posture and returns what the daemon actually persisted.</summary>
    internal Task<ApprovalMode> SetApprovalMode(string mode, CancellationToken ct) =>
        Manage<ApprovalMode>(HttpMethod.Put, "approval/mode", new { mode }, ct);

    private async Task<T> ReadReview<T>(string path, CancellationToken ct) =>
        await http.GetFromJsonAsync<T>(path, ReviewJson, ct).ConfigureAwait(false) ??
        throw new InvalidDataException($"空响应 {path}");

    private async Task Write(string path, HttpContent content, CancellationToken ct)
    {
        // A non-null body (even with zero bytes) prevents HTTP/1.1 from treating
        // an EOF before response headers as grounds to replay a bodyless request.
        using var request = new HttpRequestMessage(HttpMethod.Post, path) { Content = content };
        request.Headers.ExpectContinue = false;
        await Verify(ct).ConfigureAwait(false);
        using var response = await http.SendAsync(request, ct).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
    }

    internal async Task FollowEvents(Action<DaemonEvent> received, CancellationToken ct)
    {
        await Verify(ct).ConfigureAwait(false);
        using var request = new HttpRequestMessage(HttpMethod.Get, "events/stream");
        request.Headers.Accept.ParseAdd("text/event-stream");
        using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        if (response.Content.Headers.ContentType?.MediaType != "text/event-stream")
            throw new InvalidDataException("daemon 未返回事件流");

        await using var stream = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        using var idle = CancellationTokenSource.CreateLinkedTokenSource(ct);
        string? type = null;
        var data = new List<string>();
        int length = 0;
        while (true)
        {
            idle.CancelAfter(TimeSpan.FromSeconds(35)); // The daemon sends keepalives every 15 seconds.
            var line = await reader.ReadLineAsync(idle.Token).ConfigureAwait(false);
            if (line == null) throw new EndOfStreamException("daemon 事件流已关闭");
            length += line.Length + 1;
            if (length > 1024 * 1024) throw new InvalidDataException("daemon 事件过大");
            if (line.Length == 0)
            {
                if (type == "agent2ssh" && data.Count > 0 &&
                    JsonSerializer.Deserialize<DaemonEvent>(string.Join('\n', data), ReviewJson) is { Visible: true } value)
                    received(value);
                type = null;
                data.Clear();
                length = 0;
            }
            else if (line.StartsWith("event:", StringComparison.Ordinal)) type = FieldValue(line, 6);
            else if (line.StartsWith("data:", StringComparison.Ordinal)) data.Add(FieldValue(line, 5));
        }
    }

    private static string FieldValue(string line, int start) => line[(start < line.Length && line[start] == ' ' ? start + 1 : start)..];
}
