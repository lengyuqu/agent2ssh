using System;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using Agent2SSHNative;

internal static class RegisteredManagementTests
{
    internal static void Verify()
    {
        string[] capabilities = ["remote.workflow", "remote.workflow.management",
            "remote.workflow.service_settings", "remote.workflow.non_file", "remote.workflow.advanced",
            "webdav.sync", "webdav.expected_target", "local-environments.list", "proxies.write",
            "approval.policy_editor", "sftp.terminal"];
        var local = new MonitorHealth(true, "0.6.0", 123, "broker-fixture", Guid.NewGuid(), 1, true, true, true, capabilities);
        var peer = local with { Pid = 456, ConfigDir = "peer-fixture", InstanceId = Guid.NewGuid() };
        var registry = new MonitorRegistry(new string('a', 64), [new("peer / arch")]);
        var connection = new RegisteredConnectionBinding("peer / arch", registry, local, peer, true);
        var binding = new RegisteredManagementBinding(connection, [], true, true, true, true, true, true, true);
        Check(connection.Prefix.Contains("peer%20%2F%20arch", StringComparison.Ordinal), "escaped peer alias");
        Check(binding.CanWebDav && binding.CanLocalExec && binding.CanResident && binding.CanProxies && binding.CanPolicies,
            "capability gate for selected service");
        var plain = binding with { Trusted = false };
        Check(!plain.CanWebDav && !plain.CanLocalExec && plain.CanResident && !plain.CanWriteProxies &&
            !plain.CanWritePolicies, "untrusted registration blocks writes");
        var limited = binding with { Settings = false, NonFile = false, Advanced = false };
        Check(!limited.CanWebDav && !limited.CanResident && !limited.CanLocalExec, "scope permission gate");
        Check(!(binding with { Connection = connection with { Local = local with
            { Capabilities = capabilities.Where(item => item != "webdav.expected_target").ToArray() } } }).CanWebDav,
            "both daemons must advertise target pinning");
        Check(binding.RouteBlock("ssh_sftp_ls") == null && (binding with { Files = false }).RouteBlock("ssh_sftp_ls") != null,
            "selected peer file permission");

        var upgraded = binding with { Connection = connection with
        {
            Local = local with { Capabilities = [.. capabilities, "remote.workflow.extended_settings"] },
            Peer = peer with { Capabilities = [.. capabilities, "remote.workflow.extended_settings"] }
        }};
        foreach (var page in new[] { "team", "templates", "sync", "ssh_doctor", "credentials", "prompts" })
        {
            Check(RegisteredManagementModel.Delegated(page) && upgraded.RouteBlock(page) == null &&
                binding.RouteBlock(page) != null && (upgraded with { Settings = false }).RouteBlock(page) != null &&
                (upgraded with { Trusted = false }).RouteBlock(page) != null &&
                (upgraded with { Connection = upgraded.Connection with { Peer = peer } }).RouteBlock(page) != null,
                "B17 only bound, trusted and upgraded services can open " + page);
        }
        Console.WriteLine("PASS B17 extended settings routes and capability gates");

        var status = new DesktopWebDavStatus(true, true, null, null, null, null, null, null, null, null, null);
        var saved = new DesktopWebDavConfigView(true, true, "http://127.0.0.1:5432/vault", "test", "first.backup",
            true, true, status);
        Check(RegisteredManagementModel.WebDavBlock(saved, RegisteredWebDavAction.Push) == null, "loopback fixture");
        Check(RegisteredManagementModel.WebDavBlock(saved with { Enabled = false }, RegisteredWebDavAction.Push) != null,
            "disabled config");
        Check(RegisteredManagementModel.WebDavBlock(saved with { SyncPasswordConfigured = false }, RegisteredWebDavAction.Push) != null,
            "encryption required");
        Check(RegisteredManagementModel.WebDavBlock(saved with { Url = "http://other.example/vault" },
            RegisteredWebDavAction.Push) != null, "non-loopback HTTP blocked");
        Check(RegisteredManagementModel.WebDavBlock(saved with { RemotePath = "//other.example/file" },
            RegisteredWebDavAction.Push) == null && !WebDavModel.TryUploadDestination(saved.Target with
            { RemotePath = "https://other.example/file" }, out _), "path normalization stays on the confirmed server");
        var downloaded = new RegisteredWebDavDownload(connection, saved.Target,
            new("id-1", "peer-path", 1, 129, saved.RemotePath));
        Check(downloaded.Matches(connection, saved.Target) &&
            !downloaded.Matches(connection, saved.Target with { RemotePath = "new.backup" }) &&
            !downloaded.Matches(connection with { Registry = registry with { Revision = new('b', 64) } }, saved.Target) &&
            !downloaded.Matches(connection with { Peer = peer with { InstanceId = Guid.NewGuid() } }, saved.Target) &&
            !downloaded.Matches(connection with { Local = local with { InstanceId = Guid.NewGuid() } }, saved.Target),
            "download is pinned to both instances, registry and backup path");
        var older = connection with { Local = local with { UptimeSecs = 5 }, Peer = peer with { UptimeSecs = 5 } };
        var fresh = connection with { Local = local with { UptimeSecs = 20 }, Peer = peer with { UptimeSecs = 21 } };
        var receipt = downloaded with { Binding = fresh };
        Check(older.SameTarget(fresh) && receipt.Matches(fresh, saved.Target) && !receipt.Matches(older, saved.Target),
            "a fresh download requires the verified current view, not an older uptime or a restart");
        var request = saved.Target.Request(downloaded.Result.Id);
        Check(request["download_id"]?.GetValue<string>() == downloaded.Result.Id &&
            request["expected_target"]?["remote_path"]?.GetValue<string>() == saved.RemotePath,
            "exact restore id and destination");

        var proxy = new HostProxy("proxy-peer", "Peer proxy", "socks5", "127.0.0.1", 1080, null);
        var host = new HostEntry("same-alias", "127.0.0.1", "fixture", 2201, ProxyId: proxy.Id);
        Check(RegisteredManagementModel.FindProxy([proxy], [host], proxy.Id, host.Name) == proxy, "same peer proxy reference");
        Reject<InvalidOperationException>(() => RegisteredManagementModel.FindProxy([proxy], [host], "local-proxy", host.Name));
        Reject<InvalidOperationException>(() => RegisteredManagementModel.FindProxy([proxy], [], proxy.Id, host.Name));
        Reject<ArgumentException>(() => RegisteredManagementModel.Arguments("{\"host\":\"a\",\"host\":\"b\"}"));
        Check(RegisteredManagementModel.StringArgument(RegisteredManagementModel.Arguments("{\"host\":\"same-alias\"}"), "host") ==
            host.Name, "exact association");

        var stale = new DaemonApiException("stale", HttpStatusCode.PreconditionFailed, "webdav_target_changed");
        var lost = new DaemonApiException("unknown", HttpStatusCode.BadGateway, "remote_service_receipt_unknown");
        using var timeout = JsonDocument.Parse("{\"outcome_unknown\":true}");
        var execTimeout = new DaemonApiException("timeout", HttpStatusCode.BadRequest, details: timeout.RootElement);
        Check(RegisteredManagementModel.DefinitiveRefusal(stale) && !RegisteredManagementModel.DefinitiveRefusal(lost) &&
            !RegisteredManagementModel.DefinitiveRefusal(execTimeout) &&
            !RegisteredManagementModel.DefinitiveRefusal(new HttpRequestException()), "classify definitive refusal and uncertainty");
        Console.WriteLine("RegisteredManagementTests PASS");
    }

    private static void Reject<T>(Action action) where T : Exception
    {
        try { action(); }
        catch (T) { return; }
        throw new InvalidOperationException("Expected " + typeof(T).Name);
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered management regression: {message}");
    }
}
