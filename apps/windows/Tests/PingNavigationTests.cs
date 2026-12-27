using System.Text.Json;
using Agent2SSHNative;

internal static class PingNavigationTests
{
    internal static void Verify()
    {
        HostEntry[] hosts =
        [
            new("web", "destination", User: "web-user", Port: 2200, JumpHost: "jump",
                KeyPath: "/test-key", InitCommand: "draft-not-for-routing"),
            new("jump", "relay", ProxyId: "one"),
            new("other", "other-host"),
            new("broken", "somewhere", JumpHost: "missing")
        ];
        HostProxy[] proxies =
        [
            new("one", "same name", "socks5", "proxy-one", 1080, "proxy-user"),
            new("two", "same name", "socks5", "proxy-two", 1080, null)
        ];
        var model = new PingNavigationModel();
        var instance = Guid.NewGuid();
        var run = model.Begin(["web", "other", "web"], hosts, proxies, 7);
        Require(run.Hosts.SequenceEqual(["web", "other"]) && run.TimeoutSecs == 7,
            "probe targets must be unique and ordered");
        Require(model.Bind(run, instance), "initial probe must bind exactly one instance");
        var route = model.Row("web")!.Route!;
        Require(route.Profiles.Select(profile => profile.Name).SequenceEqual(["web", "jump"]) &&
            route.Proxies.Select(proxy => proxy.Id).SequenceEqual(["one"]), "jump and proxy are part of the probe");

        using var wire = JsonDocument.Parse(Convert.FromBase64String(
            DaemonClient.BoundTerminalRouteHeader(new ExpectedExecRoute(route.Profiles, route.Proxies))));
        var profile = wire.RootElement.GetProperty("profiles")[0];
        var proxy = wire.RootElement.GetProperty("proxies")[0];
        Require(profile.GetProperty("key_path").GetString() == "/test-key" &&
            profile.GetProperty("jump_host").GetString() == "jump" &&
            !profile.TryGetProperty("init_command", out _) && !profile.TryGetProperty("password", out _) &&
            proxy.GetProperty("id").GetString() == "one", "terminal wire route includes only public route fields");

        Require(model.Complete(run,
            [new("other", false, 22, "timed out"), new("unrequested", true, 1, null), new("web", true, 4, null)]),
            "initial response did not complete");
        var firstWeb = model.Row("web")!;
        var other = model.Row("other")!;
        Require(firstWeb.Label.Contains("4 ms") && other.Label.Contains("22 ms") &&
            other.Label.Contains("timed out") && model.Row("unrequested") == null, "discard foreign rows and preserve evidence");
        Require(model.VisibleRows(true).SequenceEqual([other]) && model.VisibleRows(false).Length == 2,
            "problems filter must apply to an already completed inspection");

        var recheck = model.Recheck(firstWeb)!;
        Require(recheck.Hosts.SequenceEqual(["web"]) && recheck.TimeoutSecs == 7 &&
            model.Recheck(other) == null && !model.Bind(recheck, Guid.NewGuid()) && model.Bind(recheck, instance),
            "only one recheck at a time and it keeps the probe identity and timeout");
        Require(!model.Complete(run, [new("web", true, 1, null)]) &&
            model.Complete(recheck, [new("web", true, 12, null)]), "late batch reply must lose to the recheck");
        Require(model.Row("web")?.Result?.LatencyMs == 12 && ReferenceEquals(other, model.Row("other")) &&
            !model.CanAct(firstWeb) && model.CanAct(model.Row("web")!), "refresh only the selected row and retire its old action");

        var skipped = model.Recheck(model.Row("web")!)!;
        model.InvalidateRoutes(hosts, [proxies[0] with { Port = 1081 }, proxies[1]]);
        Require(model.Complete(skipped, [new("web", true, 2, null)]) &&
            model.Row("web")?.Result?.LatencyMs == 12 && model.Row("web")?.Problem == PingNavigationModel.RouteChanged,
            "a late reply may not revive a row after its proxy changes");
        model.InvalidateRoutes(hosts, proxies);
        Require(!model.CanAct(model.Row("web")!) && model.CanAct(other) && model.VisibleRows(true).Length == 2,
            "restoring a previous route cannot reactivate a stale result or stale the unaffected row");

        var cancelled = model.Recheck(other)!;
        model.End(cancelled);
        var newer = model.Recheck(other)!;
        Require(!model.Complete(cancelled, [new("other", true, 0, null)]) &&
            model.Complete(newer, [new("other", true, 9, null)]), "a cancelled request cannot overwrite its replacement");
        var changing = model.Recheck(model.Row("other")!)!;
        model.InvalidateInstance();
        Require(!model.Complete(changing, [new("other", true, 3, null)]) && model.Instance == null &&
            model.Rows.All(row => !model.CanAct(row)), "a replaced instance invalidates every action and pending response");

        var cleared = model.Begin(["web", "broken"], hosts, proxies, null);
        Require(model.Row("broken") is { Route: null, Problem: not null } && model.Bind(cleared, instance),
            "a broken jump chain cannot produce a bound probe row");
        model.InvalidateRoutes([hosts[0], hosts[1] with { Host = "changed-relay" }, hosts[2], hosts[3]], proxies);
        Require(model.Row("web")?.Problem == PingNavigationModel.RouteChanged, "a jump host edit invalidates its dependent result");
        model.Clear();
        Require(!model.Complete(cleared, [new("web", true, 0, null)]) && !model.Rows.Any(),
            "closing or selecting new targets must drop old results and late responses");
    }

    private static void Require(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Ping navigation: {message}");
    }
}
