using System;
using System.IO;

namespace Agent2SSHNative;

internal static class RegisteredOverviewRouteTests
{
    internal static void Verify()
    {
        var id = Guid.NewGuid();
        var registry = new MonitorRegistry("rev", [new("demo")]);
        var local = new MonitorHealth(true, "0.6.0", 1, "local", Guid.NewGuid(), 10, null, null, null, []);
        var peer = local with { InstanceId = id, Pid = 2, ConfigDir = "peer" };
        var binding = new RegisteredConnectionBinding("demo", registry, local, peer, true);
        var one = new ForwardRule(Guid.NewGuid(), "a", "local", 4551, "db.internal", 5432, "same", null, null);
        var two = one with { Id = Guid.NewGuid(), Host = "b", BindPort = 4552 };
        var endpoint = TopologyModel.EndpointId(one);
        var selection = RegisteredTunnelScope.Capture(binding, endpoint, [one, two], [one, two])!;
        Check(selection.StillMatches(binding, [two, one], [one, two]), "a stable set tolerates reordered responses");
        Check(!selection.StillMatches(binding, [one, two], [one]), "a hidden sibling prevents partial localization");
        Check(!selection.StillMatches(binding, [one], [one]), "removed sibling invalidates a selection");
        var changed = one with { BindPort = 5533 };
        Check(!selection.StillMatches(binding, [changed, two], [changed, two]), "same ID changed definition");
        Check(!selection.StillMatches(binding, [one, one, two], [one, two]), "duplicate ID");
        Check(!selection.StillMatches(binding with { Peer = peer with { InstanceId = Guid.NewGuid() } }, [one, two], [one, two]),
            "peer restarted under the same alias");
        Check(!selection.StillMatches(binding with { Registry = registry with { Revision = "new" } }, [one, two], [one, two]),
            "registry revision");
        Check(RegisteredTunnelScope.Capture(binding, endpoint, null, [one]) == null, "unknown is not an empty list");
        var rule = new TopologyId(TopologyKind.Tunnel, one.Id.ToString("D"));
        Check(RegisteredTunnelScope.Capture(binding, rule, [one, two], [one, two])?.Rules is [var match] && match == one,
            "single tunnel selected by ID, not display name");
        var proxy = new HostProxy("p1", "Primary", "socks5", "127.0.0.1", 5501, null);
        var other = proxy with { Id = "p2" };
        var node = new TopologyId(TopologyKind.Proxy, proxy.Id);
        Check(RegisteredOverviewRoute.Proxy(binding, node, [proxy, other], [other, proxy]) == proxy, "same proxy name");
        Check(RegisteredOverviewRoute.Proxy(binding, node, [proxy], [proxy with { Port = 5502 }]) == null, "proxy drift");
        Check(RegisteredOverviewRoute.Proxy(binding, node, [proxy], [proxy, proxy]) == null, "duplicate proxy");
        RegisteredConnectionSnapshot Hosts(HostEntry host) =>
            RegisteredConnectionSnapshot.Create(binding, [host], [new ExpectedExecRoute([host], [])], null);
        var item = new HostEntry("a", "peer-a");
        Check(RegisteredOverviewRoute.SameHost(Hosts(item), Hosts(item), "a") &&
            !RegisteredOverviewRoute.SameHost(Hosts(item), Hosts(item with { Port = 1234 }), "a"), "host route change");
        Console.WriteLine("PASS B19 overview exact service, proxy identity and complete endpoint selection");
    }

    private static void Check(bool ok, string name)
    {
        if (!ok) throw new InvalidDataException("Registered overview: " + name);
    }
}
