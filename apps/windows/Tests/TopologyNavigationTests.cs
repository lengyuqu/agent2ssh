using Agent2SSHNative;

internal static class TopologyNavigationTests
{
    internal static void Verify()
    {
        var instance = Guid.NewGuid();
        var service = TopologyNavigationBinding.Capture(instance, TopologyModel.DaemonId, [], []);
        Check(service?.Matches(instance, [], []) == true && !service.Matches(Guid.NewGuid(), [], []),
            "service navigation is tied to the original instance");
        Check(TopologyNavigationBinding.Capture(null, TopologyModel.DaemonId, [], []) == null &&
            TopologyNavigationBinding.Capture(Guid.Empty, TopologyModel.DaemonId, [], []) == null &&
            TopologyNavigationBinding.Capture(instance, new(TopologyKind.Daemon, "other"), [], []) == null,
            "service identity must be available and canonical");

        var first = new HostProxy("id-a", "共享名", "http", "relay-a", 3128, null);
        var second = first with { Id = "id-b", Host = "relay-b" };
        var proxyNode = new TopologyId(TopologyKind.Proxy, second.Id);
        var selectedProxy = TopologyNavigationBinding.Capture(instance, proxyNode, [first, second], [])
            ?? throw new InvalidOperationException("No binding for the selected proxy ID.");
        Check(selectedProxy.Proxy == second && selectedProxy.MatchesProxy([second, first]),
            "proxy selection uses its ID with two identical display names");
        Check(!selectedProxy.MatchesProxy([first]) && !selectedProxy.MatchesProxy([first, second with { Port = 8000 }]) &&
            !selectedProxy.MatchesProxy([second, second]), "deleted, changed and duplicate proxy identities are refused");

        var alpha1 = new ForwardRule(Guid.NewGuid(), "alpha", "local", 11001, "Relay.Example", 22, "first", null, null);
        var alpha2 = alpha1 with { Id = Guid.NewGuid(), BindPort = 11002, TargetHost = "relay.example", Name = "second" };
        var beta = alpha2 with { Id = Guid.NewGuid(), Host = "beta", BindPort = 11003 };
        var unrelated = alpha2 with { Id = Guid.NewGuid(), TargetPort = 2222 };
        ForwardRule[] rules = [beta, unrelated, alpha2, alpha1];
        var endpointNode = TopologyModel.EndpointId(alpha1);
        var endpoint = TopologyNavigationBinding.Capture(instance, endpointNode, [], rules)?.Endpoint
            ?? throw new InvalidOperationException("No binding for the selected endpoint.");
        Check(endpoint.Visible(instance, rules).SequenceEqual([alpha1, alpha2, beta]),
            "multiple rules and hosts for one endpoint, excluding a same-host rule for another port");
        Check(endpoint.Matches(instance, [alpha1, alpha2, beta]) &&
            endpoint.Matches(instance, [unrelated with { BindPort = 9999 }, alpha2, beta, alpha1]),
            "unrelated changes and definition ordering do not invalidate the endpoint");
        Check(endpoint.Visible(instance, [alpha1, alpha2, beta with { Via = "jump" }]).Length == 0 &&
            endpoint.Visible(instance, [alpha2, beta]).Length == 0 &&
            endpoint.Visible(instance, [alpha1, alpha2, beta, beta with { Id = Guid.NewGuid() }]).Length == 0,
            "a change, removal or addition to the endpoint invalidates the complete scope");
        Check(!endpoint.Matches(Guid.NewGuid(), rules) && !endpoint.Matches(null, rules),
            "other or unknown service instances cannot restore a scope");
        Check(TopologyNavigationBinding.Capture(instance, endpointNode, [],
            [alpha1, alpha2, beta, unrelated with { Id = beta.Id }]) == null,
            "ambiguous rule IDs outside the endpoint cannot enter its visible selection");
        Check(!TunnelFilterModel.ContainsDefinitions(endpoint.Visible(instance, rules), [alpha1, unrelated]),
            "visible-item protection rejects an unrelated rule from the same host");
        Check(TunnelFilterModel.Visible(rules, alpha1.Host).SequenceEqual([alpha1, unrelated, alpha2]),
            "the previous host view remains independent of the endpoint");

        var ipv6 = alpha1 with { TargetHost = "[::1]" };
        Check(TopologyModel.EndpointId(ipv6) == TopologyModel.EndpointId(ipv6 with { TargetHost = "::1" }),
            "bracketed and unbracketed IPv6 use the same graph identity");
        Console.WriteLine("PASS topology navigation bindings and endpoint tunnel scope");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Topology navigation: {message}");
    }
}
