using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text.Json;
using Agent2SSHNative;

internal static class HostContextLiveTests
{
    internal static async Task Verify(string binary, bool nativeWindows = false)
    {
        Check(!nativeWindows || OperatingSystem.IsWindows(), "HM-17 requires native Windows");
        Check(Path.IsPathFullyQualified(binary) && File.Exists(binary), "specify the isolated daemon executable");
        using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(45));
        var ct = deadline.Token;
        string path = OperatingSystem.IsMacOS() ? "/private/tmp" : Path.GetTempPath();
        string config = Directory.CreateDirectory(Path.Combine(path, $"hm11-live-{Guid.NewGuid():N}")).FullName;
        const string alias = "hm11-live-primary";
        const string jumpAlias = "hm11-live-jump";
        const string draft = "中文 Markdown\n\n- 第一行\n- 第二行";
        const string id = "hm11-live-memory";
        var host = new HostEntry(alias, "192.0.2.41", User: "synthetic", AiAllowed: true);
        var jump = new HostEntry(jumpAlias, "192.0.2.42", User: "synthetic", AiAllowed: true);
        string token = Guid.NewGuid().ToString("N");
        string scopedToken = Guid.NewGuid().ToString("N");
        var tokenFile = Path.Combine(config, "daemon.token");
        await File.WriteAllTextAsync(tokenFile, token, ct);
        await File.WriteAllTextAsync(Path.Combine(config, "scoped.token"), scopedToken, ct);
        await File.WriteAllTextAsync(Path.Combine(config, "daemon_tokens.toml"),
            $"[[tokens]]\nname = \"hm11-fixture\"\ntoken = \"{scopedToken}\"\n[tokens.scope]\nallowed_hosts = [\"{jumpAlias}\"]\n", ct);

        async Task Run(Func<Uri, int, Guid, Task> test, string? configPath = null)
        {
            using var server = new TcpListener(IPAddress.Loopback, 0);
            server.Start();
            var address = new Uri($"http://127.0.0.1:{((IPEndPoint)server.LocalEndpoint).Port}/");
            server.Stop();
            var start = new ProcessStartInfo(binary)
            { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true };
            foreach (var key in start.Environment.Keys.Where(x => x.StartsWith("AGENT2SSH_", StringComparison.OrdinalIgnoreCase)).ToArray())
                start.Environment.Remove(key);
            start.Environment["AGENT2SSH_CONFIG_DIR"] = configPath ?? config;
            start.Environment["AGENT2SSH_DAEMON_ADDR"] = address.Authority;
            start.Environment["AGENT2SSH_AUTO_UNLOCK"] = "0";
            start.Environment["AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN"] = "1";
            using var process = Process.Start(start) ?? throw new InvalidOperationException("could not launch isolated daemon");
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            using var probe = new HttpClient(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false }) { BaseAddress = address };
            try
            {
                Guid instance = Guid.Empty;
                while (!process.HasExited)
                {
                    try
                    {
                        var health = await probe.GetFromJsonAsync<JsonElement>("health", ct);
                        Check(health.GetProperty("pid").GetInt32() == process.Id, "unexpected service on fixture port");
                        if (nativeWindows)
                        {
                            string servedConfig = health.GetProperty("config_dir").GetString()!;
                            if (servedConfig.StartsWith(@"\\?\", StringComparison.Ordinal)) servedConfig = servedConfig[4..];
                            Check(StringComparer.OrdinalIgnoreCase.Equals(Path.GetFullPath(servedConfig), config),
                                "health identifies the isolated config");
                            instance = health.GetProperty("instance_id").GetGuid();
                            Check(instance != Guid.Empty, "health identifies the isolated daemon instance");
                        }
                        break;
                    }
                    catch (HttpRequestException ex) when (ex.HttpRequestError == HttpRequestError.ConnectionError) { }
                    await Task.Delay(30, ct);
                }
                if (process.HasExited)
                    throw new InvalidOperationException($"isolated daemon exited with {process.ExitCode}: {await stderr}");
                await test(address, process.Id, instance);
                using var shutdown = new HttpRequestMessage(HttpMethod.Post, "shutdown")
                { Content = JsonContent.Create(new { expect_pid = process.Id }) };
                shutdown.Headers.Authorization = new("Bearer", token);
                using var response = await probe.SendAsync(shutdown, ct);
                response.EnsureSuccessStatusCode();
                await process.WaitForExitAsync(ct);
            }
            finally
            {
                if (!process.HasExited) process.Kill(entireProcessTree: true);
                Check(process.WaitForExit(5000), "isolated daemon did not stop");
                await Task.WhenAll(stdout, stderr);
            }
        }

        Task<DaemonClient> Connect(Uri address, int pid, string file = "daemon.token") =>
            DaemonClient.ConnectDiscoveredLocal(address, JsonSerializer.SerializeToElement(new
            { record = new { pid }, config_dir = config, token_path = Path.Combine(config, file) }), "0.7.0", ct);

        string configCase = Path.Combine(path, Path.GetFileName(config).ToUpperInvariant());
        string? entryId = null, activeBinding = null, savedRevision = null;
        Guid? originalInstance = null;
        int? originalPid = null;
        try
        {
            await Run(async (address, pid, instance) =>
            {
                using var client = await Connect(address, pid);
                Check(client.HasHostContext(DaemonClient.HostContextCapability) &&
                    client.HasHostContext(DaemonClient.HostMemoryCapability), "both capabilities advertised");
                if (nativeWindows)
                {
                    originalInstance = instance;
                    originalPid = pid;
                    Check(Directory.Exists(configCase) && File.Exists(Path.Combine(configCase, "daemon.token")),
                        "fixture requires case-insensitive access to the same Windows folder");
                }
                var saved = await client.SaveHost(null, host, null, null, ct);
                await client.SaveHost(null, jump, null, null, ct);
                var initial = await client.HostContextRead(alias, ct);
                var patch = await client.HostContextUpdate(alias, initial.Binding, initial.Profile!.Revision,
                    "hm11-profile-edit", "available", null, ct);
                Check(patch.Profile.Sudo == "available" && patch.Profile.Su == "unknown", "partial status patch");
                var created = await client.HostMemoryWrite(alias, initial.Binding, "create", id, null, "中文条目", draft,
                    "运维", ["部署"], null, ct);
                entryId = created.EntryId;
                var summary = await client.HostContextList([alias], ct);
                Check(summary.Hosts.Single() is { Host: alias, Profile.Sudo: "available", Memory.Count: 1 },
                    "one filtered summary batch reports both profile state and active memory count");
                var result = await client.HostMemoryQuery(alias, initial.Binding, "第二行", ["部署"], false, null, ct);
                Check(result.Entries.Single().EntryId == entryId, "actual search and tag filter");
                var original = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                Check(original.Body == draft, "multiline Unicode");

                var pin = await client.HostMemoryPin(alias, initial.Binding, original, "hm11-pin", true, ct);
                var fixedEntry = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                Check(fixedEntry.Pinned && pin.Revision == fixedEntry.Revision, "desktop-only pin");
                await Expect(client.HostMemoryWrite(alias, initial.Binding, "archive", "hm11-pinned-archive", fixedEntry,
                    null, null, null, null, null, ct), "pinned_entry");
                await client.HostMemoryPin(alias, initial.Binding, fixedEntry, "hm11-unpin", false, ct);
                var open = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                var replaced = await client.HostMemoryWrite(alias, initial.Binding, "replace", "hm11-replace", open,
                    "修改后", "修改后正文", null, [], null, ct);
                var winning = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                await Expect(client.HostMemoryWrite(alias, initial.Binding, "replace", "hm11-stale", open,
                    "本地草稿", draft, null, null, null, ct), "revision_conflict", replaced.Revision);
                await client.HostMemoryWrite(alias, initial.Binding, "archive", "hm11-archive", winning,
                    null, null, null, null, null, ct);
                Check((await client.HostMemoryQuery(alias, initial.Binding, "", [], false, null, ct)).Entries.Length == 0,
                    "archived entry hidden from ordinary search");
                Check((await client.HostContextList([alias], ct)).Hosts.Single().Memory?.Count == 0,
                    "archive refresh reports actual zero in the batch");
                var archived = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                var restore = await client.HostMemoryWrite(alias, initial.Binding, "restore", "hm11-restore", archived,
                    null, null, null, null, original.Revision, ct);
                savedRevision = restore.Revision;
                Check((await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct)).Body == draft,
                    "restore returns the original body");
                if (nativeWindows)
                {
                    var statePath = Path.Combine(configCase, "host_context", "memory-v1.json");
                    byte[] before = File.ReadAllBytes(statePath);
                    var replace = await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct);
                    Task<HostContextReceipt> SaveHeldEntry() => client.HostMemoryWrite(alias, initial.Binding,
                        "replace", "hm17-windows-sharing-violation", replace, "占用后恢复", draft, "运维", ["部署"], null, ct);

                    // Keep read/write sharing and deny deletion, including atomic replacement,
                    // the way another Windows reader can hold a JSON file open.
                    using (File.Open(statePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                    {
                        await Expect(SaveHeldEntry(), "result_unknown");
                        await Expect(client.HostContextReceiptLookup(alias, "memory_write",
                            "hm17-windows-sharing-violation", ct), "result_unknown");
                        Check(File.ReadAllBytes(statePath).SequenceEqual(before), "locked write left the complete previous file");
                        Check((await client.HostMemoryRead(alias, initial.Binding, entryId!, null, ct)).Revision == savedRevision,
                            "locked write did not publish a revision");
                    }

                    var retried = await SaveHeldEntry();
                    Check(retried.Revision != savedRevision && (await SaveHeldEntry()) == retried,
                        "same request succeeds once when the destination is released");
                    savedRevision = retried.Revision;
                    Console.WriteLine("PASS HM-17 Windows destination sharing violation, old revision and one retry");
                }
                var history = await client.HostMemoryVersions(alias, initial.Binding, entryId!, null, ct, 2);
                Check(history.Revisions.Length == 2 && history.NextCursor != null, "live history paging");
                Check(await client.HostContextReceiptLookup(alias, "memory_write", id, ct) == created,
                    "read-only lookup returns the original receipt");
                using var scoped = await Connect(address, pid, "scoped.token");
                await Expect(scoped.HostContextList([alias, jumpAlias], ct), "forbidden");
                await Expect(scoped.HostContextRead(alias, ct), "forbidden");

                await client.SaveHost(saved, saved with { JumpHost = jumpAlias }, null, null, ct);
                await Expect(client.HostContextRead(alias, ct), "binding_suspended");
                var reviewed = await client.HostContextReviewRoute(alias, ct);
                Check(reviewed.Route.Profiles.Select(profile => profile.Name).SequenceEqual([alias, jumpAlias]),
                    "full target and jump chain offered for review");
                await Expect(client.HostContextRead(alias, ct), "binding_suspended");
                await client.HostContextConfirmRoute(reviewed, ct);
                activeBinding = (await client.HostContextRead(alias, ct)).Binding;
                Check(activeBinding != initial.Binding, "confirmation provides a new binding generation");
            });

            await Run(async (address, pid, instance) =>
            {
                using var client = await Connect(address, pid);
                if (nativeWindows)
                {
                    Check(instance != originalInstance, "restart changed service instance");
                    Console.WriteLine($"HM-17 daemon PID {originalPid} -> {pid}, instance {originalInstance} -> {instance}");
                }
                var info = await client.HostContextRead(alias, ct);
                Check(info.Binding == activeBinding, "connection binding survives restart");
                var entry = await client.HostMemoryRead(alias, info.Binding, entryId!, null, ct);
                Check(entry.Revision == savedRevision && entry.Body == draft, "memory data survives restart");
                await Expect(client.HostContextReceiptLookup(alias, "memory_write", id, ct), "result_unknown");
            }, nativeWindows ? configCase : null);
            if (nativeWindows) Console.WriteLine("PASS HM-17 Windows case-varied config path and service restart");
        }
        finally { Directory.Delete(config, true); }

        Console.WriteLine("PASS HM-11 live daemon adapter on loopback, authorization, route review and restart");
    }

    private static async Task Expect(Task task, string code, string? revision = null)
    {
        try { await task; }
        catch (HostContextApiException error) when (error.Error.Code == code && error.Error.CurrentRevision == revision) { return; }
        throw new InvalidOperationException($"expected {code}");
    }

    private static void Check(bool value, string message)
    {
        if (!value) throw new InvalidOperationException(message);
    }
}
