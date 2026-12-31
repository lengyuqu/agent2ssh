using System;
using System.IO;
using System.Linq;

namespace Agent2SSHNative;

internal static class RegisteredPaletteTests
{
    internal static void Verify()
    {
        var names = RegisteredPaletteModel.Tools.Select(tool => tool.Name).ToHashSet(StringComparer.Ordinal);
        var mcp = CommandPaletteModel.ToolNames.ToHashSet(StringComparer.Ordinal);
        Check(RegisteredPaletteModel.Tools.Length == 104 && names.SetEquals(mcp), "one classification per tool");
        var local = RegisteredPaletteModel.Tools.Skip(1).Take(6).ToArray();
        Check(local.Select(tool => tool.Name).SequenceEqual(new[]
        {
            "ssh_host_info", "ssh_host_update", "ssh_memory_search", "ssh_memory_read", "ssh_memory_write", "ssh_memory_history"
        }) && local.All(tool => tool.Group == "ops" && tool.Access == RegisteredPaletteAccess.LocalOnly &&
            tool.Surface == RegisteredPaletteSurface.LocalOnly), "local-only ops follow the existing host directory");
        var protocol = RegisteredPaletteModel.Tools.Where(tool => tool.Surface == RegisteredPaletteSurface.Protocol)
            .Select(tool => tool.Name).ToHashSet(StringComparer.Ordinal);
        Check(protocol.SetEquals(["ssh_load_tools", "ssh_events_subscribe"]), "the two negotiated protocol descriptions");
        Check(RegisteredPaletteModel.Tools.Count(tool => tool.Surface == RegisteredPaletteSurface.Connections) == 4 &&
            RegisteredPaletteModel.Tools.Count(tool => tool.Surface == RegisteredPaletteSurface.Form) == 86 &&
            RegisteredPaletteModel.Tools.Count(tool => tool.Surface == RegisteredPaletteSurface.Team) == 3 &&
            RegisteredPaletteModel.Tools.Count(tool => tool.Surface == RegisteredPaletteSurface.Sync) == 3,
            "86 native forms, four connection operations and six dedicated configuration destinations");

        const string alias = "stage host";
        const string command = "  > SSH_SFTP_WRITE   stage host /One/Two  Spaces.txt  ";
        var query = RegisteredPaletteModel.Parse(command);
        Check(query.Tool?.Name == "ssh_sftp_write" && query.Raw == "stage host /One/Two  Spaces.txt  ", "raw argument");
        var file = query.Tool!;
        string[] hosts = ["stage", alias, "另一个主机"];
        Check(RegisteredPaletteModel.TryTarget(file, query.Raw, "peer 1", hosts, out var target, out _) &&
            target is { Host: alias, Path: "/One/Two  Spaces.txt  " }, "longest exact alias and verbatim path");
        Check(RegisteredPaletteModel.TryTarget(file, "/absolute path", "peer 1", hosts, out target, out _) &&
            target is { Host: null, Path: "/absolute path" }, "path-only input preserves unselected host");
        Check(!RegisteredPaletteModel.TryTarget(file, "stage host ../relative", "peer 1", hosts, out _, out _) &&
            !RegisteredPaletteModel.TryTarget(file, "STAGE HOST /file", "peer 1", hosts, out _, out _) &&
            !RegisteredPaletteModel.TryTarget(file, "unknown /absolute", "peer 1", hosts, out _, out _),
            "invalid path or alias is not retargeted");
        Check(RegisteredPaletteModel.Filter(RegisteredPaletteModel.Parse("风险")).Any(tool => tool.Name == "ssh_risk_check"),
            "Chinese search finds the risk operation");
        Check(RegisteredPaletteModel.TaskId("a.raw_Task-1") && !RegisteredPaletteModel.TaskId("../1") &&
            !RegisteredPaletteModel.TaskId(".."), "task ID is not a URL");
        var session = RegisteredPaletteModel.Parse("ssh_session_close").Tool!;
        Check(!RegisteredPaletteModel.TryTarget(session, "short", "peer 1", hosts, out _, out _),
            "partial UUID is refused");

        VerifyBindings(file);
    }

    private static void VerifyBindings(RegisteredPaletteTool operation)
    {
        string[] features = ["remote.workflow", "remote.workflow.advanced", "sftp.content", "sftp.content.bound_route"];
        var local = new MonitorHealth(true, "0.6.0", 100, "broker", Guid.NewGuid(), 12, null, null, null, features);
        var peer = local with { Pid = 101, ConfigDir = "peer", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("test peer")]);
        var binding = new RegisteredConnectionBinding("test peer", registry, local, peer, false);
        var host = new HostEntry("stage host", "127.0.0.1", Port: 10008, JumpHost: "jump");
        var jump = new HostEntry("jump", "jump.example", ProxyId: "proxy");
        var proxy = new HostProxy("proxy", "proxy", "socks5", "127.0.0.2", 1080, null);
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        var scope = new RegisteredPaletteScope(binding, [host, jump], [route], true, false, false, false, false, false);

        Check(scope.Refusal(operation) == null && scope.Route(host.Name) == route, "unrestricted declared SFTP route");
        Check((scope with { Advanced = false }).Refusal(operation) != null, "scoped registration refuses SFTP content");
        var changed = scope with { Binding = binding with { Peer = peer with { Capabilities = ["remote.workflow"] } } };
        Check(changed.Refusal(operation) != null && !scope.SameBoundary(changed), "capability loss invalidates frozen context");
        changed = scope with { Binding = binding with { Local = local with { InstanceId = Guid.NewGuid() } } };
        Check(!scope.SameBoundary(changed), "replacement local daemon invalidates context");
        changed = scope with { Binding = binding with { Peer = peer with { InstanceId = Guid.NewGuid() } } };
        Check(!scope.SameBoundary(changed), "replacement peer daemon invalidates context");
        changed = scope with { Binding = binding with { Registry = registry with { Revision = new string('b', 64) } } };
        Check(!scope.SameBoundary(changed), "registry revision invalidates context");
        Check(!RegisteredConnectionOperation.SameRoute(route, route with { Proxies = [proxy with { Port = 1081 }] }),
            "proxy endpoint changes invalidate selected host route");
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidDataException("Registered palette: " + message);
    }
}
