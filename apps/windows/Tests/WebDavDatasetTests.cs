using System.Diagnostics;
using System.Net;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Text.Json;
using System.Text.Json.Nodes;
using Agent2SSHNative;

internal static class WebDavDatasetTests
{
    internal static void Verify()
    {
        var now = DateTimeOffset.UtcNow;
        var target = new DatasetTarget("local", Guid.NewGuid(), "http://127.0.0.1:45870/", "fixture", "V2/Test/head.a2ssh-v2", true);
        var dataset = Guid.NewGuid();
        var obj = new DatasetObject("credential", Guid.NewGuid());
        var owner = new DatasetObject("connection", Guid.NewGuid());
        var keep = new DatasetChoice("keep_local");
        var conflict = new DatasetConflict(Guid.NewGuid(), obj, "SSH login", "credential_changed", [keep, new("use_remote")], [owner]);
        var request = new DatasetPlanRequest("join", target, ["credential", "connection"]);
        var plan = new DatasetPlan(Guid.NewGuid(), "join", target, dataset, ["connection", "credential"], now.AddMinutes(1),
            new(0, 1, 0, 0, 1, 1, 0, 0), [conflict]);
        plan.Check(request);
        var localPoint = new DatasetLocalVersion(Guid.NewGuid(), now, ["connection", "memory"], 2, 1);
        string[] selected = ["connection", "credential"];
        Check(localPoint.RestoreScope(selected).SequenceEqual(["connection"]) &&
            selected.SequenceEqual(["connection", "credential"]), "restore preview preserves sync selections");
        Refuse(() => localPoint.RestoreScope(["group"]), "local restore refuses disjoint scope");
        var operation = Guid.NewGuid();
        var localRoute = new DatasetRoute(target.ServiceInstanceId, target.ServiceInstanceId, "", DatasetModel.Fingerprint("fixture"), "fixture");
        var saved = new DatasetConfig(target, true, true);
        var pending = new DatasetJournalEntry(operation, plan.PlanId, localRoute.ServiceBinding, target.Fingerprint, false);
        var rejoin = new DatasetSettings(true, target.Url, target.Username, target.RemotePath, null, "synthetic", false, false);
        Check(saved.CanRejoin(localRoute, pending, rejoin), "recover pending operation using a verified new passphrase");
        Check(!saved.CanRejoin(localRoute, pending, rejoin with { Password = "http-change" }) &&
              !saved.CanRejoin(localRoute, pending, rejoin with { RemotePath = "other" }) &&
              !saved.CanRejoin(localRoute, pending with { Undo = true }, rejoin) &&
              !saved.CanRejoin(localRoute with { ServiceInstance = Guid.NewGuid() }, pending, rejoin) &&
              !saved.CanRejoin(localRoute, pending with { Service = "other" }, rejoin),
              "pending operation never permits target, login, service, instance or undo changes");
        var apply = plan.Confirm(operation, [new(conflict.ConflictId, keep)], now);
        using var wire = JsonDocument.Parse(JsonSerializer.Serialize(apply, DatasetModel.Json));
        var choice = wire.RootElement.GetProperty("decisions")[0].GetProperty("choice");
        Check(choice.GetProperty("type").GetString() == "keep_local" && !choice.TryGetProperty("target", out _), "choice DTO omits irrelevant association");
        Refuse(() => plan.Confirm(operation, [], now.AddMinutes(2)), "expired preview");
        Refuse(() => plan.Confirm(operation, [new(conflict.ConflictId, new("keep_both"))], now), "unoffered decision");
        Refuse(() => (plan with { Scope = ["credential"] }).Confirm(operation, [new(conflict.ConflictId, keep)], now), "explicit dependency scope");
        Check((plan with { Scope = ["credential"] }).Confirm(operation, [], now).Decisions.Length == 0, "dependency can be deferred");
        Refuse(() => (plan with { ExpectedTarget = target with { RemotePath = target.RemotePath.ToLowerInvariant() } }).Check(request), "different case is a different target");
        Refuse(() => target.Check(Guid.NewGuid()), "wrong service instance");
        Check(target.Fingerprint == (target with { ServiceInstanceId = Guid.NewGuid() }).Fingerprint, "restart preserves stable consent fingerprint");
        Check(target.Fingerprint != (target with { RemotePath = target.RemotePath.ToLowerInvariant() }).Fingerprint, "path case changes invalidate consent");
        Check(DatasetModel.DefaultScope.Contains("credential") && !DatasetModel.DefaultScope.Contains("behavior_setting") && !DatasetModel.ValidScope(["profile", "profile"]), "default credential scope and no duplicates");
        Check(!DatasetModel.Error(new DaemonApiException("fixture-secret-do-not-print", HttpStatusCode.Locked, "locked"))
            .Contains("fixture-secret", StringComparison.Ordinal), "errors use a fixed message");

        var root = Directory.CreateTempSubdirectory("a2s-win-wdv17-model-");
        try
        {
            var profile = new AutoBackupProfile(root.FullName);
            Check(profile.Read() == AutoBackupPreference.Off, "never auto-enable from saved dataset config");
            using (var lease = profile.Lock())
            {
                lease.Save(new(target.Fingerprint, true, AutoBackupPause.None, Dataset: dataset, Scope: request.Scope,
                    DatasetService: DatasetModel.Fingerprint("service")));
                Refuse(() => profile.Lock().Dispose(), "exclusive auto backup preference lock");
            }
            var reopened = new AutoBackupProfile(root.FullName).Read();
            Check(reopened.Dataset == dataset && reopened.Scheduled && reopened.Scope!.SequenceEqual(request.Scope), "V2 consent survives a restart");
            var journal = new DatasetJournal(root.FullName);
            var path = Path.Combine(root.FullName, $"windows-webdav-v2-{DatasetModel.Fingerprint("local")}.json");
            Check(!journal.HasUnresolvedOperation(), "fresh local journal");
            File.WriteAllText(path, JsonSerializer.Serialize(pending));
            Check(journal.Read() == pending && journal.HasUnresolvedOperation(), "exit warns about an unconfirmed operation on disk");
            File.WriteAllText(path, "{");
            Check(journal.HasUnresolvedOperation(), "corrupt journal cannot bypass or crash exit protection");
            File.Delete(path);
            Check(!journal.HasUnresolvedOperation(), "resolved journal clears exit warning");
        }
        finally { root.Delete(recursive: true); }
        Console.WriteLine("PASS WebDAV V2 target, scope, conflicts, expired preview, consent, file lock and redacted errors");
    }

    internal static async Task Live(string daemon, string cli, string python, string fixture)
    {
        Check(Path.IsPathFullyQualified(daemon) && File.Exists(daemon) && File.Exists(cli) && File.Exists(fixture), "provide isolated daemon binary and loopback fixture");
        var root = Directory.CreateDirectory(Path.Combine(OperatingSystem.IsMacOS() ? "/private/tmp" : Path.GetTempPath(),
            "a2s-win-wdv17-live-" + Guid.NewGuid().ToString("N")));
        using var deadline = new CancellationTokenSource(TimeSpan.FromMinutes(2));
        var ct = deadline.Token;
        Process? davProcess = null;
        string isolatedCli = Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        bool installedTestCli = false;
        string? originalConfig = Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR");
        try
        {
            var dav = davProcess = Start(python, root.FullName, ["-u", Path.GetFullPath(fixture), "--v2"]);
            string line = await dav.StandardOutput.ReadLineAsync(ct) ?? "";
            Check(line.StartsWith("READY ", StringComparison.Ordinal) && int.TryParse(line[6..], out _), "loopback WebDAV startup");
            string url = "http://127.0.0.1:" + line[6..] + "/";
            const string remote = "dataset-v2/wdv17/head.a2ssh-v2";
            using var a = await Service.Open(daemon, root, "a", ct);
            using var b = await Service.Open(daemon, root, "b", ct);
            var first = a.Client;
            var other = b.Client;
            var firstRoute = await first.BindLocalDataset(ct);
            var secondRoute = await other.BindLocalDataset(ct);
            Check(await first.DatasetConfigView(firstRoute, ct) == null, "V2 initially unconfigured");
            string passphrase = Guid.NewGuid().ToString("N");
            var settings = new DatasetSettings(true, url, "davuser", remote, "davpass", passphrase, false, false);
            await first.Unlock(true, Guid.NewGuid().ToString("N"), ct);
            string bMaster = Guid.NewGuid().ToString("N");
            await other.Unlock(true, bMaster, ct);
            var targetA = (await first.SaveDataset(firstRoute, settings, ct)).ExpectedTarget;
            var targetB = (await other.SaveDataset(secondRoute, settings, ct)).ExpectedTarget;
            string[] scope = DatasetModel.DefaultScope;
            const string host = "wdv17-portable";
            var record = await first.SaveHost(null, new(host, "192.0.2.88", User: "fixture"), Guid.NewGuid().ToString("N"), null, ct);
            var aJournal = new DatasetJournal(a.Config);
            var bJournal = new DatasetJournal(b.Config);

            var join = await first.PlanDataset(firstRoute, new("join", targetA, scope), ct);
            Check(join.Changes.Published > 0 && join.Changes.NeedsCredentials == 0, "first scoped plan includes protected materials");
            var published = await LoseApplyReply(first, firstRoute, targetA,
                join.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), aJournal, python, fixture, a, ct);
            Check(published.Status == "completed" && published.Remote.Status == "verified_head", "first join published verified head: " + published.Display);
            Check((await aJournal.Lookup(first, firstRoute, targetA, published.OperationId, ct)).Remote == published.Remote, "readback matches submitted operation");
            var localHistory = await first.LocalDatasetHistory(firstRoute, targetA, ct);
            Check(localHistory.Limit == 20 && localHistory.Backups.Single().Connections == 1, "local automatic history");
            var localVersion = localHistory.Backups.Single();
            var localPlan = await first.PlanDataset(firstRoute, new("restore_merge", targetA,
                localVersion.Scope, DownloadId: localVersion.DownloadId), ct);
            Check(localPlan.Changes.Published == 0, "local history previews do not publish");
            Check((await first.LocalDatasetHistory(firstRoute, targetA, ct, 7)).Limit == 7, "saved local retention");
            var inbound = await other.PlanDataset(secondRoute, new("join", targetB, scope), ct);
            var received = await bJournal.Apply(other, secondRoute, targetB, inbound.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(received.Status == "completed" && received.Applied && inbound.DatasetId == join.DatasetId, "independent second vault received the dataset: " + received.Display);
            Check((await other.ReadDatasetStatus(secondRoute, ct)).DatasetId == join.DatasetId, "second device identifies the saved dataset");
            Check((await other.HostContextRead(host, ct)).Host == host &&
                (await other.HostContextList([host], ct)).Hosts.Single().Host == host,
                "instance-bound desktop context reads newly imported AI-disabled connection");
            var noop = await other.PlanDataset(secondRoute, new("sync", targetB, scope, join.DatasetId), ct);
            Check(!noop.Changes.HasChanges, "no data changes schedule no apply or PUT");
            var unchanged = await bJournal.Apply(other, secondRoute, targetB, noop.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(unchanged.SyncEffect == "unchanged" && unchanged.Remote.Status == "not_required", "manual no-op did not publish");
            Console.WriteLine("PASS real WinUI C# client joined two independent synthetic vaults, no-op, lost reply and operation lookup");

            var backupPlan = await first.PlanDataset(firstRoute, new("create_backup", targetA, scope, join.DatasetId), ct);
            var backup = await aJournal.Apply(first, firstRoute, targetA, backupPlan.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(backup.Status == "completed" && backup.Remote.BackupId.HasValue, "created authenticated independent backup");
            var history = await other.ListDatasetBackups(secondRoute, ct);
            Check(history.Backups.Any(row => row.BackupId == backup.Remote.BackupId && row.CreatedAt.Year > 2020), "verified backup history");
            var downloaded = await other.DownloadDataset(secondRoute, new(targetB, backup.Remote.BackupId), ct);
            var restore = await other.PlanDataset(secondRoute, new("restore_merge", targetB, scope, downloaded.DatasetId, downloaded.DownloadId), ct);
            var restored = await bJournal.Apply(other, secondRoute, targetB, restore.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(restored.Terminal && restored.Remote.Status == "not_required", "specified download restore did not modify cloud head");

            await File.WriteAllTextAsync(Path.Combine(a.Config, "remotes.toml"), $"""
                [[remotes]]
                alias = "allowed"
                url = "{b.Address}"
                token = "{b.Token}"
                [[remotes]]
                alias = "limited"
                url = "{b.Address}"
                token = "{b.Token}"
                [remotes.scope]
                allowed_hosts = ["{host}"]
                """, ct);
            if (!string.Equals(Path.GetFullPath(cli), isolatedCli, StringComparison.OrdinalIgnoreCase))
            {
                Directory.CreateDirectory(Path.GetDirectoryName(isolatedCli)!);
                File.Copy(cli, isolatedCli, overwrite: false);
                installedTestCli = true;
                if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(isolatedCli, File.GetUnixFileMode(cli));
            }
            Environment.SetEnvironmentVariable("AGENT2SSH_CONFIG_DIR", a.Config);
            var peer = DaemonClient.BindRegisteredDataset(await first.BindRegisteredManagement("allowed", ct));
            Check(peer.LocalInstance == firstRoute.LocalInstance && peer.ServiceInstance == secondRoute.ServiceInstance, "peer instance and broker header remain distinct");
            Check((await first.DatasetConfigView(peer, ct))?.ExpectedTarget == targetB, "registered service returns its own original target");
            Check((await first.ListDatasetBackups(peer, ct)).Backups.Any(row => row.BackupId == backup.Remote.BackupId), "registered history goes through selected peer");
            var limited = await first.BindRegisteredManagement("limited", ct);
            Refuse(() => DaemonClient.BindRegisteredDataset(limited), "limited service must refuse V2");
            await RefuseAsync(() => first.SaveDataset(peer, settings, ct), "registered service must refuse writing configuration");

            // A new incoming commit makes a local application eligible for exact undo.
            using (var watch = CancellationTokenSource.CreateLinkedTokenSource(ct))
            {
                var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                var changed = new TaskCompletionSource<DaemonEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
                var stream = first.FollowEvents(evt =>
                {
                    if (evt.EventType == "stream_connected") ready.TrySetResult();
                    if (evt.EventType == "webdav_local_changed") changed.TrySetResult(evt);
                }, watch.Token);
                try
                {
                    await ready.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                    await first.SaveHost(record, record with { Tags = ["updated"] }, null, null, ct);
                    var schedule = new AutoBackupSchedule(TimeProvider.System);
                    schedule.Configure(true);
                    schedule.NoteLocalChange(await changed.Task.WaitAsync(TimeSpan.FromSeconds(5), ct),
                        new AutoBackupPreference("local", true, AutoBackupPause.None, Dataset: join.DatasetId, Scope: ["connection"]));
                    Check(schedule.Queued && schedule.Take() == null, "host edit queued via the real daemon stream");
                    await Task.Delay(TimeSpan.FromMilliseconds(2100), ct);
                    Check(schedule.Take() != null && !schedule.Queued, "single debounced sync");
                }
                finally
                {
                    watch.Cancel();
                    try { await stream; } catch (OperationCanceledException) when (watch.IsCancellationRequested) { }
                }
            }
            var edit = await first.PlanDataset(firstRoute, new("sync", targetA, scope, join.DatasetId), ct);
            var edited = await aJournal.Apply(first, firstRoute, targetA, edit.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(edited.Terminal && edited.Remote.Status == "verified_head", "new remote commit published");
            var receive = await first.PlanDataset(peer, new("sync", targetB, scope, join.DatasetId), ct);
            var remoteJournal = new DatasetJournal(a.Config, "allowed");
            var headReceived = await remoteJournal.Apply(first, peer, targetB, receive.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct);
            Check(headReceived.Applied, "registered service applies using peer target");
            var undoId = headReceived.OperationId;
            Check(remoteJournal.LastApplied(peer, targetB) == undoId, "persisted latest local apply points to original operation");
            Check((await remoteJournal.Undo(first, peer, targetB, undoId, ct, retry: false)).Undone, "undo at registered peer");
            Check((await first.UndoDataset(peer, new(targetB, undoId), () => { }, ct)).Undone, "same undo ID replays at peer");
            Check(remoteJournal.LastApplied(peer, targetB) == null, "undo clears our latest application bookmark");
            Console.WriteLine("PASS real WinUI C# client backup listing, specified restore, registered scope/refusal and idempotent undo");

            var rollback = await first.PlanDataset(firstRoute,
                new("restore_merge", targetA, localVersion.Scope, DownloadId: localVersion.DownloadId), ct);
            var restoreChoices = rollback.Conflicts.Where(row => row.Decisions.Any(choice => choice.Type == "use_remote"))
                .Select(row => new DatasetDecision(row.ConflictId, row.Decisions.First(choice => choice.Type == "use_remote"))).ToArray();
            var localReceipt = await aJournal.Apply(first, firstRoute, targetA,
                rollback.Confirm(Guid.NewGuid(), restoreChoices, DateTimeOffset.UtcNow), ct);
            Check(localReceipt.Applied && localReceipt.Remote.Status == "not_required", "applied pre-sync history locally");
            Check((await aJournal.Undo(first, firstRoute, targetA, localReceipt.OperationId, ct, retry: false)).Undone,
                "local history restore can itself be undone");
            Console.WriteLine("PASS Windows client local history, retention, restore and undo");

            var stalePlan = await first.PlanDataset(firstRoute, new("sync", targetA, scope, join.DatasetId), ct);
            await first.SaveHost(null, new("wdv17-stale-preview", "192.0.2.94", User: "fixture"), null, null, ct);
            await RefuseCodeAsync(() => aJournal.Apply(first, firstRoute, targetA,
                stalePlan.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow), ct), "plan_stale");
            Check(aJournal.Read() == null, "definitive stale plan refusal cleared pending operation");
            var original = await other.ReadDatasetStatus(secondRoute, ct);
            await b.Restart(daemon, bMaster, ct);
            var after = await b.Client.BindLocalDataset(ct);
            Check(after.ServiceInstance != secondRoute.ServiceInstance, "daemon restart changed instance");
            var targetAfter = (await b.Client.DatasetConfigView(after, ct))!.ExpectedTarget;
            Check(targetAfter.Fingerprint == targetB.Fingerprint && (await b.Client.ReadDatasetStatus(after, ct)).DatasetId == original.DatasetId,
                "restart reloads same target and dataset");
            await RefuseAsync(() => first.DatasetConfigView(peer, ct), "old registered instance cannot read replacement");
            if (OperatingSystem.IsWindows())
            {
                // Deny a second process a share-write/delete open on the UI's pending journal lock.
                string lockPath = Path.Combine(a.Config, $"windows-webdav-v2-{DatasetModel.Fingerprint("local")}.json.lock");
                using var occupied = new FileStream(lockPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
                await RefuseAsync(() => aJournal.Lookup(first, firstRoute, targetA, published.OperationId, ct), "occupied journal blocked lookup");
            }
            Console.WriteLine("PASS restart binding, stale registered instance and persisted dataset identity");
        }
        finally
        {
            Environment.SetEnvironmentVariable("AGENT2SSH_CONFIG_DIR", originalConfig);
            if (installedTestCli) File.Delete(isolatedCli);
            if (davProcess != null) { Stop(davProcess); davProcess.Dispose(); }
            root.Delete(recursive: true);
        }
    }

    private static async Task<DatasetReceipt> LoseApplyReply(DaemonClient first, DatasetRoute route, DatasetTarget target,
        DatasetApply apply, DatasetJournal journal, string python, string fixture, Service service, CancellationToken ct)
    {
        using var listenPort = new TcpListener(IPAddress.Loopback, 0);
        using var controlPort = new TcpListener(IPAddress.Loopback, 0);
        listenPort.Start();
        controlPort.Start();
        string port = ((IPEndPoint)listenPort.LocalEndpoint).Port.ToString();
        string control = ((IPEndPoint)controlPort.LocalEndpoint).Port.ToString();
        listenPort.Stop();
        controlPort.Stop();
        using var relay = Start(python, service.Config, ["-u", Path.Combine(Path.GetDirectoryName(Path.GetFullPath(fixture))!, "fixture-proxy.py"),
            "--listen", port, "--control", control, "--upstream", service.Address.Authority]);
        try
        {
            Check((await relay.StandardOutput.ReadLineAsync(ct))?.StartsWith("fixture-proxy ready", StringComparison.Ordinal) == true, "loopback relay started");
            using var ctl = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = new Uri($"http://127.0.0.1:{control}/") };
            var rules = new Dictionary<string, object> { ["/webdav/v2/apply"] = new { mode = "drop", times = 1, exact = true, method = "POST" } };
            using var body = new StringContent(JsonSerializer.Serialize(new { op = "set", rules }), System.Text.Encoding.UTF8, "application/json");
            using var rule = await ctl.PostAsync("set", body, ct);
            rule.EnsureSuccessStatusCode();
            using var via = await DaemonClient.ConnectDiscoveredLocal(new($"http://127.0.0.1:{port}/"), JsonSerializer.SerializeToElement(new
            { record = new { pid = first.Pid }, config_dir = service.Config, token_path = Path.Combine(service.Config, "daemon.token") }), "0.7.0", ct);
            bool lost = false;
            try { await journal.Apply(via, route, target, apply, ct); }
            catch (ManagementResultUnknownException) { lost = true; }
            Check(lost && new DatasetJournal(service.Config).Read()?.OperationId == apply.OperationId, "lost reply left durable original ID");
            await RefuseAsync(() => journal.Lookup(first, route, target with { RemotePath = "different/head.a2ssh-v2" }, apply.OperationId, ct),
                "readback cannot use a different target");
            var receipt = await journal.Lookup(via, route, target, apply.OperationId, ct);
            var trace = await ctl.GetFromJsonAsync<JsonElement>("stats", ct);
            Check(journal.Read() == null && trace.GetProperty("requests").EnumerateArray().Count(row =>
                row.GetProperty("path").GetString() == "/webdav/v2/apply") == 1, "exact receipt readback without retransmission");
            return receipt;
        }
        finally { Stop(relay); }
    }

    private static Process Start(string command, string directory, string[] args, string? address = null)
    {
        var options = new ProcessStartInfo(command) { WorkingDirectory = directory, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (var arg in args) options.ArgumentList.Add(arg);
        foreach (var inherited in options.Environment.Keys.Where(key => key.StartsWith("AGENT2SSH_", StringComparison.OrdinalIgnoreCase)).ToArray())
            options.Environment.Remove(inherited);
        foreach (var key in new[] { "HOME", "APPDATA", "LOCALAPPDATA", "USERPROFILE" }) options.Environment[key] = directory;
        if (address != null)
        {
            options.Environment["AGENT2SSH_CONFIG_DIR"] = directory;
            options.Environment["AGENT2SSH_DAEMON_ADDR"] = address;
            options.Environment["AGENT2SSH_ALLOW_HTTP_WEBDAV"] = "1";
            options.Environment["AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN"] = "1";
            options.Environment["AGENT2SSH_AUTO_UNLOCK"] = "0";
            options.Environment["AGENT2SSH_SECRETS_BACKEND"] = "encrypted";
            options.Environment["NO_PROXY"] = "127.0.0.1";
        }
        return Process.Start(options) ?? throw new InvalidOperationException("fixture could not start");
    }

    private static void Stop(Process process)
    {
        if (!process.HasExited) process.Kill(entireProcessTree: true);
        Check(process.WaitForExit(5000), "fixture did not stop");
    }

    private sealed class Service(string config, Uri address, string token) : IDisposable
    {
        private Process? process;
        private DaemonClient? client;
        internal string Config => config;
        internal string Token => token;
        internal Uri Address => address;
        internal DaemonClient Client => client!;

        internal static async Task<Service> Open(string daemon, DirectoryInfo parent, string name, CancellationToken ct)
        {
            var config = parent.CreateSubdirectory(name).FullName;
            string token = Guid.NewGuid().ToString("N");
            await File.WriteAllTextAsync(Path.Combine(config, "daemon.token"), token, ct);
            using var listen = new TcpListener(IPAddress.Loopback, 0);
            listen.Start();
            var address = new Uri($"http://{listen.LocalEndpoint}/");
            listen.Stop();
            var service = new Service(config, address, token);
            try { await service.Launch(daemon, ct); return service; }
            catch { service.Dispose(); throw; }
        }

        internal async Task Restart(string daemon, string master, CancellationToken ct)
        {
            using var http = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = address };
            using var shutdown = new HttpRequestMessage(HttpMethod.Post, "shutdown")
            { Content = JsonContent.Create(new { expect_pid = process!.Id }) };
            shutdown.Headers.Authorization = new("Bearer", token);
            using var reply = await http.SendAsync(shutdown, ct);
            reply.EnsureSuccessStatusCode();
            await process!.WaitForExitAsync(ct);
            Dispose();
            await Launch(daemon, ct);
            await Client.Unlock(false, master, ct);
        }

        private async Task Launch(string daemon, CancellationToken ct)
        {
            process = Start(daemon, config, [], address.Authority);
            var stderr = process.StandardError.ReadToEndAsync();
            _ = process.StandardOutput.ReadToEndAsync();
            using var probe = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = address };
            while (!process.HasExited)
            {
                try
                {
                    var health = await probe.GetFromJsonAsync<JsonElement>("health", ct);
                    Check(health.GetProperty("pid").GetInt32() == process.Id, "isolated daemon identity");
                    client = await DaemonClient.ConnectDiscoveredLocal(address, JsonSerializer.SerializeToElement(new
                    { record = new { pid = process.Id }, config_dir = config, token_path = Path.Combine(config, "daemon.token") }), "0.7.0", ct);
                    return;
                }
                catch (HttpRequestException error) when (error.HttpRequestError == HttpRequestError.ConnectionError) { }
                await Task.Delay(40, ct);
            }
            throw new InvalidOperationException($"isolated daemon exited with {process.ExitCode}: {await stderr}");
        }

        public void Dispose()
        {
            client?.Dispose();
            client = null;
            if (process == null) return;
            Stop(process);
            process.Dispose();
            process = null;
        }
    }

    private static void Refuse(Action action, string reason)
    {
        try { action(); }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or IOException or InvalidDataException or HttpRequestException) { return; }
        throw new InvalidOperationException("Expected refusal: " + reason);
    }

    private static async Task RefuseCodeAsync(Func<Task> action, string code)
    {
        try { await action(); }
        catch (DaemonApiException error) when (error.Code == code) { return; }
        throw new InvalidOperationException("Expected daemon error: " + code);
    }

    private static async Task RefuseAsync(Func<Task> action, string reason)
    {
        try { await action(); }
        catch (Exception error) when (error is ArgumentException or InvalidOperationException or IOException or InvalidDataException or HttpRequestException) { return; }
        throw new InvalidOperationException("Expected refusal: " + reason);
    }

    private static void Check(bool condition, string reason)
    {
        if (!condition) throw new InvalidOperationException("WDV-17: " + reason);
    }
}
