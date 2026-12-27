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
        [property: JsonRequired] HostEntry[] Hosts, ExpectedExecRoute[]? Routes, bool? Management, bool? NonFile);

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

        var binding = new RegisteredActivityBinding(new(alias, registry, local, reply.Health, reply.Management), reply.NonFile);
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
        if (remote.RestartedSince(binding.Peer) || remote.Version != binding.Peer.Version)
            throw new DaemonInstanceChangedException();
        await ReadLocalMonitorHealth(ct, binding.Local).ConfigureAwait(false);
    }

    private async Task<RegisteredActivitySnapshot> ReadRegisteredActivity(RegisteredActivityBinding scope,
        RegisteredActivityInventory inventory, CancellationToken ct)
    {
        var binding = scope.Target;
        Task<MonitorRead<T>> Optional<T>(string path, MonitorIssue? issue, Func<T, bool> valid) where T : class =>
            issue is { } reason ? Task.FromResult(new MonitorRead<T>(null, reason)) : CaptureMonitor(async () =>
            {
                var value = await MonitorGet<T>(binding.Prefix + path, binding.Local.InstanceId, ct).ConfigureAwait(false);
                if (!valid(value)) throw new MonitorReadException(MonitorIssue.InvalidResponse);
                return value;
            }, ct);

        var connections = Optional<RegisteredConnectionStatus[]>("connections", scope.ManagementIssue,
            rows => rows.All(row => row is { Host.Length: > 0, State.Length: > 0 }) &&
                rows.Select(row => row.Host).Distinct(StringComparer.Ordinal).Count() == rows.Length);
        var usage = Optional<ActivityUsage>("sessions/usage", scope.UsageIssue,
            report => report.Sessions != null && report.Sessions.All(row =>
                row is { Source: not null, Host: not null, Tags: not null, Kind: not null } && row.Id != Guid.Empty));
        var proxies = Optional<HostProxy[]>("proxies", scope.ManagementIssue,
            rows => rows.All(row => row is { Id.Length: > 0, Protocol.Length: > 0, Host.Length: > 0 }));
        var forwards = Optional<ForwardRule[]>("forwards", scope.OperationsIssue,
            rows => rows.All(row => row is { Host.Length: > 0, TargetHost.Length: > 0 } && row.Id != Guid.Empty));
        var stats = Optional<ForwardStatus[]>("forwards/stats",
            scope.OperationsIssue ?? (scope.PeerSupports("forwards.stats") ? null : MonitorIssue.Unsupported),
            rows => rows.All(row => row != null));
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
        await VerifyActivityBinding(binding, ct).ConfigureAwait(false);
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
