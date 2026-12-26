using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record MonitorRegistryEntry([property: JsonRequired] string Alias);
internal sealed record MonitorRegistry([property: JsonRequired] string Revision,
    [property: JsonRequired] MonitorRegistryEntry[] Entries);
internal sealed record MonitorBinding(DaemonClient Source, MonitorHealth Local, MonitorHealth Remote, string Prefix);
internal sealed record MonitorResult(MonitorBinding? Binding, MonitorRead<MonitorSample> Sample);
internal sealed class MonitorReadException(MonitorIssue issue) : IOException(issue.Message())
{
    internal MonitorIssue Issue { get; } = issue;
}

internal sealed partial class DaemonClient
{
    private sealed record MonitorRegistryReply(bool Ok, MonitorRegistry? Snapshot);
    private sealed record MonitorBindReply([property: JsonRequired] MonitorHealth Health);

    internal static async Task<MonitorRegistry> ReadMonitorRegistry(CancellationToken ct)
    {
        string cli = Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        if (!File.Exists(cli)) throw new MonitorReadException(MonitorIssue.Unsupported);
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(8));
        var body = await Cli(cli, budget.Token, "daemon", "registry", "list").ConfigureAwait(false);
        var reply = JsonSerializer.Deserialize<MonitorRegistryReply>(body, ReviewJson);
        if (reply is not { Ok: true, Snapshot: { } registry })
            throw new MonitorReadException(MonitorIssue.Offline);
        if (registry.Revision is not { Length: 64 } || !registry.Revision.All(Uri.IsHexDigit) ||
            registry.Entries == null || registry.Entries.Any(item => string.IsNullOrWhiteSpace(item?.Alias)) ||
            registry.Entries.Select(item => item.Alias).Distinct(StringComparer.Ordinal).Count() != registry.Entries.Length)
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        return registry;
    }

    internal async Task<MonitorHealth> ReadLocalMonitorHealth(CancellationToken ct, MonitorHealth? expected = null)
    {
        var health = await MonitorGet<MonitorHealth>("health", expected?.InstanceId, ct).ConfigureAwait(false);
        ValidateMonitorHealth(health);
        if (health.Pid != Pid ||
            !StringComparer.OrdinalIgnoreCase.Equals(Normalize(health.ConfigDir), Normalize(config)) ||
            expected != null && health.RestartedSince(expected))
            throw new MonitorReadException(MonitorIssue.Changed);
        return health;
    }

    internal async Task<MonitorRead<MonitorSample>> ReadLocalMonitor(MonitorHealth before, MonitorPeriod period,
        CancellationToken ct) => await CaptureMonitor(
        () => ReadMonitor(before, "", period, ct, () => ReadLocalMonitorHealth(ct, before)), ct).ConfigureAwait(false);

    internal async Task<MonitorResult> ReadRemoteMonitor(MonitorHealth local, string alias, string revision,
        MonitorBinding? binding, MonitorPeriod period, CancellationToken ct)
    {
        var sample = await CaptureMonitor(async () =>
        {
            if (binding != null && (binding.Source != this || local.RestartedSince(binding.Local)))
                throw new MonitorReadException(MonitorIssue.Changed);
            if (!local.SupportsRemoteMetrics || local.InstanceId == null)
                throw new MonitorReadException(MonitorIssue.Unsupported);
            binding ??= await BindMonitor(local, alias, revision, ct).ConfigureAwait(false);
            var bound = binding;
            if (!bound.Remote.SupportsRemoteMetrics)
                throw new MonitorReadException(MonitorIssue.Unsupported);
            async Task<MonitorHealth> Health()
            {
                var value = await MonitorGet<MonitorHealth>(bound.Prefix + "health", local.InstanceId, ct)
                    .ConfigureAwait(false);
                ValidateMonitorHealth(value);
                return value;
            }
            var before = await Health().ConfigureAwait(false);
            if (before.RestartedSince(bound.Remote)) throw new MonitorReadException(MonitorIssue.Changed);
            var result = await ReadMonitor(before, bound.Prefix, period, ct, Health, local.InstanceId)
                .ConfigureAwait(false);
            await ReadLocalMonitorHealth(ct, local).ConfigureAwait(false);
            return result;
        }, ct).ConfigureAwait(false);
        return new(binding, sample);
    }

    private async Task<MonitorBinding> BindMonitor(MonitorHealth local, string alias, string revision,
        CancellationToken ct)
    {
        var health = (await SendMonitor<MonitorBindReply>(HttpMethod.Post, "remote-workflow/bind", local.InstanceId,
            new { alias, registry = revision }, ct).ConfigureAwait(false)).Health;
        ValidateMonitorHealth(health);
        if (health.InstanceId is not { } id || id == Guid.Empty || id == local.InstanceId)
            throw new MonitorReadException(MonitorIssue.Changed);
        return new(this, local, health, $"remote-workflow/{Segment(alias)}/{revision}/{id:D}/");
    }

    private async Task<MonitorSample> ReadMonitor(MonitorHealth before, string prefix, MonitorPeriod period,
        CancellationToken ct, Func<Task<MonitorHealth>> readHealth, Guid? localInstance = null)
    {
        var instance = localInstance ?? before.InstanceId;
        var countersRead = CaptureMonitor(() => MonitorGet<MonitorCounters>(prefix + "metrics", instance, ct), ct);
        var trendRead = CaptureMonitor(async () =>
        {
            var value = await MonitorGet<MonitorTrend>($"{prefix}metrics/trend?period={period.Query()}", instance, ct)
                .ConfigureAwait(false);
            if (value.Period != period.ResponsePeriod() || value.RiskDistribution == null ||
                value.HourlyBreakdown == null || value.HourlyBreakdown.Any(item => item == null) ||
                !double.IsFinite(value.FailureRate) || !double.IsFinite(value.AvgDurationMs))
                throw new MonitorReadException(MonitorIssue.InvalidResponse);
            // Validate the largest rollup once, before the UI or export can request it.
            _ = value.Buckets(MonitorGranularity.Daily);
            return value;
        }, ct);
        await Task.WhenAll(countersRead, trendRead).ConfigureAwait(false);
        var counters = await countersRead.ConfigureAwait(false);
        var trend = await trendRead.ConfigureAwait(false);
        if (counters.Issue == MonitorIssue.Changed || trend.Issue == MonitorIssue.Changed)
            throw new MonitorReadException(MonitorIssue.Changed);
        var after = await readHealth().ConfigureAwait(false);
        if (after.RestartedSince(before)) throw new MonitorReadException(MonitorIssue.Changed);
        return new(after, DateTimeOffset.UtcNow, period, counters, trend);
    }

    private static void ValidateMonitorHealth(MonitorHealth health)
    {
        if (health == null || health.Pid <= 0 || string.IsNullOrWhiteSpace(health.ConfigDir) ||
            string.IsNullOrWhiteSpace(health.Version))
            throw new MonitorReadException(MonitorIssue.InvalidResponse);
        if (!health.Ok) throw new MonitorReadException(MonitorIssue.Offline);
        if (!DaemonVersionPolicy.IsCompatibleVersion(health.Version))
            throw new MonitorReadException(MonitorIssue.Unsupported);
    }

    internal static async Task<MonitorRead<T>> CaptureMonitor<T>(Func<Task<T>> operation, CancellationToken ct) where T : class
    {
        try { return new(await operation().ConfigureAwait(false), null); }
        catch (Exception error) when (!ct.IsCancellationRequested) { return new(null, MonitorFailure(error)); }
    }

    internal static MonitorIssue MonitorFailure(Exception error) => error switch
    {
        MonitorReadException selected => selected.Issue,
        DaemonInstanceChangedException => MonitorIssue.Changed,
        JsonException or OverflowException or InvalidDataException => MonitorIssue.InvalidResponse,
        HttpRequestException { StatusCode: HttpStatusCode.Conflict } => MonitorIssue.Changed,
        HttpRequestException { StatusCode: HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed or
            HttpStatusCode.NotImplemented or HttpStatusCode.PreconditionFailed } => MonitorIssue.Unsupported,
        HttpRequestException { StatusCode: HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden } => MonitorIssue.Refused,
        _ => MonitorIssue.Offline
    };

    private Task<T> MonitorGet<T>(string path, Guid? localInstance, CancellationToken ct) where T : class =>
        SendMonitor<T>(HttpMethod.Get, path, localInstance, null, ct);

    private async Task<T> SendMonitor<T>(HttpMethod method, string path, Guid? localInstance, object? body,
        CancellationToken ct) where T : class
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(method == HttpMethod.Get ? 8 : 21));
        using var request = new HttpRequestMessage(method, path);
        if (body != null) request.Content = JsonContent.Create(body, options: ReviewJson);
        if (localInstance is { } instance) request.Headers.Add("x-agent2ssh-workflow-instance", instance.ToString("D"));
        using var response = await managementHttp.SendAsync(request, budget.Token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        return await response.Content.ReadFromJsonAsync<T>(ReviewJson, budget.Token).ConfigureAwait(false)
            ?? throw new MonitorReadException(MonitorIssue.InvalidResponse);
    }
}
