using Agent2SSHNative;

internal static class TopologyTests
{
    internal static void Verify()
    {
        var tunnel = Guid.Parse("20b3f25c-8bd5-4710-a0e1-a17dc79a1e7c");
        var other = Guid.Parse("e9cdf0ba-193d-48b1-9b79-d8ba7beb69ad");
        HostEntry[] hosts =
        [
            new("共享名", "destination", JumpHost: "jump", Tags: ["prod"]),
            new("jump", "bastion", ProxyId: "p1"),
            new("missing", "missing", JumpHost: "gone", ProxyId: "absent"),
            new("self", "self", JumpHost: "self"),
            new("cycle-a", "a", JumpHost: "cycle-b"),
            new("cycle-b", "b", JumpHost: "cycle-a"),
            new("to-cycle", "c", JumpHost: "cycle-a"),
            new("reused", "r"),
            new("known-idle", "i"),
            new("failed", "f")
        ];
        HostProxy[] proxies =
        [
            new("p1", "共享名", "http", "relay", 3128, null),
            new("p2", "共享名", "http", "old-relay", 3129, null)
        ];
        ForwardRule[] tunnels =
        [
            new(tunnel, "共享名", "local", 0, "[::1]", 22, "共享名", null, "jump"),
            new(other, "unconfigured", "remote", 3222, "::1", 22, "共享名", null, "gone")
        ];
        Retained[] connections =
        [
            new("共享名", true, true) { AutoReuse = new("idle", 0, 3, 18) },
            new("reused", false, false) { State = "not_connected", AutoReuse = new("idle", 0, 3, 18) },
            new("failed", false, false) { State = "recovery_failed" },
            new("jump", false, false) { State = "not_connected", AutoReuse = new("active", 2, 1, null) }
        ];
        ForwardStatus[] stats =
        [
            new(tunnel, "共享名", "active", true, true, 0, 0, 0, 48512),
            new(other, "unconfigured", "error", false, false, 0, 0, 0, null)
        ];

        var graph = TopologyModel.Build("127.0.0.1:7722", hosts, proxies, tunnels, connections, stats);
        TopologyId Id(TopologyKind kind, string key) => new(kind, key);
        TopologyNode Node(TopologyKind kind, string key) => graph.Nodes.Single(node => node.Id == Id(kind, key));
        TopologyNode Host(string key) => Node(TopologyKind.Host, key);
        bool Edge(TopologyId from, TopologyId to, TopologyRelation relation) => graph.Edges.Contains(new(from, to, relation));
        var host = Host("共享名");
        var jump = Host("jump");
        var proxy = Node(TopologyKind.Proxy, "p1");
        var listening = Node(TopologyKind.Tunnel, tunnel.ToString("D"));
        var failedTunnel = Node(TopologyKind.Tunnel, other.ToString("D"));
        var endpoint = graph.Nodes.Single(node => node.Id.Kind == TopologyKind.Endpoint);

        Check(graph.Nodes.Count(node => node.Label == "共享名") == 5, "duplicate labels across distinct identities");
        Check(Edge(host.Id, jump.Id, TopologyRelation.Jump) && Edge(jump.Id, proxy.Id, TopologyRelation.Proxy), "directed jump and proxy");
        Check(Edge(host.Id, listening.Id, TopologyRelation.OwnsTunnel) && Edge(listening.Id, jump.Id, TopologyRelation.TunnelVia) &&
            Edge(listening.Id, endpoint.Id, TopologyRelation.TunnelTarget), "forward owner, via and normalized IPv6 endpoint");
        Check(Host("missing").Issues.Length == 2 && failedTunnel.Issues.Length == 2, "unresolved references stay visible");
        Check(Edge(Host("self").Id, Host("self").Id, TopologyRelation.Jump) && Host("self").Issues.Single().Contains("自身") &&
            Host("cycle-a").Issues.Single().Contains("循环") && Host("cycle-b").Issues.Single().Contains("循环") &&
            Host("to-cycle").Issues.Length == 0, "self-edge and exact cycle members");
        Check(graph.Describe(Node(TopologyKind.Proxy, "p2")).Contains("孤立节点"), "unused proxy");
        Check(host.State == TopologyState.Retained && host.Facts.Any(fact => fact.Contains("自动复用 · 空闲")) &&
            jump.State == TopologyState.ReuseActive && Host("reused").State == TopologyState.ReuseIdle &&
            Host("known-idle").State == TopologyState.Disconnected && Host("failed").State == TopologyState.Failed,
            "retained, active reuse, idle reuse, disconnected and failed reflect runtime records");
        Check(listening.State == TopologyState.Listening && listening.Facts.Contains("实际监听端口：48512") &&
            failedTunnel.State == TopologyState.Failed && proxy.State == TopologyState.Unknown, "listening, failed and unknown");
        Check(host.Matches("共享  destination", TopologyKind.Host, TopologyState.Retained) &&
            !host.Matches("共享", TopologyKind.Proxy, null) && !host.Matches("共享", null, TopologyState.ReuseIdle),
            "search conjuncts with type and runtime");

        var noRuntime = TopologyModel.Build("service", hosts.Reverse().ToArray(), proxies.Reverse().ToArray(),
            tunnels.Reverse().ToArray(), null, null);
        Check(noRuntime.Nodes.Where(node => node.Id.Kind != TopologyKind.Daemon)
            .All(node => node.State == TopologyState.Unknown), "failed read results stay unknown");
        var position = TopologyModel.Layout(graph);
        var reordered = TopologyModel.Layout(noRuntime);
        Check(position.Positions.SequenceEqual(reordered.Positions) && position.Width == reordered.Width &&
            position.Height == reordered.Height, "layout stable across input order and live state changes");

        var duplicates = TopologyModel.Build("service", [.. hosts, hosts[0]], [.. proxies, proxies[0]], [.. tunnels, tunnels[0]],
            connections, stats);
        Check(duplicates.Nodes.Length == graph.Nodes.Length && duplicates.Nodes.Count(node =>
            node.Issues.Any(issue => issue.Contains("重复"))) == 3, "duplicate stable identities collapse and surface errors");
        var binding = TopologyHostBinding.Capture(host.Id.Key, hosts, proxies)!;
        Check(binding.Routable && binding.Matches(TopologyHostBinding.Capture(host.Id.Key,
            [hosts[0] with { Tags = ["prod"] }, .. hosts.Skip(1)], proxies)), "same profile after fresh deserialization");
        Check(!binding.Matches(TopologyHostBinding.Capture(host.Id.Key,
            hosts.Select(row => row.Name == "jump" ? row with { Host = "replacement" } : row).ToArray(), proxies)),
            "changed jump rejected");
        Check(!binding.Matches(TopologyHostBinding.Capture(host.Id.Key, hosts,
            [proxies[0] with { Port = 1234 }, proxies[1]])), "changed proxy with same ID rejected");
        Check(!binding.Matches(TopologyHostBinding.Capture(host.Id.Key, hosts.Skip(1).ToArray(), proxies)) &&
            !binding.Matches(TopologyHostBinding.Capture(host.Id.Key,
                [hosts[0] with { InitCommand = "true" }, .. hosts.Skip(1)], proxies)),
            "deleted alias and same-name changed profile rejected");
        Check(TopologyHostBinding.Capture(host.Id.Key, [.. hosts, hosts[0]], proxies) == null &&
            TopologyHostBinding.Capture(host.Id.Key, hosts, [.. proxies, proxies[0]]) == null &&
            TopologyHostBinding.Capture("cycle-a", hosts, proxies) is { Routable: false } &&
            TopologyHostBinding.Capture("missing", hosts, proxies) is { Routable: false }, "broken routes gated");
        Console.WriteLine("Topology graph, runtime, layout and host revalidation checks passed");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Topology: {message}");
    }
}
