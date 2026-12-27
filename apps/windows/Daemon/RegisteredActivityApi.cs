using System;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    private sealed record ActivityBindReply([property: JsonRequired] MonitorHealth Health,
        [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management, bool? NonFile,
        bool? Terminal, bool? TerminalBoundRoute);

    internal async Task<RegisteredActivitySnapshot> OpenRegisteredActivity(string alias, MonitorRegistry registry,
        CancellationToken ct)
    {
        if (!Endpoint.IsLoopback) throw new MonitorReadException(MonitorIssue.Refused);
        if (!registry.Entries.Any(entry => entry.Alias == alias)) throw new DaemonInstanceChangedException();
        var local = await ReadLocalMonitorHealth(ct).ConfigureAwait(false);
        if (local.InstanceId is not { } instance || instance == Guid.Empty ||
            local.Capabilities?.Contains(RegisteredConnectionBinding.Workflow) != true)
            throw new MonitorReadException(MonitorIssue.Unsupported);

        var reply = await SendMonitor<ActivityBindReply>(HttpMethod.Post, "remote-workflow/bind", instance,
            new { alias, registry = registry.Revision }, ct).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (reply.Health.InstanceId is not { } peer || peer == Guid.Empty || peer == instance)
            throw new DaemonInstanceChangedException();

        var target = new RegisteredConnectionBinding(alias, registry, local, reply.Health, reply.Management)
        {
            Terminal = reply.Terminal,
            TerminalBoundRoute = reply.TerminalBoundRoute
        };
        var binding = new RegisteredActivityBinding(target, reply.NonFile);
        var inventory = ValidateActivityInventory(new(reply.Hosts, reply.Routes, reply.Management, reply.NonFile));
        return await ReadRegisteredActivity(binding, inventory, ct).ConfigureAwait(false);
    }

    internal async Task<RegisteredActivitySnapshot> RefreshRegisteredActivity(RegisteredActivityBinding binding, CancellationToken ct)
    {
        var inventory = await ReadActivityInventory(binding, ct).ConfigureAwait(false);
        return await ReadRegisteredActivity(binding, inventory, ct).ConfigureAwait(false);
    }

    internal async Task<HostEntry?> ConfirmRegisteredActivityHost(RegisteredActivitySnapshot snapshot, string alias,
        CancellationToken ct)
    {
        var inventory = await ReadActivityInventory(snapshot.Binding, ct).ConfigureAwait(false);
        await VerifyActivityBinding(snapshot.Binding.Target, ct).ConfigureAwait(false);
        return snapshot.TryResolveHost(alias, inventory, out var host) ? host : null;
    }

    private async Task<RegisteredActivityInventory> ReadActivityInventory(RegisteredActivityBinding scope, CancellationToken ct)
    {
        var binding = scope.Target;
        var inventory = ValidateActivityInventory(await MonitorGet<RegisteredActivityInventory>(binding.Prefix + "access",
            binding.Local.InstanceId, ct).ConfigureAwait(false));
        // /bind omits permission when a peer does not support it, and /access reports
        // its raw permission. Compare only where both sides support the operation.
        if (scope.OperationsIssue != MonitorIssue.Unsupported && inventory.NonFile != scope.NonFile)
            throw new MonitorReadException(MonitorIssue.Refused);
        if (scope.ManagementIssue != MonitorIssue.Unsupported && inventory.Management != binding.Management)
            throw new DaemonInstanceChangedException();
        return inventory;
    }

    private static RegisteredActivityInventory ValidateActivityInventory(RegisteredActivityInventory inventory)
    {
        if (inventory.Hosts == null || inventory.Hosts.Any(host => host is not { Name.Length: > 0, Host.Length: > 0 }) ||
            inventory.Hosts.Select(host => host.Name).Distinct(StringComparer.Ordinal).Count() != inventory.Hosts.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return inventory;
    }

    private async Task VerifyActivityBinding(RegisteredConnectionBinding binding, CancellationToken ct)
    {
        var remote = await MonitorGet<MonitorHealth>(binding.Prefix + "health", binding.Local.InstanceId, ct)
            .ConfigureAwait(false);
        ValidateMonitorHealth(remote);
        if (!RegisteredOverviewNavigation.SameRelease(remote, binding.Peer))
            throw new DaemonInstanceChangedException();
        var local = await ReadLocalMonitorHealth(ct, binding.Local).ConfigureAwait(false);
        if (!RegisteredOverviewNavigation.SameRelease(local, binding.Local))
            throw new DaemonInstanceChangedException();
    }

    private Task<MonitorRead<T>> OptionalActivityRead<T>(RegisteredActivityBinding scope, string path,
        MonitorIssue? issue, Func<T, bool> valid, CancellationToken ct) where T : class =>
        issue is { } reason ? Task.FromResult(new MonitorRead<T>(null, reason)) : CaptureMonitor(async () =>
        {
            var binding = scope.Target;
            var value = await MonitorGet<T>(binding.Prefix + path, binding.Local.InstanceId, ct).ConfigureAwait(false);
            if (!valid(value)) throw new MonitorReadException(MonitorIssue.InvalidResponse);
            return value;
        }, ct);

    internal async Task<RegisteredOverviewReview> ReadRegisteredOverview(RegisteredActivityBinding scope,
        RegisteredOverviewReview? previous, bool forceAudit, CancellationToken ct)
    {
        var now = DateTimeOffset.UtcNow;
        var window = OverviewAuditWindow.EndingAt(now);
        bool readAudit = forceAudit || previous == null || now - previous.AuditReadAt >= TimeSpan.FromMinutes(1);
        var approvals = OptionalActivityRead<Approval[]>(scope, "approvals", scope.OperationsIssue,
            rows => rows.All(row => row is { Status.Length: > 0, TtlSecs: >= 0 } && row.Id != Guid.Empty &&
                row.RequestedAt != default && row.TtlSecs <= (DateTimeOffset.MaxValue - row.RequestedAt).TotalSeconds) &&
                rows.Select(row => row.Id).Distinct().Count() == rows.Length, ct);
        var gate = OptionalActivityRead<GateStatus>(scope, "gate", scope.OperationsIssue,
            value => value.Mode is "active" or "paused", ct);
        var audit = readAudit ? ReadAudit() : Task.FromResult(previous!.Audit);
        await Task.WhenAll(approvals, gate, audit).ConfigureAwait(false);
        if (new[] { approvals.Result.Issue, gate.Result.Issue, audit.Result.Issue }.Contains(MonitorIssue.Changed))
            throw new DaemonInstanceChangedException();
        await VerifyActivityBinding(scope.Target, ct).ConfigureAwait(false);
        return new(approvals.Result, gate.Result, audit.Result, readAudit ? now : previous!.AuditReadAt);

        async Task<MonitorRead<OverviewAuditSample>> ReadAudit()
        {
            var read = await OptionalActivityRead<AuditEntry[]>(scope, window.Query.Path(), scope.OperationsIssue,
                rows => rows.Length <= OverviewAuditWindow.Limit &&
                    rows.All(row => row is { Host: not null, Command: not null } && row.Ts != default), ct)
                .ConfigureAwait(false);
            return new(read.Value is { } entries ? OverviewAuditSample.From(entries, window) : null, read.Issue);
        }
    }

    internal async Task<bool> ConfirmRegisteredOverviewNavigation(RegisteredOverviewNavigation target, CancellationToken ct)
    {
        var scope = target.Snapshot.Binding;
        var binding = scope.Target;
        var inventory = await ReadActivityInventory(scope, ct).ConfigureAwait(false);
        bool matches = true;
        if (target.Node is { Kind: TopologyKind.Host } host)
        {
            matches = target.Snapshot.TryResolveHost(host.Key, inventory, out _);
            if (matches && target.Action == "terminal")
            {
                var latest = await ReadRegisteredConnections(binding.Alias, ct, binding.Registry.Revision,
                    binding.Local.InstanceId, binding.Peer.InstanceId, includeStatus: false).ConfigureAwait(false);
                matches = RegisteredTerminalTarget.Refusal(latest.Binding) == null &&
                    RegisteredOverviewNavigation.SameHost(target.Snapshot.Connections.Find(host.Key), latest.Find(host.Key));
            }
        }
        else if (target.Action == "proxy")
        {
            var proxies = await MonitorGet<HostProxy[]>(binding.Prefix + "proxies", binding.Local.InstanceId, ct).ConfigureAwait(false);
            matches = ValidActivityProxies(proxies) && target.Related?.MatchesProxy(proxies) == true;
        }
        else if (target.Action == "tunnels")
        {
            var rules = await MonitorGet<ForwardRule[]>(binding.Prefix + "forwards", binding.Local.InstanceId, ct).ConfigureAwait(false);
            matches = ValidActivityRules(rules) && target.MatchesTunnels(rules);
        }
        await VerifyActivityBinding(binding, ct).ConfigureAwait(false);
        return matches;
    }

    private static bool ValidActivityProxies(HostProxy[] rows) =>
        rows.All(row => row is { Id.Length: > 0, Protocol.Length: > 0, Host.Length: > 0 });

    private static bool ValidActivityRules(ForwardRule[] rows) =>
        rows.All(row => row is { Host.Length: > 0, TargetHost.Length: > 0 } && row.Id != Guid.Empty);

    private async Task<RegisteredActivitySnapshot> ReadRegisteredActivity(RegisteredActivityBinding scope,
        RegisteredActivityInventory inventory, CancellationToken ct)
    {
        Task<MonitorRead<T>> Optional<T>(string path, MonitorIssue? issue, Func<T, bool> valid) where T : class =>
            OptionalActivityRead(scope, path, issue, valid, ct);

        var connections = Optional<RegisteredConnectionStatus[]>("connections", scope.ManagementIssue,
            rows => rows.All(row => row is { Host.Length: > 0, State.Length: > 0 }) &&
                rows.Select(row => row.Host).Distinct(StringComparer.Ordinal).Count() == rows.Length);
        var usage = Optional<ActivityUsage>("sessions/usage", scope.UsageIssue,
            report => report.Sessions != null && report.Sessions.All(row =>
                row is { Source: not null, Host: not null, Tags: not null, Kind: not null } && row.Id != Guid.Empty));
        var proxies = Optional<HostProxy[]>("proxies", scope.ManagementIssue, ValidActivityProxies);
        var forwards = Optional<ForwardRule[]>("forwards", scope.OperationsIssue, ValidActivityRules);
        var stats = Optional<ForwardStatus[]>("forwards/stats",
            scope.OperationsIssue ?? (scope.PeerSupports("forwards.stats") ? null : MonitorIssue.Unsupported),
            rows => rows.All(row => row is { State.Length: > 0, Host.Length: > 0 } && row.Id != Guid.Empty));
        await Task.WhenAll(connections, usage, proxies, forwards, stats).ConfigureAwait(false);
        var report = await usage.ConfigureAwait(false);
        var usageRead = new MonitorRead<SessionOccupancyReport>(report.Value is { } value
            ? new SessionOccupancyReport { Sessions = value.Sessions, Limits = value.Limits ?? new() } : null, report.Issue);
        var connectionRead = await connections.ConfigureAwait(false);
        var proxyRead = await proxies.ConfigureAwait(false);
        var forwardRead = await forwards.ConfigureAwait(false);
        var statsRead = await stats.ConfigureAwait(false);
        if (new[] { connectionRead.Issue, usageRead.Issue, proxyRead.Issue, forwardRead.Issue, statsRead.Issue }
            .Contains(MonitorIssue.Changed)) throw new DaemonInstanceChangedException();
        await VerifyActivityBinding(scope.Target, ct).ConfigureAwait(false);
        return RegisteredActivitySnapshot.Create(scope, inventory, connectionRead, usageRead, proxyRead, forwardRead, statsRead);
    }

    private sealed record ActivityUsage([property: JsonRequired] SessionUsageRow[] Sessions, SessionLimits? Limits);

    internal async Task FollowRegisteredActivity(RegisteredActivityBinding scope, Action<RegisteredActivityEvent> received,
        CancellationToken ct)
    {
        if (scope.EventIssue is { } issue) throw new MonitorReadException(issue);
        var binding = scope.Target;
        using var request = new HttpRequestMessage(HttpMethod.Get, binding.Prefix + "events/stream");
        request.Headers.Accept.ParseAdd("text/event-stream");
        request.Headers.Add("x-agent2ssh-workflow-instance", binding.Local.InstanceId!.Value.ToString("D"));
        using var opening = CancellationTokenSource.CreateLinkedTokenSource(ct);
        opening.CancelAfter(TimeSpan.FromSeconds(20));
        using var response = await managementHttp.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, opening.Token)
            .ConfigureAwait(false);
        opening.CancelAfter(Timeout.InfiniteTimeSpan);
        response.EnsureSuccessStatusCode();
        if (response.Content.Headers.ContentType?.MediaType != "text/event-stream")
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        await using var body = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        using var reader = new StreamReader(body, Encoding.UTF8);
        using var idle = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var buffer = new char[4096];
        var parser = new RegisteredActivityEventParser();
        while (true)
        {
            idle.CancelAfter(TimeSpan.FromSeconds(35)); // Peer SSE keep-alives are sent every 15 seconds.
            var count = await reader.ReadAsync(buffer.AsMemory(), idle.Token).ConfigureAwait(false);
            if (count == 0) throw new EndOfStreamException("登记服务事件流已关闭");
            for (int i = 0; i < count; i++)
            {
                ct.ThrowIfCancellationRequested();
                if (parser.Append(buffer[i]) is { } value) received(value);
            }
        }
    }
}

internal sealed class RegisteredActivityEventParser
{
    private const int MaxFrameChars = 1024 * 1024;
    private readonly StringBuilder line = new();
    private readonly StringBuilder data = new();
    private string? type;
    private int length;
    private bool afterReturn;

    internal RegisteredActivityEvent? Append(char value)
    {
        // SSE uses CR, LF, or CRLF. Treat CRLF as one boundary even between reads.
        var skip = afterReturn && value == '\n';
        afterReturn = value == '\r';
        if (skip) return null;
        if (++length > MaxFrameChars) throw new InvalidDataException("登记服务事件过大");
        if (value is not ('\n' or '\r'))
        {
            line.Append(value);
            return null;
        }
        if (line.Length == 0)
        {
            var next = type == "agent2ssh" && data.Length > 0 ? RegisteredActivityEvent.Parse(data.ToString()) : null;
            type = null;
            data.Clear();
            length = 0;
            return next;
        }
        var text = line.ToString();
        line.Clear();
        if (text.StartsWith("event:", StringComparison.Ordinal)) type = text[FieldStart(text, 6)..];
        else if (text.StartsWith("data:", StringComparison.Ordinal))
        {
            if (data.Length > 0) data.Append('\n');
            data.Append(text.AsSpan(FieldStart(text, 5)));
        }
        return null;
    }

    private static int FieldStart(string text, int start) => start < text.Length && text[start] == ' ' ? start + 1 : start;
}
