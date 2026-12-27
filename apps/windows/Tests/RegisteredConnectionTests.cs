using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredConnectionTests
{
    internal static void Verify()
    {
        var capabilities = new[] { RegisteredConnectionBinding.Workflow, RegisteredConnectionBinding.ManagementCapability,
            RegisteredConnectionBinding.ControlCapability };
        var local = new MonitorHealth(true, "0.6.0", 120, "local-fixture", Guid.NewGuid(), 50, null, null, null, capabilities);
        var peer = local with { Pid = 121, ConfigDir = "peer-fixture", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("peer"), new("other")]);
        var binding = new RegisteredConnectionBinding("peer", registry, local, peer, true);
        var host = new HostEntry("same", "ssh-peer", "user", 2211, KeyPath: "/peer/key", JumpHost: "jump", ProxyId: "proxy");
        var jump = new HostEntry("jump", "jump-peer");
        var other = new HostEntry("Adapter", "SSH-Adapter", "root", 2212);
        var proxy = new HostProxy("proxy", "peer-proxy", "socks5", "socks-peer", 1080, "fixture");
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        RegisteredConnectionStatus State(HostEntry selected, string state = "not_connected",
            bool connected = false, bool healthy = false, bool recovering = false, AutoReuseStatus? reuse = null) =>
            new(selected.Name, connected, healthy, recovering, state, connected ? 2UL : 0UL, reuse, null);

        RegisteredConnectionSnapshot Snapshot(RegisteredConnectionStatus[] states, ExpectedExecRoute[]? routes = null,
            RegisteredConnectionBinding? selected = null) =>
            RegisteredConnectionSnapshot.Create(selected ?? binding, [host, other], routes ?? [route], states);

        var none = Snapshot([State(host), State(other)]);
        var plan = new RegisteredConnectionOperation(binding, route, RegisteredConnectionAction.Connect);
        Check(plan.CanSubmit(none), "confirmed direct wire snapshot allows keeping peer SSH");
        Check(!plan.CanSubmit(Snapshot([])), "missing alias status is unknown, not inferred unretained");
        Check(!plan.CanSubmit(Snapshot([State(host), State(host)])), "duplicate alias status is unknown");
        Check(!plan.CanSubmit(Snapshot([State(host)], [route, route])), "ambiguous route has no control");
        Check(Snapshot([State(host, "future_state")]).Find("same")!.State == RegisteredConnectionState.Unknown,
            "unknown wire state never enables a mutation");
        Check(Snapshot([State(host)], selected: binding with { Management = false }).Find("same")!.State ==
            RegisteredConnectionState.Unavailable, "scope withholds status");
        Check(!plan.CanSubmit(Snapshot([State(host)], selected: binding with
            { Local = local with { Capabilities = [.. capabilities.Take(2)] } })), "local capability required");
        Check(!plan.CanSubmit(Snapshot([State(host)], selected: binding with
            { Peer = peer with { Capabilities = [.. capabilities.Take(2)] } })), "peer capability required");

        var automatic = Snapshot([State(host, reuse: new("idle", 0, 1, 5)), State(other)]);
        var healthy = Snapshot([State(host, "connected", true, true), State(other)]);
        var broken = Snapshot([State(host, "recovery_failed")]);
        var recovering = Snapshot([State(host, "recovering", recovering: true)]);
        var disconnect = plan with { Action = RegisteredConnectionAction.Disconnect };
        var reconnect = plan with { Action = RegisteredConnectionAction.Reconnect };
        Check(plan.CanSubmit(automatic) && !disconnect.CanSubmit(automatic), "automatic lease distinct from retention");
        Check(!plan.CanSubmit(healthy) && reconnect.CanSubmit(healthy) && disconnect.CanSubmit(healthy), "healthy actions");
        Check(reconnect.CanSubmit(broken) && disconnect.CanSubmit(broken), "failed recovery is still retained");
        Check(!reconnect.CanSubmit(recovering) && !disconnect.CanSubmit(recovering), "active recovery must settle first");
        Check(disconnect.Confirmation.Contains("活动通道", StringComparison.Ordinal) &&
            disconnect.Confirmation.Contains(host.Address, StringComparison.Ordinal) &&
            disconnect.Confirmation.Contains("登记服务「peer」", StringComparison.Ordinal), "confirm shows disruption and exact target");
        Check(healthy.Filter("", false).First().Host == other && healthy.Filter("SSH-PEER user", true).Single().Host == host &&
            healthy.Filter("", true).First().Host == other, "alias/address search and retained-state sort");

        Check(!plan.CanSubmit(Snapshot([State(host)], [route with { Profiles = [host, jump with { Host = "other-jump" }] }])),
            "jump route changed");
        Check(!plan.CanSubmit(Snapshot([State(host)], [route with { Proxies = [proxy with { Port = 1081 }] }])),
            "proxy route changed");
        Check(!plan.CanSubmit(Snapshot([State(host)], [route with { Profiles = [host with { KeyPath = "/peer/other-key" }, jump] }])),
            "inventory differs from route snapshot");
        Check(plan.Observe(Snapshot([State(host)], selected: binding with { Alias = "other" })) == null &&
            plan.Observe(Snapshot([State(host)], selected: binding with
                { Registry = registry with { Revision = new string('b', 64) } })) == null &&
            plan.Observe(Snapshot([State(host)], selected: binding with { Local = local with { InstanceId = Guid.NewGuid() } })) == null &&
            plan.Observe(Snapshot([State(host)], selected: binding with { Peer = peer with { InstanceId = Guid.NewGuid() } })) == null,
            "unknown result can only observe the original service binding");

        var wire = JsonSerializer.SerializeToElement(new { expected_route = DaemonClient.PublicConnectionRoute(route) },
            DaemonClient.ReviewJson).GetProperty("expected_route");
        Check(wire.GetProperty("profiles")[0].GetProperty("key_path").GetString() == "/peer/key" &&
            wire.GetProperty("profiles")[1].GetProperty("name").GetString() == "jump" &&
            wire.GetProperty("proxies")[0].GetProperty("id").GetString() == "proxy" &&
            !wire.GetProperty("profiles")[0].TryGetProperty("password", out _), "write carries the public route only");
        Check(binding.Prefix == $"remote-workflow/peer/{registry.Revision}/{peer.InstanceId:D}/", "broker path binds registry and peer");
        Check(!RegisteredConnectionOperation.IsUnknown(new IOException(), false) &&
            RegisteredConnectionOperation.IsUnknown(new IOException(), true) &&
            !RegisteredConnectionOperation.IsUnknown(new DaemonApiException("route changed", HttpStatusCode.Conflict, "route_changed"), true) &&
            !RegisteredConnectionOperation.IsUnknown(new DaemonApiException("preflight offline", HttpStatusCode.BadGateway, "remote_unavailable"), true) &&
            RegisteredConnectionOperation.IsUnknown(new DaemonApiException("dropped", HttpStatusCode.BadGateway, "remote_connection_result_unknown"), true),
            "before-send, refusal and post-send uncertainty remain distinct");
        try
        {
            JsonSerializer.Deserialize<RegisteredConnectionStatus>("""{ "host": "same" }""", DaemonClient.ReviewJson);
            throw new InvalidOperationException("partial status unexpectedly accepted");
        }
        catch (JsonException) { }
    }

    private static void Check(bool condition, string failure)
    {
        if (!condition) throw new InvalidOperationException($"Registered connection regression: {failure}");
    }
}
