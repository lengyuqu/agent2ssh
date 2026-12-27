using System;
using System.Text.Json;

namespace Agent2SSHNative;

internal static class RemoteContainerTests
{
    internal static void Verify()
    {
        var local = Health(1);
        var peer = Health(2);
        string revision = new('a', 64);
        var route = new RemoteContainerService("peer west", revision, local, peer, true, true);
        Check(route.Prefix == $"remote-workflow/peer%20west/{revision}/{peer.InstanceId:D}/",
            "the workflow URL includes the selected alias, registry and target instance");
        Check(route.Matches(route with { Local = local with { UptimeSecs = 6 } }), "same instances remain bound");
        Check(!route.Matches(route with { Alias = "other" }), "changed alias invalidates the selection");
        Check(!route.Matches(route with { Revision = new('b', 64) }), "changed registration invalidates the selection");
        Check(!route.Matches(route with { Local = local with { InstanceId = Guid.NewGuid() } }), "local restart invalidates the selection");
        Check(!route.Matches(route with { Remote = peer with { InstanceId = Guid.NewGuid() } }), "peer restart invalidates the selection");
        Check(RemoteContainerService.ContainersPath(true, "docker") == "containers?includeStopped=true&runtime=docker" &&
            RemoteContainerService.ContainersPath(false, "") == "containers?includeStopped=false",
            "discovery keeps the include-stopped and runtime filters");

        var row = new ContainerDiscoveryTarget("docker:container", "docker", "test-engine", "container", "fixture",
            "test-image", "Up 10 seconds", ["exec", "-it", "container", "/bin/sh"], "docker.exe", null);
        var selected = new ContainerSelection(row, route);
        const string command = "printf test";
        var envelope = selected.BindRequest(new("local:docker:container", command, Force: true));
        Check(envelope.Force == false && envelope.Stdin == null && envelope.ExpectedRoute == null,
            "registered execution uses the container identity and never asks to bypass approval");
        string wire = JsonSerializer.Serialize(envelope, DaemonClient.ReviewJson);
        using var document = JsonDocument.Parse(wire);
        var evidence = document.RootElement.GetProperty("container_target");
        Check(evidence.GetProperty("target_id").GetString() == row.Id &&
            evidence.GetProperty("context").GetString() == row.Context &&
            evidence.GetProperty("container_id").GetString() == row.ContainerId &&
            evidence.GetProperty("exec_binary").GetString() == row.ExecBinary &&
            evidence.GetProperty("exec_args")[2].GetString() == row.ContainerId,
            "execution includes discovery's identity, runtime binary and arguments");
        var confirmation = selected.Confirmation(command);
        foreach (string expected in new[] { route.Alias, row.ContainerId, row.Platform, row.ContainerName, row.Context, command })
            Check(confirmation.Contains(expected, StringComparison.Ordinal), $"confirmation includes {expected}");

        var reply = new ExecResult(envelope.Host, command, 7, "output", "error", 2, "Low", false, 0, false);
        Check(RemoteContainerService.ValidReceipt(envelope, reply), "a target-bound nonzero exit is a valid receipt");
        Check(!RemoteContainerService.ValidReceipt(envelope, reply with { Command = "different" }), "different command is unconfirmed");
        Check(!RemoteContainerService.ValidReceipt(envelope, reply with { Host = "local" }), "different target is unconfirmed");
        Check(!RemoteContainerService.ValidReceipt(envelope, reply with { Stderr = null! }), "incomplete output is unconfirmed");
        Console.WriteLine("registered service container models passed");
    }

    private static MonitorHealth Health(int pid) =>
        new(true, "0.6.0", pid, $"fixture-{pid}", Guid.NewGuid(), 5, true, true, true, []);

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception("registered service containers: " + message);
    }
}
