using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record PingNavigationRow(string Host, TopologyHostBinding? Route, PingResult? Result = null,
    string? Problem = null)
{
    public string Label
    {
        get
        {
            string verdict = Result switch
            {
                { Reachable: true } => "可达",
                { Reachable: false } => "不可达",
                _ => "无结果"
            };
            string latency = Result?.LatencyMs is { } time ? $" · {time} ms" : "";
            string? details = Problem ?? Result?.Error;
            return $"{Host} · {verdict}{latency}" + (details == null ? "" : $" · {details}");
        }
    }
}

internal sealed record PingProbe(string[] Hosts, int? TimeoutSecs);

/// <summary>The result list owns the routes and instance used for the probe. A row stays
/// stale once invalidated, even if the configuration is later edited back.</summary>
internal sealed class PingNavigationModel
{
    internal const string RouteChanged = "检查目标已变化，请重新选择主机并重新探测。";
    internal const string InstanceChanged = "daemon 实例已变化，请重新探测。";

    private readonly Dictionary<string, PingNavigationRow> rows = new(StringComparer.Ordinal);
    private PingProbe? pending;
    internal Guid? Instance { get; private set; }
    internal int? TimeoutSecs { get; private set; }
    internal IEnumerable<PingNavigationRow> Rows => rows.Values;

    internal PingNavigationRow[] VisibleRows(bool problemsOnly) =>
        rows.Values.Where(row => !problemsOnly || row.Result?.Reachable != true || row.Problem != null).ToArray();

    internal PingNavigationRow? Row(string host) => rows.GetValueOrDefault(host);

    internal PingProbe Begin(IEnumerable<string> targets, HostEntry[] hosts, HostProxy[] proxies, int? timeoutSecs)
    {
        Clear();
        TimeoutSecs = timeoutSecs;
        foreach (string name in targets.Distinct(StringComparer.Ordinal))
        {
            var route = TopologyHostBinding.Capture(name, hosts, proxies);
            rows.Add(name, route is { Routable: true } && route.Profiles.Length <= 5
                ? new(name, route) : new(name, null, Problem: "主机的跳板或代理配置无法解析，请刷新并重新选择。"));
        }
        return pending = new(rows.Keys.ToArray(), timeoutSecs);
    }

    internal PingProbe? Recheck(PingNavigationRow row)
    {
        if (pending != null || !CanAct(row)) return null;
        return pending = new([row.Host], TimeoutSecs);
    }

    internal bool CanAct(PingNavigationRow row) => Instance != null && ReferenceEquals(Row(row.Host), row) &&
        row.Route != null && row.Result != null && row.Problem == null;

    internal bool Bind(PingProbe probe, Guid instance)
    {
        if (!ReferenceEquals(pending, probe) || Instance is { } pinned && pinned != instance) return false;
        Instance = instance;
        return true;
    }

    internal void InvalidateRoutes(HostEntry[] hosts, HostProxy[] proxies)
    {
        foreach (var row in rows.Values.ToArray())
            if (row.Route is { } route && row.Problem == null &&
                !route.Matches(TopologyHostBinding.Capture(row.Host, hosts, proxies)))
                Invalidate(row.Host, RouteChanged);
    }

    internal void Invalidate(string host, string problem)
    {
        if (Row(host) is { } row) rows[host] = row with { Problem = problem };
    }

    internal void InvalidateInstance()
    {
        Instance = null;
        pending = null;
        foreach (var row in rows.Values.ToArray()) Invalidate(row.Host, InstanceChanged);
    }

    internal void Clear()
    {
        rows.Clear();
        Instance = null;
        pending = null;
        TimeoutSecs = null;
    }

    internal bool Complete(PingProbe probe, PingResult[] results)
    {
        if (!ReferenceEquals(pending, probe) || Instance == null) return false;
        pending = null;
        var byHost = results.ToLookup(result => result.Host, StringComparer.Ordinal);
        foreach (string name in probe.Hosts)
        {
            if (Row(name) is not { Problem: null } row) continue;
            var matches = byHost[name];
            rows[name] = matches.Count() == 1
                ? row with { Result = matches.Single() }
                : row with { Problem = "daemon 未返回该主机的唯一结果。" };
        }
        return true;
    }

    internal void End(PingProbe probe)
    {
        if (ReferenceEquals(pending, probe)) pending = null;
    }

    internal bool IsPending(PingProbe probe) => ReferenceEquals(pending, probe);
}
