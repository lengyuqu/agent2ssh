using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

internal enum TopologyKind { Daemon, Host, Proxy, Tunnel, Endpoint }
internal enum TopologyState
{
    Online, Retained, Reconnecting, ReuseConnecting, ReuseActive, ReuseIdle, Disconnected,
    Listening, Starting, Stopped, Failed, Unknown
}
internal enum TopologyRelation { Manages, Jump, Proxy, OwnsTunnel, TunnelVia, TunnelTarget }

internal readonly record struct TopologyId(TopologyKind Kind, string Key)
{
    public override string ToString() => $"{Kind}:{Key}";
}

internal sealed record TopologyNode(TopologyId Id, string Label, string Subtitle, TopologyState State,
    string[] Facts, string[] Issues)
{
    internal string Display => $"{Label}  ·  {TopologyModel.Title(Id.Kind)} · {TopologyModel.Title(State)}" +
        (Issues.Length == 0 ? "" : $" · {Issues.Length} 项配置问题");
    internal bool Matches(string query, TopologyKind? kind, TopologyState? state) =>
        (kind == null || kind == Id.Kind) && (state == null || state == State) &&
        query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).All(term =>
            new[] { Display, Subtitle, Id.Key }.Concat(Facts).Concat(Issues)
                .Any(text => text.Contains(term, StringComparison.OrdinalIgnoreCase)));
    public override string ToString() => Display;
}

internal sealed record TopologyEdge(TopologyId From, TopologyId To, TopologyRelation Relation);
internal sealed record TopologyGraph(TopologyNode[] Nodes, TopologyEdge[] Edges)
{
    internal static readonly TopologyGraph Empty = new([], []);

    internal string Describe(TopologyNode node)
    {
        string NodeLabel(TopologyId id) => $"{Nodes.First(value => value.Id == id).Label} [{TopologyModel.Title(id.Kind)} · {id.Key}]";
        var neighbors = Edges.Where(edge => edge.From == node.Id || edge.To == node.Id)
            .Select(edge => $"{NodeLabel(edge.From)}  →  {TopologyModel.Title(edge.Relation)}  →  {NodeLabel(edge.To)}");
        return string.Join("\n", new[] { node.Display, $"{node.Subtitle} · ID {node.Id.Key}" }
            .Concat(node.Facts).Concat(node.Issues).Concat(neighbors.DefaultIfEmpty("无配置关系 · 孤立节点")));
    }
}

internal readonly record struct TopologyPoint(double X, double Y);
internal sealed record TopologyLayout(Dictionary<TopologyId, TopologyPoint> Positions, double Width, double Height);

internal static class TopologyModel
{
    internal const double NodeWidth = 184, NodeHeight = 62;
    internal static readonly TopologyId DaemonId = new(TopologyKind.Daemon, "daemon");

    internal static TopologyId EndpointId(ForwardRule rule) =>
        new(TopologyKind.Endpoint, Address(rule.TargetHost, rule.TargetPort).ToLowerInvariant());

    internal static string Title(TopologyKind kind) => kind switch
    {
        TopologyKind.Daemon => "服务", TopologyKind.Host => "主机", TopologyKind.Proxy => "代理",
        TopologyKind.Tunnel => "隧道", _ => "目标端点"
    };

    internal static string Title(TopologyState state) => state switch
    {
        TopologyState.Online => "服务在线",
        TopologyState.Retained => "显式保持 · 已连接",
        TopologyState.Reconnecting => "显式保持 · 正在重连",
        TopologyState.ReuseConnecting => "自动复用 · 正在连接",
        TopologyState.ReuseActive => "自动复用 · 使用中",
        TopologyState.ReuseIdle => "自动复用 · 空闲",
        TopologyState.Disconnected => "未连接",
        TopologyState.Listening => "监听中",
        TopologyState.Starting => "正在启动",
        TopologyState.Stopped => "已停止",
        TopologyState.Failed => "异常 / 失败",
        _ => "状态未知"
    };

    internal static string Title(TopologyRelation relation) => relation switch
    {
        TopologyRelation.Manages => "管理主机",
        TopologyRelation.Jump => "经跳板访问",
        TopologyRelation.Proxy => "经代理访问",
        TopologyRelation.OwnsTunnel => "隧道归属",
        TopologyRelation.TunnelVia => "隧道经跳板",
        _ => "转发到目标端点"
    };

    internal static TopologyGraph Build(string service, HostEntry[] hosts, HostProxy[] proxies, ForwardRule[] rules,
        Retained[]? connections, ForwardStatus[]? statuses)
    {
        var hostRows = hosts.ToLookup(item => item.Name, StringComparer.Ordinal);
        var proxyRows = proxies.ToLookup(item => item.Id, StringComparer.Ordinal);
        var connectionRows = (connections ?? []).ToLookup(item => item.Host, StringComparer.Ordinal);
        var statusRows = (statuses ?? []).ToLookup(item => item.Id);
        var nodes = new List<TopologyNode> { new(DaemonId, "本地 daemon", service, TopologyState.Online, [], []) };
        var edges = new List<TopologyEdge>();
        var cycle = JumpCycles(hostRows);
        var endpoints = new Dictionary<TopologyId, string>();

        foreach (var group in hostRows)
        {
            var host = group.First();
            var id = new TopologyId(TopologyKind.Host, host.Name);
            var issues = new List<string>();
            if (group.Count() > 1) issues.Add($"主机别名重复：{host.Name} · 显示第一条");
            if (cycle.Contains(host.Name)) issues.Add("处于跳板循环中");
            edges.Add(new(DaemonId, id, TopologyRelation.Manages));
            string? jump = host.JumpHost?.Trim();
            if (!string.IsNullOrEmpty(jump))
            {
                if (jump == host.Name) issues.Add($"跳板指向自身：{jump}");
                Reference(id, jump, TopologyKind.Host, hostRows.Contains(jump), TopologyRelation.Jump, "缺少跳板", edges, issues);
            }
            if (host.ProxyId is { Length: > 0 } proxy)
                Reference(id, proxy, TopologyKind.Proxy, proxyRows.Contains(proxy), TopologyRelation.Proxy,
                    "缺少代理", edges, issues);

            var connection = connectionRows[host.Name].FirstOrDefault();
            bool statusKnown = connections != null && connectionRows[host.Name].Count() <= 1;
            var state = statusKnown ? HostState(connection) : TopologyState.Unknown;
            var facts = new List<string> { $"分组：{host.Group}" };
            if (statusKnown)
            {
                var retained = HostState(connection, showReuse: false);
                facts.Add($"手动保持：{Title(retained)}");
                facts.Add(connection?.AutoReuse is { } reuse
                    ? $"自动复用：{Title(ReuseState(reuse))} · 活动通道 {reuse.ActiveChannels} · 已复用通道 {reuse.ReusedChannels}"
                    : "自动复用：无状态记录");
                if (connection?.ChannelSummary is { } channels && connection.Connected) facts.Add(channels);
                if (connection?.LastError is { Length: > 0 } error) facts.Add($"连接错误：{error}");
            }
            nodes.Add(new(id, host.Name, host.Address, state, facts.ToArray(), issues.ToArray()));
        }

        foreach (var group in proxyRows)
        {
            var proxy = group.First();
            var id = new TopologyId(TopologyKind.Proxy, proxy.Id);
            nodes.Add(new(id, proxy.Name, $"{proxy.Protocol.ToUpperInvariant()} · {Address(proxy.Host, proxy.Port)}",
                TopologyState.Unknown, ["daemon 未报告代理的独立连接状态"],
                group.Count() > 1 ? [$"代理 ID 重复：{proxy.Id} · 显示第一条"] : []));
        }

        foreach (var group in rules.GroupBy(rule => rule.Id))
        {
            var rule = group.First();
            var id = new TopologyId(TopologyKind.Tunnel, rule.Id.ToString("D"));
            var issues = new List<string>();
            if (group.Count() > 1) issues.Add($"隧道 ID 重复：{rule.Id:D} · 显示第一条");
            if (hostRows.Contains(rule.Host)) edges.Add(new(new(TopologyKind.Host, rule.Host), id, TopologyRelation.OwnsTunnel));
            else issues.Add($"缺少所属主机：{rule.Host}");
            if (rule.Via is { Length: > 0 } via)
                Reference(id, via, TopologyKind.Host, hostRows.Contains(via), TopologyRelation.TunnelVia,
                    "缺少隧道跳板", edges, issues);
            var endpoint = EndpointId(rule);
            endpoints.TryAdd(endpoint, endpoint.Key);
            edges.Add(new(id, endpoint, TopologyRelation.TunnelTarget));
            var status = statusRows[rule.Id].SingleOrDefaultSafe();
            var state = status switch
            {
                { State: "error" or "stopping_error" or "failed" } => TopologyState.Failed,
                { State: "starting" } => TopologyState.Starting,
                { State: "stopped" } => TopologyState.Stopped,
                { State: "active", Listening: true } => TopologyState.Listening,
                _ => TopologyState.Unknown
            };
            var facts = new List<string> { $"所属主机：{rule.Host}", $"配置监听端口：{rule.BindPort}" };
            if (status != null)
            {
                facts.Add($"daemon 报告：{status.StateLabel}");
                if (state == TopologyState.Listening && status.EffectivePort is { } port)
                    facts.Add($"实际监听端口：{port}");
                facts.Add(status.Traffic);
            }
            nodes.Add(new(id, rule.Label, rule.Arrow, state, facts.ToArray(), issues.ToArray()));
        }

        foreach (var endpoint in endpoints)
            nodes.Add(new(endpoint.Key, endpoint.Value, "转发目标", TopologyState.Unknown, ["目标可达性未检测"], []));

        return new(nodes.OrderBy(node => node.Id.Kind).ThenBy(node => node.Id.Key, StringComparer.Ordinal).ToArray(),
            edges.OrderBy(edge => edge.From.Kind).ThenBy(edge => edge.From.Key, StringComparer.Ordinal)
                .ThenBy(edge => edge.Relation).ThenBy(edge => edge.To.Key, StringComparer.Ordinal).ToArray());
    }

    internal static TopologyLayout Layout(TopologyGraph graph)
    {
        const double margin = 26, column = 286, row = 88;
        var positions = new Dictionary<TopologyId, TopologyPoint>();
        double width = 2 * margin, height = 2 * margin;
        int x = 0;
        foreach (var group in graph.Nodes.GroupBy(node => node.Id.Kind))
        {
            int y = 0;
            foreach (var node in group)
            {
                double left = margin + x * column, top = margin + y++ * row;
                positions.Add(node.Id, new(left, top));
                width = Math.Max(width, left + NodeWidth + margin + 38);
                height = Math.Max(height, top + NodeHeight + margin);
            }
            x++;
        }
        return new(positions, width, height);
    }

    private static TopologyState HostState(Retained? connection, bool showReuse = true) => connection switch
    {
        { Reconnecting: true } => TopologyState.Reconnecting,
        { Connected: true, Healthy: true } => TopologyState.Retained,
        { Connected: true } or { State: "failed" or "recovery_failed" or "unhealthy" or "degraded" } => TopologyState.Failed,
        { AutoReuse: { } reuse } when showReuse => ReuseState(reuse),
        { State: not (null or "" or "disconnected" or "not_connected") } => TopologyState.Unknown,
        _ => TopologyState.Disconnected
    };

    private static TopologyState ReuseState(AutoReuseStatus reuse) => reuse.State switch
    {
        "connecting" => TopologyState.ReuseConnecting,
        "active" => TopologyState.ReuseActive,
        "idle" => TopologyState.ReuseIdle,
        _ => TopologyState.Unknown
    };

    private static void Reference(TopologyId from, string name, TopologyKind kind, bool found,
        TopologyRelation relation, string issue, List<TopologyEdge> edges, List<string> issues)
    {
        if (found) edges.Add(new(from, new(kind, name), relation));
        else issues.Add($"{issue}：{name}");
    }

    private static HashSet<string> JumpCycles(ILookup<string, HostEntry> hosts)
    {
        var done = new HashSet<string>(StringComparer.Ordinal);
        var cycles = new HashSet<string>(StringComparer.Ordinal);
        foreach (var host in hosts)
        {
            var path = new List<string>();
            var indices = new Dictionary<string, int>(StringComparer.Ordinal);
            string? name = host.Key;
            while (name != null && hosts.Contains(name) && !done.Contains(name))
            {
                if (!indices.TryAdd(name, path.Count))
                {
                    if (path.Count - indices[name] > 1) cycles.UnionWith(path.Skip(indices[name]));
                    break;
                }
                path.Add(name);
                name = hosts[name].First().JumpHost?.Trim();
            }
            done.UnionWith(path);
        }
        return cycles;
    }

    private static string Address(string host, int port)
    {
        string address = host.Trim('[', ']');
        return address.Contains(':') ? $"[{address}]:{port}" : $"{address}:{port}";
    }

    private static T? SingleOrDefaultSafe<T>(this IEnumerable<T> source) where T : class
    {
        using var rows = source.GetEnumerator();
        if (!rows.MoveNext()) return null;
        var first = rows.Current;
        return rows.MoveNext() ? null : first;
    }
}

/// <summary>Captures the profiles and proxy records visible from one node, including broken
/// chains. A duplicate identity cannot identify a target, and a missing reference is significant.</summary>
internal sealed record TopologyHostBinding(HostEntry[] Profiles, HostProxy[] Proxies, bool Routable)
{
    internal static TopologyHostBinding? Capture(string alias, HostEntry[] hosts, HostProxy[] proxies)
    {
        var byHost = hosts.ToLookup(host => host.Name, StringComparer.Ordinal);
        var byProxy = proxies.ToLookup(proxy => proxy.Id, StringComparer.Ordinal);
        var profiles = new List<HostEntry>();
        var referenced = new List<HostProxy>();
        var visited = new HashSet<string>(StringComparer.Ordinal);
        bool valid = true;
        string? next = alias;
        while (!string.IsNullOrEmpty(next))
        {
            if (!visited.Add(next) || !byHost.Contains(next))
            {
                valid = false;
                break;
            }
            if (byHost[next].Count() != 1) return null;
            var profile = byHost[next].Single();
            profiles.Add(profile);
            if (profile.ProxyId is { Length: > 0 } id)
            {
                if (byProxy[id].Count() > 1) return null;
                if (byProxy[id].SingleOrDefault() is { } proxy) referenced.Add(proxy);
                else valid = false;
            }
            next = profile.JumpHost?.Trim();
        }
        return profiles.Count == 0 ? null : new(profiles.ToArray(), referenced.ToArray(), valid);
    }

    internal bool Matches(TopologyHostBinding? current) =>
        current != null && Routable == current.Routable && Profiles.Length == current.Profiles.Length &&
        Profiles.Zip(current.Profiles).All(pair =>
            (pair.First with { Tags = null }) == (pair.Second with { Tags = null }) &&
            (pair.First.Tags ?? []).SequenceEqual(pair.Second.Tags ?? [], StringComparer.Ordinal)) &&
        Proxies.SequenceEqual(current.Proxies);
}
