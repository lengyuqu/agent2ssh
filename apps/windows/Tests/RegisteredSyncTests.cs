using System;
using System.IO;
using System.Linq;
using System.Net;
using Agent2SSHNative;

internal static class RegisteredSyncTests
{
    internal static void Verify()
    {
        string[] capabilities = [RegisteredConnectionBinding.Workflow, RegisteredManagementBinding.SettingsCapability,
            RegisteredSyncModel.ExtendedCapability];
        var local = new MonitorHealth(true, "0.6.0", 11, "broker", Guid.NewGuid(), 1, true, true, true, capabilities);
        var peer = local with { Pid = 22, ConfigDir = "peer", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("registered")]);
        var connection = new RegisteredConnectionBinding("registered", registry, local, peer, true);
        HostEntry first = new("a", "192.0.2.1", Tags: ["sample"]);
        HostEntry second = new("b", "192.0.2.2");
        HostEntry third = new("c", "192.0.2.3");
        var target = new RegisteredManagementBinding(connection, [first, second, third], false, true,
            true, false, false, false, false);
        var diff = new SshSyncDiff([new("a", first.Host, null, null), new("b", second.Host, null, null)],
            [new("d", "192.0.2.4", null, null)],
            [new("c", "port", "", "2222"), new("c", "hostname", third.Host, "192.0.2.5")], [], "counts");
        var reviewed = RegisteredSyncPreview.Create(target, diff);
        Check(reviewed.HasCompleteHosts && reviewed.Matches(RegisteredSyncPreview.Create(target with
        {
            Hosts = [third, second, first with { Tags = ["sample"] }]
        }, diff with { OnlyInAgent2ssh = diff.OnlyInAgent2ssh.Reverse().ToArray(), Conflicts = diff.Conflicts.Reverse().ToArray(),
            Summary = "presentation change" })), "unstable daemon row ordering does not invalidate preview");
        Check(!reviewed.Matches(RegisteredSyncPreview.Create(target with
        {
            Hosts = [first with { KeyPath = "/peer/id_fixture" }, second, third]
        }, diff)), "key path changes the exported content despite identical diff");
        Check(!reviewed.Matches(RegisteredSyncPreview.Create(target, diff with { OnlyInSshConfig = [] })) &&
            !reviewed.Matches(RegisteredSyncPreview.Create(target with { Connection = connection with
            {
                Peer = peer with { InstanceId = Guid.NewGuid() }
            } }, diff)), "SSH changes and instance replacement invalidate confirmation");
        Check(!RegisteredSyncPreview.Create(target with { Hosts = [first, third] }, diff).HasCompleteHosts,
            "difference outside the bound inventory disables export");
        Reject(() => RegisteredSyncPreview.Create(target, diff with { Matching = ["c"] }), "duplicate alias across categories");
        Reject(() => RegisteredSyncPreview.Create(target, diff with { Conflicts = null! }), "incomplete difference");

        reviewed.CheckReceipt(new("/tmp/peer/.ssh/config.d/agent2ssh.conf", 3));
        reviewed.CheckReceipt(new(@"C:\Users\remote\.ssh\config.d\agent2ssh.conf", 3));
        Reject(() => reviewed.CheckReceipt(new("/tmp/peer/.ssh/config", 3)), "primary config cannot be a valid receipt");
        Reject(() => reviewed.CheckReceipt(new("/tmp/peer/.ssh/config.d/agent2ssh.conf", 2)), "unexpected export count");
        Check(!RegisteredSyncModel.IsIncludePath("~/.ssh/config.d/agent2ssh.conf") &&
            !RegisteredSyncModel.IsIncludePath("/peer/../.ssh/config.d/agent2ssh.conf") &&
            !RegisteredSyncModel.IsIncludePath("/peer/.SSH/config.d/agent2ssh.conf"), "remote absolute path with platform semantics");

        Check(RegisteredSyncModel.Block(target) == null && RegisteredSyncModel.Block(target with { Settings = false })!.Contains("权限") &&
            RegisteredSyncModel.Block(target with { Trusted = false })!.Contains("HTTPS") &&
            RegisteredSyncModel.Block(target with { Connection = connection with { Peer = peer with { Capabilities = [] } } })!.Contains("对端") &&
            RegisteredSyncModel.Block(target with { Connection = connection with { Local = local with { Capabilities = [] } } })!.Contains("本机"),
            "distinguish denied, untrusted, old broker and old peer");
        var unknown = new DaemonApiException("dropped", HttpStatusCode.BadGateway, "remote_service_receipt_unknown");
        var denied = new DaemonApiException("denied", HttpStatusCode.Forbidden);
        Check(!RegisteredManagementModel.DefinitiveRefusal(unknown) && RegisteredManagementModel.DefinitiveRefusal(denied),
            "lost and rejected writes have distinct outcomes");

        var report = new RegisteredDoctorReport(peer.Version, 9, "warning",
        [new("daemon", "ok", "serving"), new("config_directory", "ok", "available"),
            new("hosts_config", "warning", "defaults"), new("embedded_ssh", "ok", "built_in"), new("embedded_keygen", "ok", "built_in")]);
        report.Validate(connection);
        Reject(() => (report with { Version = "different" }).Validate(connection), "report version must match bound peer");
        Reject(() => (report with { Checks = report.Checks[..^1] }).Validate(connection), "report must cover diagnostics through dependencies");
        Console.WriteLine("RegisteredSyncTests PASS");
    }

    private static void Check(bool result, string name)
    {
        if (!result) throw new InvalidOperationException(name);
    }

    private static void Reject(Action action, string name)
    {
        try { action(); }
        catch (InvalidDataException) { return; }
        throw new InvalidOperationException(name);
    }
}
