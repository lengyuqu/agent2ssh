using System;
using System.Linq;

namespace Agent2SSHNative;

// A topology link represents a set of rule definitions, not a search string.
// Never narrow the set to an active host filter before comparing definitions.
internal sealed record RegisteredTunnelScope(RegisteredConnectionBinding Binding, TopologyId Node, ForwardRule[] Rules)
{
    internal static RegisteredTunnelScope? Capture(RegisteredConnectionBinding binding, TopologyId node,
        ForwardRule[]? complete, ForwardRule[] visible)
    {
        if (complete == null || binding.Peer.InstanceId is not { } peer || peer == Guid.Empty) return null;
        ForwardRule[] matches;
        if (node.Kind == TopologyKind.Endpoint)
        {
            var endpoint = TopologyEndpointScope.Capture(peer, node, complete);
            if (endpoint == null) return null;
            matches = endpoint.Rules;
        }
        else if (node.Kind == TopologyKind.Tunnel && Guid.TryParseExact(node.Key, "D", out var id) && id != Guid.Empty)
        {
            matches = complete.Where(rule => rule.Id == id).ToArray();
            if (matches.Length != 1) return null;
        }
        else return null;
        if (!TunnelFilterModel.ContainsDefinitions(visible, matches)) return null;
        return new(binding, node, matches);
    }

    internal bool StillMatches(RegisteredConnectionBinding binding, ForwardRule[]? complete, ForwardRule[] visible) =>
        Binding.SameTarget(binding) && Capture(binding, Node, complete, visible) is { } live &&
        TunnelFilterModel.MatchesSelection(Rules, live.Rules);
}

internal static class RegisteredOverviewRoute
{
    internal static bool SameHost(RegisteredConnectionSnapshot original, RegisteredConnectionSnapshot live, string alias) =>
        original.Binding.SameTarget(live.Binding) && original.Find(alias) is { Route: { } before } oldRow &&
        live.Find(alias) is { Route: { } after } newRow && !oldRow.Host.ChangesConnection(newRow.Host) &&
        RegisteredConnectionOperation.SameRoute(before, after);

    internal static HostProxy? Proxy(RegisteredConnectionBinding binding, TopologyId node, HostProxy[]? original,
        HostProxy[]? current)
    {
        if (node.Kind != TopologyKind.Proxy || original == null || current == null ||
            TopologyNavigationBinding.Capture(binding.Peer.InstanceId, node, original, []) is not { Proxy: { } proxy } captured)
            return null;
        return captured.MatchesProxy(current) ? proxy : null;
    }
}
