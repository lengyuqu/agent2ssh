using System;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using Agent2SSHNative;

internal static class RegisteredCredentialsTests
{
    internal static void Verify()
    {
        Check(!RegisteredCredentialsModel.OpenPrompts("credentials", "") &&
            RegisteredCredentialsModel.OpenPrompts("prompts", "{}"), "distinct status and prompt entry points");
        Reject<ArgumentException>(() => RegisteredCredentialsModel.OpenPrompts("prompts", """{"answer":"fixture"}"""),
            "a navigation link cannot prefill an answer");
        Reject<ArgumentException>(() => RegisteredCredentialsModel.OpenPrompts("credentials", """{"host":"fixture"}"""),
            "a navigation link cannot choose the cache host");
        Reject<ArgumentException>(() => RegisteredCredentialsModel.OpenPrompts("unlock", ""), "no remote unlock route");

        Check(new RegisteredCredentialSummary(true, false).RecoveryGuide?.Contains("解锁") == true, "locked guide");
        Check(new RegisteredCredentialSummary(false, false).RecoveryGuide?.Contains("初始化") == true, "initialization guide");
        Check(new RegisteredCredentialSummary(true, false, true).RecoveryGuide?.Contains("原主密码") == true, "automatic migration guide");
        Check(new RegisteredCredentialSummary(true, false, true, true).RecoveryGuide?.Contains("密钥文件") == true, "missing key guide");
        Check(new RegisteredCredentialSummary(false, false, true).RecoveryGuide == null &&
            new RegisteredCredentialSummary(true, true).RecoveryGuide == null, "ready states need no recovery");
        Reject<JsonException>(() => JsonSerializer.Deserialize<RegisteredCredentialSummary>("{}", DaemonClient.ReviewJson),
            "malformed status cannot appear to need initialization");

        var local = Health("broker", 5001);
        var peer = Health("peer", 5002);
        var binding = new RegisteredConnectionBinding("peer", new(new string('a', 64), [new("peer")]), local, peer, true);
        var target = new RegisteredManagementBinding(binding, [], false, true, true, true, false, false, false);
        RegisteredCredentialsModel.RequireAccess(target, cache: true);
        Reject<MonitorReadException>(() => RegisteredCredentialsModel.RequireAccess(target with { Settings = false }), "scoped access");
        Reject<DaemonApiException>(() => RegisteredCredentialsModel.RequireAccess(target with { Trusted = false }), "trusted transport");
        Reject<MonitorReadException>(() => RegisteredCredentialsModel.RequireAccess(target with
        { Connection = binding with { Local = local with { Capabilities = [RegisteredManagementBinding.SettingsCapability] } } }),
            "broker extended settings capability");
        var readOnly = target with { Connection = binding with { Peer = peer with
        { Capabilities = [RegisteredManagementBinding.SettingsCapability, RegisteredCredentialsModel.ExtendedCapability] } } };
        RegisteredCredentialsModel.RequireAccess(readOnly);
        Reject<MonitorReadException>(() => RegisteredCredentialsModel.RequireAccess(readOnly, cache: true), "cache capability required for writes");

        var host = new HostEntry("test/% γ", "host.invalid", "user", 2201, KeyPath: "/key", JumpHost: "via", ProxyId: "p");
        var jump = new HostEntry("via", "jump.invalid", "user", 2202);
        var reserved = new HostEntry("local:pwsh", "other.invalid");
        var proxy = new HostProxy("p", "fixture", "socks5", "proxy.invalid", 8800, null);
        var route = new ExpectedExecRoute([host, jump], [proxy]);
        var current = RegisteredCredentialsModel.CacheHosts(binding, [host, reserved], [route, new([reserved], [])]);
        Check(current.Length == 1 && current[0].Host == host, "only explicit SSH inventory routes appear as options");
        Check(RegisteredCredentialsModel.CacheHosts(binding, [host with { Port = 2205 }], [route]).Length == 0 &&
            RegisteredCredentialsModel.CacheHosts(binding, [host], [route, route]).Length == 0, "stale or ambiguous routes are omitted");
        Check(current[0].SameRoute(new(host, new([host, jump], [proxy]))) &&
            !current[0].SameRoute(new(host, new([host, jump with { Port = 2206 }], [proxy]))) &&
            !current[0].SameRoute(new(host, new([host, jump], [proxy with { Port = 8801 }]))), "all route hops and proxies match");

        var attempts = new RegisteredPromptAttempts();
        var nonce = Guid.NewGuid();
        int accepted = Enumerable.Range(0, 6).AsParallel().Count(_ => attempts.Begin(peer.InstanceId!.Value, nonce));
        Check(accepted == 1 && attempts.Contains(peer.InstanceId!.Value, nonce) &&
            !attempts.Begin(peer.InstanceId.Value, nonce) && attempts.Begin(local.InstanceId!.Value, nonce),
            "one submission per waiter on the original peer across concurrent callers and lost outcomes");
        Check(RegisteredCredentialsModel.ObserveUnknown(true).Contains("仍在等待") &&
            RegisteredCredentialsModel.ObserveUnknown(false).Contains("原 SSH 操作") &&
            RegisteredCredentialsModel.ObserveUnknown(null).Contains("回读服务凭据"), "read-back remains observational");
        Console.WriteLine("RegisteredCredentialsTests PASS");
    }

    private static MonitorHealth Health(string dir, int pid) => new(true, "0.6.0", pid, dir, Guid.NewGuid(),
        30, true, null, null, [RegisteredManagementBinding.SettingsCapability, RegisteredCredentialsModel.ExtendedCapability,
            RegisteredCredentialsModel.CacheCapability]);

    private static void Reject<T>(Action test, string name) where T : Exception
    {
        try { test(); }
        catch (T) { return; }
        Check(false, name);
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException($"Registered credentials regression: {message}");
    }
}
