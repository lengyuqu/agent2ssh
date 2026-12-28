using System;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RegisteredTerminalTests
{
    internal static void Verify()
    {
        string[] capabilities = [RegisteredConnectionBinding.Workflow, "terminal.bound_route"];
        var local = new MonitorHealth(true, "0.6.0", 1, "local", Guid.NewGuid(), 20, null, null, null, capabilities);
        var remote = local with { Pid = 2, ConfigDir = "peer", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("east"), new("west")]);
        var binding = new RegisteredConnectionBinding("east", registry, local, remote, Management: true)
            { Terminal = true, TerminalBoundRoute = true };
        var host = new HostEntry("shared", "ssh-peer", "fixture", 2211, JumpHost: "jump", ProxyId: "proxy");
        var jump = new HostEntry("jump", "jump-peer");
        var proxy = new HostProxy("proxy", "fixture", "socks5", "proxy-peer", 1080, null);
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        var terminal = new RegisteredTerminalTarget(binding, host, route);
        Check(terminal.IsBound && RegisteredTerminalTarget.Refusal(binding) == null, "full binding enables the terminal");
        Check(terminal.Matches(terminal with { Host = host with { Group = "new-group" },
            Route = new([host with { Tags = ["test"] }, jump], [proxy]) }), "display changes preserve the same PTY target");
        var newer = terminal with { Binding = binding with
        {
            Local = local with { UptimeSecs = 25 },
            Peer = remote with { UptimeSecs = 24 }
        } };
        Check(terminal.Matches(newer) && newer.Matches(terminal),
            "a live PTY matches the same target in both earlier and later directory snapshots");
        Check(!newer.Binding.SameTarget(binding), "a fresh chronological read still rejects regressed uptime");
        Check(!terminal.Matches(terminal with { Binding = binding with { Local = local with { Pid = 3 } } }) &&
              !terminal.Matches(terminal with { Binding = binding with { Peer = remote with { ConfigDir = "changed" } } }),
            "process identity and configuration path must match");
        Check(!terminal.Matches(terminal with { Binding = binding with { Alias = "west" } }), "different registrations do not share a PTY");
        Check(!terminal.Matches(terminal with { Binding = binding with { Registry = registry with { Revision = new string('b', 64) } } }),
            "different registry revisions do not share a PTY");
        Check(!terminal.Matches(terminal with { Binding = binding with { Peer = remote with { InstanceId = Guid.NewGuid() } } }) &&
              !terminal.Matches(terminal with { Binding = binding with { Local = local with { InstanceId = Guid.NewGuid() } } }),
            "both daemon instances are required");
        var moved = host with { Port = 2212 };
        Check(!terminal.Matches(terminal with { Host = moved, Route = new([moved, jump], [proxy]) }), "different SSH port cannot focus the old PTY");
        Check(!terminal.Matches(terminal with { Route = new([host, jump with { Host = "changed" }], [proxy]) }) &&
              !terminal.Matches(terminal with { Route = new([host, jump], [proxy with { Port = 1081 }]) }),
            "jump and proxy changes cannot focus the old PTY");
        Check(!(terminal with { Host = moved }).IsBound && !(terminal with { Route = new([], []) }).IsBound,
            "missing or inconsistent inventory cannot form a terminal target");
        var localAlias = host with { Name = "local:pwsh" };
        Check(!(terminal with { Host = localAlias, Route = new([localAlias, jump], [proxy]) }).IsBound,
            "the terminal accepts registered SSH aliases only");
        Check(RegisteredTerminalTarget.Refusal(binding with { Terminal = false }) != null &&
              RegisteredTerminalTarget.Refusal(binding with { Terminal = null }) == RegisteredTerminalTarget.Unavailable &&
              RegisteredTerminalTarget.Refusal(binding with { TerminalBoundRoute = false }) == RegisteredTerminalTarget.Unavailable &&
              RegisteredTerminalTarget.Refusal(binding with { Local = local with { Capabilities = [RegisteredConnectionBinding.Workflow] } }) ==
                  RegisteredTerminalTarget.Unavailable &&
              RegisteredTerminalTarget.Refusal(binding with { Peer = remote with { Capabilities = [RegisteredConnectionBinding.Workflow] } }) ==
                  RegisteredTerminalTarget.Unavailable,
            "restricted or legacy daemons fail before upgrading a WebSocket");

        using var routeHeader = JsonDocument.Parse(Convert.FromBase64String(DaemonClient.BoundTerminalRouteHeader(route)));
        Check(routeHeader.RootElement.GetProperty("profiles")[1].GetProperty("name").GetString() == jump.Name &&
              routeHeader.RootElement.GetProperty("proxies")[0].GetProperty("id").GetString() == proxy.Id,
            "WebSocket header transports the complete public route");
    }

    private static void Check(bool condition, string failure)
    {
        if (!condition) throw new InvalidOperationException($"Registered terminal regression: {failure}");
    }
}
