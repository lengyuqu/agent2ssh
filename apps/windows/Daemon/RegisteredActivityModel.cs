using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Agent2SSHNative;

internal sealed record RegisteredActivityInventory(
    [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management, bool? NonFile)
{
    internal HostEntry[] SshHosts => Hosts.Where(host => host.Name != "local" &&
        !(host.Name.StartsWith("local:", StringComparison.Ordinal) && host.Name.Length > "local:".Length)).ToArray();
}

internal sealed record RegisteredActivityBinding(RegisteredConnectionBinding Target, bool? NonFile)
{
    internal const string NonFileCapability = "remote.workflow.non_file";
    internal const string EventCapability = "remote.workflow.events";
    internal const string UsageCapability = "remote.workflow.session_usage";

    internal MonitorIssue? ManagementIssue =>
        Access(Target.Management, SupportsBoth(RegisteredConnectionBinding.ManagementCapability));

    internal MonitorIssue? OperationsIssue => Access(NonFile, SupportsBoth(NonFileCapability));

    internal MonitorIssue? EventIssue => Access(NonFile, LocalSupports(EventCapability) && SupportsBoth(NonFileCapability));

    internal MonitorIssue? UsageIssue => Access(NonFile,
        LocalSupports(UsageCapability) && PeerSupports("sessions.usage") && SupportsBoth(NonFileCapability));

    internal bool PeerSupports(string capability) => Target.Peer.Capabilities?.Contains(capability) == true;

    private bool LocalSupports(string capability) => Target.Local.Capabilities?.Contains(capability) == true;
    private bool SupportsBoth(string capability) => LocalSupports(capability) && PeerSupports(capability);

    private static MonitorIssue? Access(bool? allowed, bool capability) => !capability || allowed == null
        ? MonitorIssue.Unsupported : allowed == false ? MonitorIssue.Refused : null;
}

internal sealed record RegisteredActivitySnapshot(RegisteredActivityBinding Binding,
    RegisteredConnectionSnapshot Connections, MonitorRead<RegisteredConnectionStatus[]> ConnectionRead,
    MonitorRead<SessionOccupancyReport> Usage, HostProxy[] Proxies, ForwardRule[] Rules, Retained[]? Retained, ForwardStatus[]? Stats,
    string[] TopologyNotices, DateTimeOffset ReadAt)
{
    internal MonitorRead<HostProxy[]> ProxyRead { get; init; } = new(null, MonitorIssue.Unsupported);
    internal MonitorRead<ForwardRule[]> ForwardRead { get; init; } = new(null, MonitorIssue.Unsupported);
    internal MonitorRead<ForwardStatus[]> ForwardStatsRead { get; init; } = new(null, MonitorIssue.Unsupported);
    internal RegisteredOverviewReview? Overview { get; init; }

    internal bool TryResolveHost(string alias, RegisteredActivityInventory inventory, out HostEntry? host)
    {
        var previous = Connections.Find(alias);
        var current = RegisteredConnectionSnapshot.Create(Binding.Target, inventory.SshHosts, inventory.Routes, null).Find(alias);
        host = null;
        if (previous is not { Route: { } before } || current is not { Route: { } after } ||
            previous.Host.ChangesConnection(current.Host) || !RegisteredConnectionOperation.SameRoute(before, after))
            return false;
        host = current.Host;
        return true;
    }

    internal static RegisteredActivitySnapshot Create(RegisteredActivityBinding binding, RegisteredActivityInventory inventory,
        MonitorRead<RegisteredConnectionStatus[]> connections, MonitorRead<SessionOccupancyReport> usage,
        MonitorRead<HostProxy[]> proxies, MonitorRead<ForwardRule[]> forwards, MonitorRead<ForwardStatus[]> stats)
    {
        var hosts = inventory.SshHosts;
        var rows = RegisteredConnectionSnapshot.Create(binding.Target, hosts, inventory.Routes, connections.Value,
            connections.Issue?.Message(), connections.Issue.HasValue);
        var names = hosts.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        // For restricted registrations only use records supplied as part of a visible,
        // broker-validated host route. A hidden jump profile is never added as a node.
        var routeProxies = rows.Rows.SelectMany(row => row.Route?.Proxies ?? [])
            .GroupBy(proxy => proxy.Id, StringComparer.Ordinal)
            .Where(group => group.Distinct().Count() == 1).Select(group => group.First()).ToArray();
        var rules = (forwards.Value ?? []).Where(rule => names.Contains(rule.Host)).ToArray();
        Retained[]? retained = connections.Value?.Where(status => names.Contains(status.Host))
            .Select(status => new Retained(status.Host, status.Connected, status.Healthy)
            {
                Reconnecting = status.Reconnecting,
                State = status.State,
                ActiveChannels = status.ActiveChannels,
                AutoReuse = status.AutoReuse
            }).ToArray();
        string? Notice(string label, MonitorIssue? issue) => issue is { } reason ? $"{label} · {reason.Message()}" : null;
        return new(binding, rows, connections, usage, proxies.Value ?? routeProxies, rules, retained, stats.Value, new[] {
            Notice("连接状态", connections.Issue), Notice("代理目录", proxies.Issue),
            Notice("隧道规则", forwards.Issue), forwards.Value != null ? Notice("隧道状态", stats.Issue) : null
        }.OfType<string>().ToArray(), DateTimeOffset.Now)
        {
            ProxyRead = proxies,
            ForwardRead = forwards,
            ForwardStatsRead = stats
        };
    }
}

internal sealed record RegisteredActivityEvent(Guid? Id, string Type, DateTimeOffset? Timestamp, string Text)
{
    internal Guid? ApprovalId { get; init; }
    internal string? Host { get; init; }
    internal bool NeedsNotification { get; init; }

    internal static RegisteredActivityEvent? Parse(string data)
    {
        using var document = JsonDocument.Parse(data);
        var root = document.RootElement;
        if (root.ValueKind != JsonValueKind.Object) throw new JsonException("事件不是对象");
        if (root.TryGetProperty("event_type", out var type) && type.ValueKind == JsonValueKind.String && type.GetString() == "event_bus_lagged")
        {
            if (!root.TryGetProperty("skipped", out var count) || !count.TryGetUInt64(out var skipped))
                throw new JsonException("事件流缺少跳过数量");
            return new(null, "event_bus_lagged", null, $"事件流有缺口 · 已跳过 {skipped} 条事件");
        }
        var value = root.Deserialize<DaemonEvent>(DaemonClient.ReviewJson);
        if (value is not { EventType.Length: > 0 } || value.Id == Guid.Empty || value.Timestamp == default)
            throw new JsonException("事件缺少身份、类型或时间");
        if (!value.Visible) return null;
        var details = new[] { value.Detail("host"), value.Detail("action"), value.Detail("decision"),
            value.Detail("status"), value.Detail("mode"), value.Detail("source"), value.Detail("reason"), value.Detail("message") }
            .Where(field => !string.IsNullOrWhiteSpace(field)).Select(field => field!.Length > 240 ? field[..240] + "…" : field);
        return new(value.Id, value.EventType, value.Timestamp, string.Join(" · ", details.Distinct()))
        {
            ApprovalId = value.ApprovalId,
            Host = value.Detail("host"),
            NeedsNotification = value.EventType switch
            {
                "approval_requested" or "anomaly_detected" or "gate_changed" or "exec_failed" or "session_failed" => true,
                "approval_responded" => value.Detail("status") == "rejected",
                _ => value.Data.ValueKind == JsonValueKind.Object && value.Data.TryGetProperty("exit_code", out var code) &&
                    code.ValueKind == JsonValueKind.Number && code.TryGetInt32(out int exitCode) && exitCode != 0
            }
        };
    }

    public override string ToString() => string.Join(" · ", new[] { Timestamp?.ToLocalTime().ToString("HH:mm:ss"),
        Type, Text }.Where(value => !string.IsNullOrEmpty(value)));

    internal bool Matches(string filter) => filter.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)
        .All(word => ToString().Contains(word, StringComparison.OrdinalIgnoreCase));
}

internal enum RegisteredActivityStreamState { Connecting, Online, Interrupted, Unavailable }

internal sealed class RegisteredActivityEvents
{
    internal const int Limit = 300;
    private readonly Queue<RegisteredActivityEvent> events = new();
    private readonly HashSet<Guid> ids = [];
    private RegisteredActivityStreamState state = RegisteredActivityStreamState.Connecting;
    private MonitorIssue? issue;
    private int revision;

    internal void SetState(RegisteredActivityStreamState value, MonitorIssue? reason = null)
    {
        lock (events)
        {
            if (state == value && issue == reason) return;
            if (state == RegisteredActivityStreamState.Online && value == RegisteredActivityStreamState.Interrupted)
                Enqueue(new(null, "stream_interrupted", DateTimeOffset.Now, "事件流中断期间可能遗漏事件"));
            state = value;
            issue = reason;
            revision++;
        }
    }

    internal bool Add(RegisteredActivityEvent value)
    {
        lock (events)
        {
            if (value.Id is { } id && !ids.Add(id)) return false;
            Enqueue(value);
            revision++;
            return true;
        }
    }

    internal RegisteredActivityEvent? Find(Guid id)
    {
        lock (events) return events.FirstOrDefault(value => value.Id == id);
    }

    private void Enqueue(RegisteredActivityEvent value)
    {
        if (events.Count == Limit && events.Dequeue().Id is { } evicted) ids.Remove(evicted);
        events.Enqueue(value);
    }

    internal (int Revision, RegisteredActivityStreamState State, MonitorIssue? Issue, RegisteredActivityEvent[]? Events)
        Read(int previous)
    {
        lock (events)
        {
            return (revision, state, issue, revision == previous ? null : events.Reverse().ToArray());
        }
    }
}
