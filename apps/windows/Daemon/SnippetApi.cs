using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

/// <summary>
/// One named command. The daemon keys snippets by name and replaces the whole entry on
/// write, so a save that omits the description clears it instead of keeping the old one.
/// </summary>
internal sealed record SnippetParameter(string Name, string? Description = null, string? Default = null, bool Required = false);

internal sealed record Snippet(string Name, string Command, string? Description)
{
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Favorite { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public SnippetParameter[]? Params { get; init; }

    internal bool FavoriteOn => Favorite == true;
    internal int ParameterCount => Params?.Length ?? 0;
    // A snippet's command often carries a credential, so the daemon keeps it out of
    // error messages; the list shows the name and description only.
    internal string Detail => (FavoriteOn ? "★ " : "") +
        (string.IsNullOrWhiteSpace(Description) ? Command : Description!) +
        (ParameterCount > 0 ? $" · {ParameterCount} 个参数" : "");

    internal string SingleLine => Command.ReplaceLineEndings(" ⏎ ");

    public override string ToString() => Name;
}

internal sealed partial class DaemonClient
{
    internal Task<Snippet[]> Snippets(CancellationToken ct) => ReadReview<Snippet[]>("snippets", ct);

    /// <summary>Writes one snippet and returns the whole list the daemon reports afterwards.</summary>
    internal Task<Snippet[]> SaveSnippet(Snippet snippet, CancellationToken ct) =>
        Manage<Snippet[]>(HttpMethod.Post, "snippets", snippet, ct);

    /// <summary>Removes one snippet; the daemon answers with whether a name was removed.</summary>
    internal Task<bool> DeleteSnippet(string name, CancellationToken ct) =>
        Manage<bool>(HttpMethod.Delete, $"snippets/{Uri.EscapeDataString(name)}", null, ct);

    internal async Task<SnippetServiceBinding> BindSnippetService(string? alias, string? registry, CancellationToken ct)
    {
        var local = await ReadLocalMonitorHealth(ct).ConfigureAwait(false);
        if (alias == null)
        {
            if (!SupportsSnippetRun(local)) throw new InvalidOperationException("本机 daemon 不支持参数执行。");
            return new(local);
        }
        if (local.InstanceId is not { } instance || instance == Guid.Empty || registry == null ||
            local.Capabilities?.Contains("remote.workflow") != true)
            throw new InvalidOperationException("本机 daemon 不支持登记服务绑定。");
        var reply = await Manage<SnippetRemoteBinding>(HttpMethod.Post, "remote-workflow/bind",
            new { alias, registry }, ct, readOnly: true, workflowInstance: instance).ConfigureAwait(false);
        ValidateMonitorHealth(reply.Health);
        if (!reply.NonFile || !SupportsSnippetRun(reply.Health) || !SupportsBoundSnippetRoutes(reply.Health))
            throw new InvalidOperationException("该登记服务未授权片段执行，或不支持绑定目标路由。");
        if (reply.Health.InstanceId is not { } remoteInstance || remoteInstance == Guid.Empty || remoteInstance == instance)
            throw new DaemonInstanceChangedException();
        return new(local, alias, registry, reply.Health, reply.Management);
    }

    internal async Task<SnippetInventory> ReadSnippetInventory(SnippetServiceBinding service, CancellationToken ct)
    {
        var local = await ReadLocalMonitorHealth(ct, service.Local).ConfigureAwait(false);
        if (service.Remote is { } remote)
        {
            var registration = await ReadMonitorRegistry(ct).ConfigureAwait(false);
            if (registration.Revision != service.Registry || !registration.Entries.Any(item => item.Alias == service.Alias))
                throw new DaemonInstanceChangedException();
            var health = await ReadSnippetService<MonitorHealth>(service, "health", ct).ConfigureAwait(false);
            var access = await ReadSnippetService<SnippetRemoteAccess>(service, "access", ct).ConfigureAwait(false);
            ValidateMonitorHealth(health);
            if (health.RestartedSince(remote) || !access.NonFile ||
                !SupportsSnippetRun(health) || !SupportsBoundSnippetRoutes(health))
                throw new DaemonInstanceChangedException();
            if (access.Hosts == null || access.Routes == null || access.Routes.Any(route => route == null ||
                route.Profiles == null || route.Proxies == null || route.Profiles.Length is < 1 or > 5 ||
                route.Profiles.Any(profile => profile == null) || route.Proxies.Any(proxy => proxy == null)))
                throw new InvalidDataException("登记服务返回的主机路由无法读取。");
            return new(access.Hosts, access.Routes);
        }
        if (!SupportsSnippetRun(local) || SupportsBoundSnippetRoutes(local) != service.BoundRoutes)
            throw new DaemonInstanceChangedException();
        var hosts = await ReadSnippetService<HostEntry[]>(service, "hosts", ct).ConfigureAwait(false);
        var proxies = hosts.Any(host => !string.IsNullOrWhiteSpace(host.ProxyId))
            ? await ReadSnippetService<HostProxy[]>(service, "proxies", ct).ConfigureAwait(false) : [];
        var routes = hosts.Select(host => SharedHostRoute.Create(host.Name, hosts, proxies))
            .OfType<SharedHostRoute>().Where(route => route.Profiles.Length <= 5)
            .Select(route => route.Expectation).ToArray();
        return new(hosts, routes);
    }

    internal Task<Snippet[]> ReadServiceSnippets(SnippetServiceBinding service, CancellationToken ct) =>
        ReadSnippetService<Snippet[]>(service, "snippets", ct);

    internal Task<HostGroup[]> ReadSnippetGroups(SnippetServiceBinding service, CancellationToken ct) =>
        service.Remote == null || service.Management
            ? ReadSnippetService<HostGroup[]>(service, "host-groups", ct) : Task.FromResult(Array.Empty<HostGroup>());

    private Task<T> ReadSnippetService<T>(SnippetServiceBinding service, string path, CancellationToken ct) =>
        Manage<T>(HttpMethod.Get, service.Prefix + path, null, ct, readOnly: true, workflowInstance: service.Local.InstanceId);

    internal Task<SnippetResolution> PreviewSnippetRun(SnippetServiceBinding service, Snippet expected,
        SnippetRunInput input, CancellationToken ct) =>
        Manage<SnippetResolution>(HttpMethod.Post, service.Prefix + "snippets/run",
            SnippetRunBody(expected, input, true), ct, readOnly: true, workflowInstance: service.Local.InstanceId);

    internal Task<SnippetRunResponse> RunSnippet(SnippetServiceBinding service, SnippetRunBinding plan,
        CancellationToken ct, Action sending) =>
        Manage<SnippetRunResponse>(HttpMethod.Post, service.Prefix + "snippets/run",
            SnippetRunBody(plan.Definition, plan.Input, false, service.BoundRoutes ? plan.Routes : null), ct,
            transport: filesHttp, workflowInstance: service.Local.InstanceId, sending: sending);

    internal static bool SupportsBoundSnippetRoutes(MonitorHealth health) =>
        health.Capabilities?.Contains("exec.bound_routes") == true;

    private static bool SupportsSnippetRun(MonitorHealth health) =>
        health.Capabilities?.Contains("snippets.params") == true;

    internal static JsonObject SnippetRunBody(Snippet expected, SnippetRunInput input, bool preview,
        ExpectedExecRoute[]? routes = null)
    {
        var map = new JsonObject();
        foreach (var pair in input.Parameters) map[pair.Key] = pair.Value;
        var body = new JsonObject
        {
            ["name"] = expected.Name,
            ["hosts"] = new JsonArray(input.Hosts.Select(host => (JsonNode)JsonValue.Create(host)!).ToArray()),
            ["params"] = map,
            ["preview"] = preview,
            ["source"] = "native",
            ["force"] = input.Force,
            ["expected_snippet"] = JsonSerializer.SerializeToNode(expected, ReviewJson)
        };
        if (routes != null) body["expected_routes"] = JsonSerializer.SerializeToNode(routes, ReviewJson);
        return body;
    }
}

internal sealed record SnippetServiceBinding(MonitorHealth Local, string? Alias = null, string? Registry = null,
    MonitorHealth? Remote = null, bool Management = false)
{
    internal string Label => Alias == null ? "本机 daemon" : $"登记服务 · {Alias}";
    internal string Prefix => Remote == null ? "" : $"remote-workflow/{Uri.EscapeDataString(Alias!)}/{Registry}/{Remote.InstanceId:D}/";
    internal bool BoundRoutes => DaemonClient.SupportsBoundSnippetRoutes(Remote ?? Local);
}

internal sealed record SnippetRemoteBinding(MonitorHealth Health, bool NonFile, bool Management);
internal sealed record SnippetRemoteAccess(HostEntry[] Hosts, ExpectedExecRoute[] Routes, bool NonFile);
internal sealed record SnippetInventory(HostEntry[] Hosts, ExpectedExecRoute[] Routes);
internal sealed record SnippetResolution(Snippet Snippet, string Command);
internal sealed record SnippetRunResponse(Guid RunId, ExecMultiBatch Result);
