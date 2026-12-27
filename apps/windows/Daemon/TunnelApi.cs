using System;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record TunnelBatchSnapshot(Guid Instance, HostEntry[] Hosts, HostProxy[] Proxies,
    ForwardRule[] Rules, ForwardStatus[] Statuses);

internal sealed record TunnelPageSnapshot(Guid? Instance, ForwardRule[] Rules, ForwardStatus[]? Statuses = null,
    HostEntry[]? Hosts = null, HostProxy[]? Proxies = null);

/// <summary>
/// One port-forward rule as the daemon stores it. <see cref="BindPort"/> is the port the rule
/// was created with, not the port it listens on: a rule created with 0 keeps the 0 after the OS
/// or the server assigned a real one. Read the live port through /forwards/stats.
/// </summary>
internal sealed record ForwardRule(Guid Id, string Host, string Direction, int BindPort,
    string TargetHost, int TargetPort, string? Name, string? GroupId, string? Via)
{
    internal bool Remote => Direction == "remote";

    /// <summary>The direction as an SSH flag, which is how a rule is usually described.</summary>
    internal string Arrow => Remote ? $"远端 -R {BindPort} → {TargetHost}:{TargetPort}"
        : $"本机 -L {BindPort} → {TargetHost}:{TargetPort}";

    [JsonIgnore]
    public string Detail => $"{Host} · {Arrow}{(Via == null ? "" : $" · 跳板 {Via}")}";

    [JsonIgnore]
    public string Label => string.IsNullOrWhiteSpace(Name) ? $"{Host} · {BindPort}" : Name!;
}

/// <summary>
/// The create body retains its legacy shape for older daemons. The current daemon uses the
/// host, direction, bind port and target fields, and assigns its own rule ID.
/// </summary>
internal sealed record ForwardRequest(Guid Id, string Host, string Direction, int BindPort,
    string TargetHost, int TargetPort,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Name = null);

/// <summary>
/// `/forwards` covers creation and lifecycle. Live state is provided separately by
/// `/forwards/stats`; a rule's presence alone does not establish its state.
/// </summary>
internal sealed partial class DaemonClient
{
    internal Task<ForwardRule[]> Forwards(CancellationToken ct) => ReadReview<ForwardRule[]>("forwards", ct);

    /// <summary>Creates one rule. The daemon reads the jump override from the query.</summary>
    internal async Task<ForwardRule> AddForward(ForwardRequest request, string? via, CancellationToken ct,
        Guid? expectedInstance = null)
    {
        string path = via == null ? "forwards" : "forwards?via=" + Uri.EscapeDataString(via);
        if (expectedInstance == null)
            return await Manage<ForwardRule>(HttpMethod.Post, path, request, ct).ConfigureAwait(false);

        // Approval has its own TTL (five minutes by default). Keep waiting for
        // the row receipt even if the operator stops the remainder of the batch.
        using var transport = NewHttp(Endpoint, 3600);
        transport.DefaultRequestHeaders.Authorization = managementHttp.DefaultRequestHeaders.Authorization;
        return await Manage<ForwardRule>(HttpMethod.Post, path, request, ct, transport: transport,
            workflowInstance: expectedInstance).ConfigureAwait(false);
    }

    internal async Task<TunnelBatchSnapshot> ReadTunnelBatch(Guid? expectedInstance, CancellationToken ct)
    {
        async Task<Guid> Instance()
        {
            var health = await VerifyHealth(ct).ConfigureAwait(false);
            if (!Supports("remote.workflow") || !Supports("forwards.stats") ||
                !health.TryGetProperty("instance_id", out var field) || field.ValueKind != JsonValueKind.String ||
                !field.TryGetGuid(out var instance) || instance == Guid.Empty)
                throw new InvalidDataException("批量新建需要支持实例绑定和隧道状态查询的 daemon，请更新 daemon。");
            if (expectedInstance is { } expected && instance != expected) throw new DaemonInstanceChangedException();
            return instance;
        }
        var instance = await Instance().ConfigureAwait(false);
        try
        {
            var hosts = MonitorGet<HostEntry[]>("hosts", instance, ct);
            var proxies = MonitorGet<HostProxy[]>("proxies", instance, ct);
            var rules = MonitorGet<ForwardRule[]>("forwards", instance, ct);
            var statuses = MonitorGet<ForwardStatus[]>("forwards/stats", instance, ct);
            await Task.WhenAll(hosts, proxies, rules, statuses).ConfigureAwait(false);
            if (await Instance().ConfigureAwait(false) != instance) throw new DaemonInstanceChangedException();
            return new(instance, hosts.Result, proxies.Result, rules.Result, statuses.Result);
        }
        catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict)
        {
            throw new DaemonInstanceChangedException();
        }
    }
    private async Task<Guid?> TunnelInstance(CancellationToken ct)
    {
        var health = await VerifyHealth(ct).ConfigureAwait(false);
        return Supports("remote.workflow") && health.TryGetProperty("instance_id", out var field) &&
            field.ValueKind == JsonValueKind.String && field.TryGetGuid(out var id) && id != Guid.Empty ? id : null;
    }

    /// <summary>Brackets read-back with the local service identity, including when an optional read fails.</summary>
    internal async Task<TunnelPageSnapshot> ReadTunnelPage(CancellationToken ct, Guid? expected = null,
        bool includeContext = true)
    {
        var instance = await TunnelInstance(ct).ConfigureAwait(false);
        if (expected is { } binding && instance != binding) throw new DaemonInstanceChangedException();

        async Task<T?> Optional<T>(string path) where T : class
        {
            try { return await MonitorGet<T>(path, instance, ct).ConfigureAwait(false); }
            catch (Exception error) when (!ct.IsCancellationRequested &&
                error is not HttpRequestException { StatusCode: HttpStatusCode.Conflict }) { return null; }
        }

        try
        {
            var rules = MonitorGet<ForwardRule[]>("forwards", instance, ct);
            var statuses = includeContext && Supports("forwards.stats") ? Optional<ForwardStatus[]>("forwards/stats")
                : Task.FromResult<ForwardStatus[]?>(null);
            var hosts = includeContext && instance != null ? Optional<HostEntry[]>("hosts")
                : Task.FromResult<HostEntry[]?>(null);
            var proxies = includeContext && instance != null ? Optional<HostProxy[]>("proxies")
                : Task.FromResult<HostProxy[]?>(null);
            await Task.WhenAll(rules, statuses, hosts, proxies).ConfigureAwait(false);
            if (await TunnelInstance(ct).ConfigureAwait(false) != instance) throw new DaemonInstanceChangedException();
            return new(instance, rules.Result, statuses.Result, hosts.Result, proxies.Result);
        }
        catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict)
        {
            throw new DaemonInstanceChangedException();
        }
    }

    internal Task<ForwardStatus[]> ReadTunnelBatchStatuses(Guid instance, CancellationToken ct) =>
        MonitorGet<ForwardStatus[]>("forwards/stats", instance, ct);

    internal Task<JsonElement> StartForward(Guid id, CancellationToken ct, Guid? expectedInstance = null) =>
        Manage<JsonElement>(HttpMethod.Post, $"forwards/{id:D}/start", null, ct, workflowInstance: expectedInstance);

    internal Task<JsonElement> StopForward(Guid id, CancellationToken ct, Guid? expectedInstance = null) =>
        Manage<JsonElement>(HttpMethod.Post, $"forwards/{id:D}/stop", null, ct, workflowInstance: expectedInstance);

    internal Task<JsonElement> RemoveForward(Guid id, CancellationToken ct, Guid? expectedInstance = null) =>
        Manage<JsonElement>(HttpMethod.Delete, $"forwards/{id:D}", null, ct, workflowInstance: expectedInstance);
}
