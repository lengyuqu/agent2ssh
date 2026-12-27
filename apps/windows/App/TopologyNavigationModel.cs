using System;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record TopologyNavigationBinding(Guid Instance, TopologyId Node, HostProxy? Proxy,
    TopologyEndpointScope? Endpoint)
{
    internal static TopologyNavigationBinding? Capture(Guid? instance, TopologyId node,
        HostProxy[] proxies, ForwardRule[] rules)
    {
        if (instance is not { } id || id == Guid.Empty) return null;
        if (node == TopologyModel.DaemonId) return new(id, node, null, null);
        if (node.Kind == TopologyKind.Proxy && FindProxy(node, proxies) is { } proxy)
            return new(id, node, proxy, null);
        if (node.Kind == TopologyKind.Endpoint && TopologyEndpointScope.Capture(id, node, rules) is { } endpoint)
            return new(id, node, null, endpoint);
        return null;
    }

    private static HostProxy? FindProxy(TopologyId node, HostProxy[] proxies) =>
        proxies.Where(item => item.Id == node.Key).ToArray() is [var proxy] ? proxy : null;

    internal bool MatchesProxy(HostProxy[] proxies) => Proxy != null && FindProxy(Node, proxies) == Proxy;

    internal bool Matches(Guid? instance, HostProxy[] proxies, ForwardRule[] rules) =>
        Instance == instance && (Proxy == null || MatchesProxy(proxies)) &&
        (Endpoint == null || Endpoint.Matches(instance, rules));
}

/// <summary>The endpoint's complete set of unique rule definitions at selection time.</summary>
internal sealed record TopologyEndpointScope(Guid Instance, TopologyId Node, ForwardRule[] Rules)
{
    internal static TopologyEndpointScope? Capture(Guid instance, TopologyId node, ForwardRule[] rules)
    {
        var ids = rules.ToLookup(rule => rule.Id);
        var matches = rules.Where(rule => TopologyModel.EndpointId(rule) == node).OrderBy(rule => rule.Id).ToArray();
        return matches.Length > 0 && matches.All(rule => ids[rule.Id].Count() == 1)
            ? new(instance, node, matches) : null;
    }

    internal bool Matches(Guid? instance, ForwardRule[] rules) =>
        instance == Instance && Capture(Instance, Node, rules) is { } current && Rules.SequenceEqual(current.Rules);

    internal ForwardRule[] Visible(Guid? instance, ForwardRule[] rules) =>
        Matches(instance, rules) ? TunnelFilterModel.Visible(Rules, null) : [];
}
