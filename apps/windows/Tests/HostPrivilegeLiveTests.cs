using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text.Json;
using Agent2SSHNative;

internal static class HostPrivilegeLiveTests
{
    private const string Host = "auth13-windows-fixture";
    private const string StateRoute = "desktop/host-privileges/state";
    private const string WriteRoute = "desktop/host-privileges";
    private const string Login = "auth13-windows-synthetic-login";
    private const string Passphrase = "auth13-windows-synthetic-passphrase";
    private const string FirstSu = "auth13-windows-synthetic-su-first";
    private const string SecondSu = "auth13-windows-synthetic-su-second";
    private static readonly HostEntry Profile = new(Host, "192.0.2.13", User: "fixture", KeyPath: "synthetic-key-path");

    internal static async Task Verify()
    {
        string binary = Environment.GetEnvironmentVariable("AGENT2SSH_AUTH13_DAEMON_BIN")
            ?? throw new InvalidOperationException("AGENT2SSH_AUTH13_DAEMON_BIN is required for the live test.");
        using var budget = new CancellationTokenSource(TimeSpan.FromMinutes(2));
        var ct = budget.Token;
        using var daemon = await Fixture.Start(binary, ct);
        using var client = await daemon.Connect(ct);
        var instance = client.DiscoveryInstanceId!.Value;
        var adapter = client.CreateHostPrivilegeAdapter();
        Check(adapter != null && adapter.Instance == instance.ToString("D"), "production factory binds the discovered instance");
        var health = await client.Get<JsonElement>("health", ct);
        Check(client.SupportsManagedMethod("sudo") && client.SupportsManagedMethod("su") &&
            !client.SupportsManagedMethod("unknown") && !client.SupportsPrivilegeReview && adapter is not IDesktopPrivilegeAdapter &&
            health.TryGetProperty("privilege_methods", out var methods) && methods.GetArrayLength() == 2 &&
            methods[0].GetString() == "sudo" && methods[1].GetString() == "su",
            "loopback sudo and su do not activate the desktop prompt protocol");
        var before = await client.Review(ct);
        var fresh = (await client.ReadHostPrivilege(adapter, null, ct))!.Privilege;
        Check(fresh is { Revision: "", SuPassword: CredentialStateV1.NotConfigured }, "new-host state");

        int backupEvents = 0;
        client.BackupConfigurationChanged += (_, _) => backupEvents++;
        var created = await client.SaveHostPrivilege(adapter, fresh, null, Profile, Login, Passphrase,
            SuPasswordActionV1.Replace, FirstSu, ct);
        var configured = (await client.ReadHostPrivilege(adapter, created.Name, ct))!;
        Check(created.KeyPath == Profile.KeyPath && configured is
            { Privilege.SuPassword: CredentialStateV1.Configured, LoginPassword: null, Passphrase: null },
            "atomic create returns the ordinary host profile and redacted su state");

        await VerifyGuards(daemon, client, adapter!, configured.Privilege, created, ct);
        var kept = await client.SaveHostPrivilege(adapter, configured.Privilege, created, created with { Role = "fixture" },
            null, null, SuPasswordActionV1.Keep, null, ct);
        var keptState = (await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege;
        Check(kept.Role == "fixture" && keptState.SuPassword == CredentialStateV1.Configured &&
            keptState.Revision != configured.Privilege.Revision, "keep applies ordinary edits with a fresh revision");
        await Refused(async () => await client.SaveHostPrivilege(adapter, configured.Privilege, kept, kept,
            null, null, SuPasswordActionV1.Keep, null, ct), HttpStatusCode.Conflict);
        var moved = await client.SaveHostPrivilege(adapter, keptState, kept, kept with { Host = "192.0.2.14", Port = 2222, User = "other" },
            null, null, SuPasswordActionV1.Keep, null, ct);
        var movedState = (await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege;
        Check(movedState.SuPassword == CredentialStateV1.Unavailable, "keep leaves the saved password bound to the previous endpoint");
        var replaced = await client.SaveHostPrivilege(adapter, movedState, moved, moved, null, null,
            SuPasswordActionV1.Replace, SecondSu, ct);
        var replacedState = (await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege;
        Check(replacedState.SuPassword == CredentialStateV1.Configured && replacedState.Revision != movedState.Revision,
            "replacement binds the password to the new endpoint");
        var movedAgain = await client.SaveHostPrivilege(adapter, replacedState, replaced, replaced with { Port = 2223 }, null, null,
            SuPasswordActionV1.Keep, null, ct);
        var unavailable = (await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege;
        Check(unavailable.SuPassword == CredentialStateV1.Unavailable, "second endpoint change leaves the old password unavailable");
        await client.SaveHostPrivilege(adapter, unavailable, movedAgain, movedAgain, null, null,
            SuPasswordActionV1.Clear, null, ct);
        var cleared = (await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege;
        Check(cleared.SuPassword == CredentialStateV1.NotConfigured && cleared.Revision != unavailable.Revision &&
            backupEvents == 6, "clear of an unavailable password and verified write acknowledgements");

        string inventory = await daemon.ReadInventory(ct);
        Check(!inventory.Contains("su_password", StringComparison.Ordinal) && !ContainsSecret(inventory),
            "plain host inventory has no su field or secret values");
        var after = await client.Review(ct);
        Check(before.ApprovalInstance == after.ApprovalInstance && before.Approvals.SequenceEqual(after.Approvals),
            "host operations do not create or consume ordinary approvals");
        daemon.Stop();
        // Session endpoints under .daemon-ipc include a Unix socket on Darwin.
        foreach (var path in Directory.EnumerateFiles(daemon.Config))
            Check(!ContainsSecret(await File.ReadAllTextAsync(path, ct)), "no plaintext fixture values in config or logs");
        Console.WriteLine("PASS AUTH-13 real daemon Windows host create, keep, replace, clear, redaction, binding and approval isolation");

        await Refused(async () => await client.ReadHostPrivilege(adapter, Host, ct), null);
        using var replacement = await Fixture.Start(binary, ct, daemon.Endpoint.Port);
        try
        {
            await client.SaveHostPrivilege(adapter, cleared, movedAgain, movedAgain, null, null,
                SuPasswordActionV1.Keep, null, ct);
            throw new InvalidOperationException("write moved to another daemon");
        }
        catch (DaemonInstanceChangedException) { }
        using var replacementClient = await replacement.Connect(ct);
        Check((await replacementClient.Hosts(ct)).Length == 0, "replacement instance received no host update");
        Console.WriteLine("PASS AUTH-13 real daemon offline and replacement-instance guards");

        if (Environment.GetEnvironmentVariable("AGENT2SSH_AUTH13_BASELINE_DAEMON_BIN") is { } oldBinary)
        {
            using var legacy = await Fixture.Start(oldBinary, ct);
            using var legacyClient = await legacy.Connect(ct);
            var legacyAdapter = legacyClient.CreateHostPrivilegeAdapter();
            Check(legacyClient.Supports("hosts.write") && legacyAdapter == null &&
                await legacyClient.ReadHostPrivilege(legacyAdapter, null, ct) == null, "old daemon selects the ordinary editor");
            var saved = await legacyClient.SaveHost(null, Profile, null, null, ct);
            var edited = await legacyClient.SaveHost(saved, saved with { Role = "legacy" }, null, null, ct);
            Check(edited.Role == "legacy", "old daemon accepts ordinary create and update");
            Console.WriteLine("PASS AUTH-13 real baseline daemon legacy host create and update");
        }
    }

    private static async Task VerifyGuards(Fixture daemon, DaemonClient client, IDesktopHostPrivilegeAdapter adapter,
        HostPrivilegeStateV1 state, HostEntry original, CancellationToken ct)
    {
        await Refused(async () => await client.ReadHostPrivilege(adapter, "auth13-windows-absent", ct), HttpStatusCode.NotFound);
        using var scoped = await daemon.Connect(ct, "scoped.token");
        var scopedAdapter = scoped.CreateHostPrivilegeAdapter();
        await Refused(async () => await scoped.ReadHostPrivilege(scopedAdapter, Host, ct), HttpStatusCode.Forbidden);
        await Refused(async () => await scoped.SaveHostPrivilege(scopedAdapter, state, original, original, null, null,
            SuPasswordActionV1.Replace, SecondSu, ct), HttpStatusCode.Forbidden);

        var body = new { host = Host };
        var write = new { intent = "update", original_name = Host, expected = original, host = original };
        var privileged = new { write, action = "replace", expected_revision = state.Revision, replacement = SecondSu };
        foreach (var (method, path, payload) in new (HttpMethod, string, object)[]
            { (HttpMethod.Post, StateRoute, body), (HttpMethod.Put, WriteRoute, privileged) })
        {
            await daemon.Denied(method, path, payload, null, adapter.Instance, HttpStatusCode.Unauthorized, ct);
            await daemon.Denied(method, path, payload, daemon.Token, null, HttpStatusCode.Conflict, ct);
            await daemon.Denied(method, path, payload, daemon.Token, Guid.NewGuid().ToString("D"), HttpStatusCode.Conflict, ct);
        }
        var injected = new { intent = "update", original_name = Host, expected = original,
            host = new { name = Host, host = original.Host, su_password = SecondSu } };
        await daemon.Denied(HttpMethod.Put, "hosts", injected, daemon.Token, null, HttpStatusCode.UnprocessableEntity, ct);
        Check((await client.ReadHostPrivilege(adapter, Host, ct))!.Privilege == state, "denied management requests had no effect");
    }

    private static bool ContainsSecret(string text) => new[] { Login, Passphrase, FirstSu, SecondSu }
        .Any(value => text.Contains(value, StringComparison.Ordinal));

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
    }

    private static async Task Refused(Func<Task> request, HttpStatusCode? status)
    {
        try { await request(); }
        catch (HttpRequestException error) when (error.StatusCode == status)
        {
            Check(!ContainsSecret(error.ToString()), "management refusal is sanitized");
            return;
        }
        throw new InvalidOperationException($"Expected HTTP refusal {status}.");
    }

    private sealed class Fixture : IDisposable
    {
        internal readonly string Config = TemporaryConfig();
        internal readonly string Token = Guid.NewGuid().ToString("N");
        internal Uri Endpoint { get; }
        private readonly HttpClient http;
        private Process? process;
        private Task<string>? stdout;
        private Task<string>? stderr;

        private Fixture(int port)
        {
            Endpoint = new Uri($"http://127.0.0.1:{port}/");
            http = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
            { BaseAddress = Endpoint };
        }

        private static int FreePort()
        {
            using var listener = new TcpListener(IPAddress.Loopback, 0);
            listener.Start();
            return ((IPEndPoint)listener.LocalEndpoint).Port;
        }

        private static string TemporaryConfig()
        {
            // The daemon canonicalizes its config path. On Darwin /var and /tmp resolve under /private.
            if (!OperatingSystem.IsMacOS()) return Directory.CreateTempSubdirectory("a2s-auth13-win-").FullName;
            return Directory.CreateDirectory(Path.Combine("/private/tmp", $"a2s-auth13-win-{Guid.NewGuid():N}"),
                UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute).FullName;
        }

        internal static async Task<Fixture> Start(string binary, CancellationToken ct, int? port = null)
        {
            Check(Path.IsPathFullyQualified(binary) && File.Exists(binary), "daemon fixture binary must be an existing absolute path");
            var fixture = new Fixture(port ?? FreePort());
            try
            {
                await fixture.Run(binary, ct);
                return fixture;
            }
            catch { fixture.Dispose(); throw; }
        }

        private async Task Run(string binary, CancellationToken ct)
        {
            string scoped = Guid.NewGuid().ToString("N");
            File.WriteAllText(Path.Combine(Config, "daemon.token"), Token);
            File.WriteAllText(Path.Combine(Config, "scoped.token"), scoped);
            File.WriteAllText(Path.Combine(Config, "daemon_tokens.toml"),
                $"[[tokens]]\nname = \"auth13-fixture\"\ntoken = \"{scoped}\"\n[tokens.scope]\nallowed_hosts = [\"{Host}\"]\n");
            var start = new ProcessStartInfo(binary)
            { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true, CreateNoWindow = true };
            foreach (string key in start.Environment.Keys.Where(key => key.StartsWith("AGENT2SSH_", StringComparison.OrdinalIgnoreCase)).ToArray())
                start.Environment.Remove(key);
            start.Environment["AGENT2SSH_CONFIG_DIR"] = Config;
            start.Environment["AGENT2SSH_DAEMON_ADDR"] = Endpoint.Authority;
            start.Environment["AGENT2SSH_LOG"] = "warn";
            start.Environment["AGENT2SSH_AUTO_UNLOCK"] = "0";
            start.Environment["AGENT2SSH_MASTER_PASSWORD"] = "auth13-windows-synthetic-master";
            process = Process.Start(start) ?? throw new InvalidOperationException("Cannot launch the test daemon.");
            stdout = process.StandardOutput.ReadToEndAsync();
            stderr = process.StandardError.ReadToEndAsync();
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
            deadline.CancelAfter(TimeSpan.FromSeconds(20));
            while (!process.HasExited)
            {
                try
                {
                    var health = await http.GetFromJsonAsync<JsonElement>("health", deadline.Token);
                    Check(health.GetProperty("pid").GetInt32() == process.Id, "loopback port belongs to the fixture process");
                    return;
                }
                catch (HttpRequestException error) when (error.HttpRequestError == HttpRequestError.ConnectionError) { }
                await Task.Delay(40, deadline.Token);
            }
            throw new InvalidOperationException($"Test daemon exited early with status {process.ExitCode}.");
        }

        internal Task<DaemonClient> Connect(CancellationToken ct, string tokenFile = "daemon.token") =>
            DaemonClient.ConnectDiscoveredLocal(Endpoint, JsonSerializer.SerializeToElement(new
            {
                record = new { pid = process!.Id },
                config_dir = Config,
                token_path = Path.Combine(Config, tokenFile)
            }), "0.7.0", ct);

        internal async Task<string> ReadInventory(CancellationToken ct)
        {
            using var request = new HttpRequestMessage(HttpMethod.Get, "hosts");
            request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", Token);
            using var response = await http.SendAsync(request, ct);
            response.EnsureSuccessStatusCode();
            return await response.Content.ReadAsStringAsync(ct);
        }

        internal async Task Denied(HttpMethod method, string path, object payload, string? token, string? instance,
            HttpStatusCode expected, CancellationToken ct)
        {
            using var request = new HttpRequestMessage(method, path) { Content = JsonContent.Create(payload, options: DaemonClient.ReviewJson) };
            if (token != null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            if (instance != null) request.Headers.Add("X-Agent2SSH-Workflow-Instance", instance);
            using var response = await http.SendAsync(request, ct);
            Check(response.StatusCode == expected, $"{method} {path} returned {(int)response.StatusCode}, expected {(int)expected}");
            string diagnostic = await response.Content.ReadAsStringAsync(ct);
            Check(!ContainsSecret(diagnostic), "daemon refusal has no synthetic payload values");
            if (expected == HttpStatusCode.Conflict)
            {
                using var error = JsonDocument.Parse(diagnostic);
                Check(error.RootElement.GetProperty("code").GetString() == "remote_instance_changed", "instance refusal reason");
            }
        }

        internal void Stop()
        {
            if (process is not { } running) return;
            process = null;
            using (running)
            {
                if (!running.HasExited) running.Kill(entireProcessTree: true);
                Check(running.WaitForExit(5000), "test daemon did not stop");
            }
            Check(!ContainsSecret(stdout!.GetAwaiter().GetResult()) && !ContainsSecret(stderr!.GetAwaiter().GetResult()),
                "daemon process output has no synthetic payload values");
        }

        public void Dispose()
        {
            try { Stop(); }
            finally
            {
                http.Dispose();
                Directory.Delete(Config, recursive: true);
            }
        }
    }
}
