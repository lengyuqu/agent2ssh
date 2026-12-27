using System;
using System.IO;
using System.Linq;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredActivityTests
{
    internal static void Verify()
    {
        VerifyTopologyBinding();
        VerifyEventStream();
    }

    private static void VerifyTopologyBinding()
    {
        var local = new MonitorHealth(true, "0.6.0", 100, "broker", Guid.NewGuid(), 10, null, null, null,
            [RegisteredConnectionBinding.Workflow, RegisteredConnectionBinding.ManagementCapability,
                RegisteredActivityBinding.NonFileCapability, RegisteredActivityBinding.EventCapability,
                RegisteredActivityBinding.UsageCapability]);
        var peer = local with { Pid = 101, ConfigDir = "peer", InstanceId = Guid.NewGuid(),
            Capabilities = [RegisteredConnectionBinding.Workflow, RegisteredConnectionBinding.ManagementCapability,
                RegisteredActivityBinding.NonFileCapability, "sessions.usage"] };
        var registry = new MonitorRegistry(new('c', 64), [new("test-peer"), new("limited")]);
        var scope = new RegisteredActivityBinding(new("test-peer", registry, local, peer, true), true);
        Check(scope.EventIssue == null && scope.UsageIssue == null && scope.ManagementIssue == null,
            "the broker advertises SSE and usage proxy independently of the peer");
        Check((scope with { NonFile = false }).EventIssue == MonitorIssue.Refused &&
            (scope with { NonFile = false }).UsageIssue == MonitorIssue.Refused,
            "restricted registrations cannot subscribe or read global usage");
        Check((scope with { Target = scope.Target with { Peer = peer with { Capabilities = [] } } }).UsageIssue ==
            MonitorIssue.Unsupported, "old peer is distinguished from denial");

        var host = new HostEntry("same", "peer-host", Port: 2222, JumpHost: "jump");
        var jump = new HostEntry("jump", "peer-jump", ProxyId: "proxy");
        var proxy = new HostProxy("proxy", "Peer Proxy", "socks5", "peer-socks", 1080, null);
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        var inventory = new RegisteredActivityInventory([host, new("local:pwsh", "ignored")], [route], true, true);
        var status = new RegisteredConnectionStatus("same", true, true, false, "connected", 1, null, null);
        var snapshot = RegisteredActivitySnapshot.Create(scope, inventory, new([status], null),
            new(new SessionOccupancyReport(), null), new(null, MonitorIssue.Refused),
            new([new(Guid.NewGuid(), "same", "local", 0, "destination", 80, null, null, null),
                new(Guid.NewGuid(), "outside", "local", 0, "elsewhere", 80, null, null, null)], null),
            new(null, MonitorIssue.Unsupported));
        Check(snapshot.Connections.Rows is [{ State: RegisteredConnectionState.Retained }] &&
            snapshot.Rules.Length == 1 && snapshot.Proxies is [var discovered] && discovered == proxy &&
            snapshot.Retained is [{ Connected: true }],
            "snapshot binds only visible SSH hosts and their tunnel rules");
        Check(snapshot.TryResolveHost("same", inventory, out var match) && match == host, "selected exact host and route");
        Check(!snapshot.TryResolveHost("same", inventory with
            { Hosts = [host with { Port = 3000 }] }, out _), "same alias never substitutes a different endpoint");
        Check(!snapshot.TryResolveHost("same", inventory with
            { Routes = [route with { Profiles = [host, jump with { Host = "new-jump" }] }] }, out _),
            "a changed jump hop invalidates navigation");
        Check(!snapshot.TryResolveHost("same", inventory with
            { Routes = [route with { Proxies = [proxy with { Port = 1082 }] }] }, out _),
            "a changed proxy invalidates navigation");
        Check(!snapshot.TryResolveHost("same", inventory with { Routes = [route, route] }, out _) &&
            !snapshot.TryResolveHost("same", inventory with { Hosts = [] }, out _),
            "an ambiguous or withdrawn host is unavailable");
    }

    private static void VerifyEventStream()
    {
        var id = Guid.NewGuid();
        string Payload(Guid eventId, string kind) => JsonSerializer.Serialize(new
        {
            id = eventId, event_type = kind, timestamp = DateTimeOffset.UtcNow,
            data = new { host = "same", decision = "allowed", command = "secret-command" }
        });
        var parser = new RegisteredActivityEventParser();
        var events = new RegisteredActivityEvents();
        events.SetState(RegisteredActivityStreamState.Online);
        foreach (var character in $": keepalive\r\n\r\nevent: agent2ssh\r\ndata: {Payload(id, "exec_started")}\r\n\r\n" +
            $"event: agent2ssh\ndata: {Payload(id, "exec_started")}\n\n" +
            $"event: agent2ssh\ndata: {Payload(Guid.NewGuid(), "session_output")}\n\n" +
            "event: agent2ssh\ndata: {\"event_type\":\"event_bus_lagged\",\ndata: \"skipped\":4}\n\n")
        {
            if (parser.Append(character) is { } value) events.Add(value);
        }
        var first = events.Read(-1);
        Check(first.State == RegisteredActivityStreamState.Online &&
            first.Events is [{ Type: "event_bus_lagged" }, { Type: "exec_started" }], "SSE framing, lag, dedupe and output exclusion");
        var recorded = first.Events![1];
        Check(recorded.Matches("SAME exec_started") && !recorded.Matches("secret-command") && !recorded.Matches("same denied"),
            "event filtering is multi-term and excludes command text");
        Check(events.Read(first.Revision).Events == null, "unchanged event buffer does not copy events");
        foreach (var count in Enumerable.Range(0, RegisteredActivityEvents.Limit + 1))
            events.Add(new(Guid.NewGuid(), "fixture", null, count.ToString()));
        events.SetState(RegisteredActivityStreamState.Interrupted, MonitorIssue.Offline);
        var latest = events.Read(first.Revision);
        Check(latest.Events?.Length == RegisteredActivityEvents.Limit &&
            latest.Events[0].Type == "stream_interrupted" && latest.Events[1].Text == RegisteredActivityEvents.Limit.ToString() &&
            latest.Events.Skip(1).All(value => value.Type == "fixture") && latest.Issue == MonitorIssue.Offline,
            "event history stays bounded during disconnection");
        try
        {
            for (int i = 0; i <= 1024 * 1024; i++) parser.Append('a');
            throw new InvalidOperationException("unbounded SSE frame was accepted");
        }
        catch (InvalidDataException) { }
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered activity regression: {message}");
    }
}
