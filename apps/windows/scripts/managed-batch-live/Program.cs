using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using Agent2SSHNative;

internal static class Program
{
    private static readonly List<string> Failures = new();
    private static readonly List<string> Checks = new();
    private static readonly List<string> Metrics = new();

    private static void Check(bool condition, string name)
    {
        Checks.Add((condition ? "PASS " : "FAIL ") + name);
        if (condition) Console.WriteLine("PASS " + name);
        else { Console.WriteLine("FAIL " + name); Failures.Add(name); }
    }

    private static void Info(string text)
    {
        Metrics.Add(text);
        Console.WriteLine("INFO " + text);
    }

    private static string NewToken() => Guid.NewGuid().ToString("N")[..8];

    private static string Sha256File(string path)
    {
        using var stream = File.OpenRead(path);
        return Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
    }

    private static void WritePayload(string path, int size, int seed)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        byte[] bytes = new byte[size];
        if (size > 0) new Random(seed).NextBytes(bytes);
        File.WriteAllBytes(path, bytes);
    }

    private static string Local(string root, string relative) =>
        ManagedFilePlanner.JoinRelative(false, root, relative);

    private static async Task WaitUntil(Func<bool> condition, int timeoutMs, string label)
    {
        var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!condition())
        {
            if (DateTime.UtcNow > deadline) throw new TimeoutException(label);
            await Task.Delay(30);
        }
    }

    // ── Live host adapters (same contracts as WindowManagedBatchHost / PlannerApi) ──

    private sealed class LivePlannerApi(DaemonClient client, Guid revision) : IManagedFilePlannerApi
    {
        internal int VerifyCalls;

        public bool Supports(string capability) => client.Supports(capability);

        public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid expected, CancellationToken ct)
        {
            if (expected != revision) throw new DaemonInstanceChangedException();
            VerifyCalls++;
            await client.VerifySharedHostRoutes(routes, ct);
        }

        public async Task<TerminalFileListing> ListRemoteDirectoryAsync(string host, string path, Guid expected,
            CancellationToken ct)
        {
            if (expected != revision) throw new DaemonInstanceChangedException();
            return await client.ListRemoteTerminalFiles(host, path, ct);
        }
        public Task<TerminalFileListing> ListRemoteDirectoryAsync(SharedHostRoute route, string path, Guid expected,
            CancellationToken ct) => expected == revision
            ? client.ListRemoteTerminalFiles(route.Host.Name, path, ct, route.Expectation)
            : throw new DaemonInstanceChangedException();

        public Task<string> FingerprintAsync(SharedHostRoute route, string path, Guid expected,
            CancellationToken ct) => expected == revision ? client.ManagedRemoteFingerprint(route, path, ct)
            : throw new DaemonInstanceChangedException();
    }


    private static async Task<ManagedFileBatchPlan> ReviewedPlan(IManagedFilePlannerApi api,
        ManagedFileBatchSource source, ManagedFileEndpoint destination, string directory, CancellationToken ct)
    {
        var preview = await ManagedFilePlanner.BuildAsync(api, source, destination, directory, ct);
        return await ManagedFilePlanner.ConfirmAsync(api, preview, new Dictionary<int, ManagedConflictChoice>(), ct);
    }

    private static async Task<ManagedFileBatchPlan> ApproveOverwrite(IManagedFilePlannerApi api,
        ManagedFileBatchPlan preview, string name)
    {
        var conflicts = preview.Preview!.Conflicts;
        int index = Array.FindIndex(conflicts, conflict => conflict.RelativePath == name && conflict.CanReplace);
        if (index < 0) throw new IOException($"Expected a version-bound overwrite for {name}");
        return await ManagedFilePlanner.ConfirmAsync(api, preview,
            new Dictionary<int, ManagedConflictChoice> { [index] = ManagedConflictChoice.Replace }, CancellationToken.None);
    }
    private sealed class LiveBatchHost : IManagedFileBatchHost
    {
        private readonly Func<DaemonClient?> current;
        private readonly DaemonClient client;
        private readonly Guid revision;
        internal int Refreshes;
        internal readonly List<string> RefreshedDirectories = [];
        internal int Changes;
        internal Action? AfterPost;
        internal Func<Task>? BeforeRouteCheck;

        internal LiveBatchHost(DaemonClient client, Func<DaemonClient?> current, Guid revision)
        {
            this.client = client;
            this.current = current;
            this.revision = revision;
        }

        public bool Available => ReferenceEquals(current(), client);

        public bool IsRevisionCurrent(Guid expected) => expected == revision && Available;

        private void Require(Guid expected)
        {
            if (expected != revision || !Available) throw new DaemonInstanceChangedException();
        }

        public async Task VerifyRoutesAsync(SharedHostRoute[] routes, Guid expected, CancellationToken ct)
        {
            Require(expected);
            if (BeforeRouteCheck != null) await BeforeRouteCheck();
            await client.VerifySharedHostRoutes(routes, ct);
            Require(expected);
        }

        public async Task<ManagedTransfer> StartTransferAsync(ManagedTransferRequest request, Guid expected,
            CancellationToken ct)
        {
            Require(expected);
            var transfer = await client.StartManagedTransfer(request, ct);
            AfterPost?.Invoke();
            Require(expected);
            return transfer;
        }

        public async Task<ManagedTransfer> ResumeTransferAsync(Guid id, Guid expected, CancellationToken ct)
        {
            Require(expected);
            var transfer = await client.ResumeTransfer(id, ct);
            AfterPost?.Invoke();
            Require(expected);
            return transfer;
        }

        public async Task<ManagedTransfer> PauseTransferAsync(Guid id, Guid expected, CancellationToken ct)
        {
            Require(expected);
            return await client.PauseTransfer(id, ct);
        }

        public async Task<ManagedTransfer> GetTransferAsync(Guid id, Guid expected, CancellationToken ct)
        {
            Require(expected);
            return await client.TransferStatus(id, ct);
        }

        public async Task CreateDirectoryAsync(ManagedFileEndpoint endpoint, string path, Guid expected,
            CancellationToken ct)
        {
            Require(expected);
            if (endpoint.IsRemote)
            {
                var route = endpoint.Route ?? throw new IOException("缺少目标主机路由。");
                await client.MkdirExclusive(route.Host.Name, path, ct, route.Expectation);
            }
            else
            {
                await Task.Run(() => WindowsTerminalFiles.Change(new TerminalFileRequest("mkdir", path)), ct);
            }
            Require(expected);
        }

        public void RefreshBatchDestination(ManagedFileBatchPlan plan)
        {
            Refreshes++;
            RefreshedDirectories.Add($"{plan.Destination.Title} · {plan.DestinationDirectory}");
        }

        public void OnBatchChanged() => Changes++;
    }

    private sealed class SampleStats
    {
        internal int MaxRunning;
        internal int MaxMoving;
        internal int TwoPlusMovingSamples;
        internal readonly Dictionary<Guid, HashSet<string>> Phases = new();
        internal readonly List<string> Timeline = [];
    }

    private static async Task<(ManagedFileBatchRun Run, SampleStats Stats)> RunAndSample(DaemonClient client,
        ManagedFileBatchPlan plan, int concurrency, LiveBatchHost host)
    {
        var ids = plan.Files.Select(file => file.Id).ToHashSet();
        var run = new ManagedFileBatchRun(plan, concurrency);
        var stats = new SampleStats();
        run.Start(host);
        var execution = run.Execution;
        while (!execution.IsCompleted)
        {
            try
            {
                var report = await client.Transfers(CancellationToken.None);
                var rows = report.Transfers.Where(item => ids.Contains(item.TransferId)).ToArray();
                foreach (var row in rows)
                {
                    if (string.IsNullOrEmpty(row.Phase)) continue;
                    if (!stats.Phases.TryGetValue(row.TransferId, out var phases))
                        stats.Phases[row.TransferId] = phases = [];
                    phases.Add(row.Phase);
                }
                var running = rows.Where(item => item.Status == "running").ToArray();
                int moving = running.Count(item => item.Bytes > 0);
                stats.MaxRunning = Math.Max(stats.MaxRunning, running.Length);
                stats.MaxMoving = Math.Max(stats.MaxMoving, moving);
                if (moving >= 2) stats.TwoPlusMovingSamples++;
                stats.Timeline.Add($"{DateTimeOffset.UtcNow:HH:mm:ss.fff} " + string.Join(" ", rows.Select(item =>
                    $"{item.TransferId.ToString()[..8]}:{item.Status}:{item.Phase ?? "-"}:{item.Bytes}/{item.Total}")));
            }
            catch (Exception) { }
            await Task.Delay(80);
        }
        await execution;
        return (run, stats);
    }

    // ── Daemon helpers ───────────────────────────────────────────────────────────

    private static async Task<string> RemoteSha256(DaemonClient client, string host, string path)
    {
        var report = await client.RunSftpBatch(new SftpBatchRequest(host,
            [new SftpBatchItem("file", host, path, Action: "checksum")]), CancellationToken.None);
        if (report.Results.Length != 1 || !report.Results[0].Ok || report.Results[0].Result is not { } result)
            throw new IOException($"checksum failed {host}:{path}: {report.Results.FirstOrDefault()?.Error?.Text}");
        return result.GetProperty("sha256").GetString()!.ToLowerInvariant();
    }

    private static async Task<bool> RemoteStat(DaemonClient client, string host, string path)
    {
        var report = await client.RunSftpBatch(new SftpBatchRequest(host,
            [new SftpBatchItem("stat", host, path)]), CancellationToken.None);
        return report.Results.Length == 1 && report.Results[0].Ok;
    }

    // ── Fault proxy / relay / policy control ────────────────────────────────────

    private sealed class LiveEnv
    {
        internal string Package = "";
        internal string Work = "";
        internal string ConfigDir = "";
        internal string EvidenceDir = "";
        internal string HostA = "";
        internal string HostB = "";
        internal string RemoteRoot = "";
        internal string ProxyCtrl = "";
        internal string RelayCtrlA = "";
        internal string RelayCtrlB = "";
        internal string RealDaemonAddr = "";
        internal string Cli = "";
        internal Uri DaemonEndpoint = null!;
        internal DaemonClient CurrentClient = null!;
    }

    private static readonly HttpClient Raw = new(new HttpClientHandler { UseProxy = false })
    {
        Timeout = TimeSpan.FromSeconds(12)
    };

    private static async Task<JsonElement> ProxyCall(LiveEnv env, string op, object? payload = null)
    {
        JsonObject body = payload == null
            ? new JsonObject()
            : JsonNode.Parse(JsonSerializer.Serialize(payload))!.AsObject();
        body["op"] = op;
        using var response = await Raw.PostAsync($"{env.ProxyCtrl}/{op}",
            new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json"));
        response.EnsureSuccessStatusCode();
        using var doc = await JsonDocument.ParseAsync(await response.Content.ReadAsStreamAsync());
        return doc.RootElement.Clone();
    }

    private static async Task<JsonElement> ProxyStats(LiveEnv env)
    {
        using var response = await Raw.GetAsync($"{env.ProxyCtrl}/stats");
        response.EnsureSuccessStatusCode();
        using var doc = await JsonDocument.ParseAsync(await response.Content.ReadAsStreamAsync());
        return doc.RootElement.Clone();
    }

    private static int ProxyCount(LiveEnv env, string method, string path)
    {
        var stats = ProxyStats(env).GetAwaiter().GetResult();
        return stats.GetProperty("requests").EnumerateArray()
            .Count(item => item.GetProperty("method").GetString() == method &&
                item.GetProperty("path").GetString() == path);
    }

    private static async Task RelayPost(string control, string op)
    {
        using var response = await Raw.PostAsync($"{control}{op}",
            new StringContent("{}", Encoding.UTF8, "application/json"));
        response.EnsureSuccessStatusCode();
    }

    private static async Task PutPolicies(LiveEnv env, string policiesJson)
    {
        string token = File.ReadAllText(Path.Combine(env.ConfigDir, "daemon.token")).Trim();
        using var request = new HttpRequestMessage(HttpMethod.Put, new Uri(env.DaemonEndpoint, "approval/policies"))
        {
            Content = new StringContent(policiesJson, Encoding.UTF8, "application/json")
        };
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var response = await Raw.SendAsync(request);
        response.EnsureSuccessStatusCode();
    }

    private static async Task<(int ExitCode, string Output)> RunCli(LiveEnv env, string address, params string[] args)
    {
        // No stdin/stdout pipes here: the daemon child of `daemon start` inherits handles, so a
        // redirected pipe would never reach EOF (the classic Windows daemon-start hang).
        var info = new System.Diagnostics.ProcessStartInfo(env.Cli)
        {
            UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = Path.Combine(env.Package, "tools")
        };
        foreach (var arg in args) info.ArgumentList.Add(arg);
        info.Environment["AGENT2SSH_CONFIG_DIR"] = env.ConfigDir;
        info.Environment["AGENT2SSH_DAEMON_ADDR"] = address;
        info.Environment["HOME"] = env.Work;
        info.Environment["USERPROFILE"] = env.Work;
        using var process = System.Diagnostics.Process.Start(info) ?? throw new IOException("cannot start CLI");
        var wait = process.WaitForExitAsync();
        await Task.WhenAny(wait, Task.Delay(20000));
        if (!wait.IsCompleted)
        {
            try { process.Kill(); } catch { }
            throw new TimeoutException($"CLI {string.Join(' ', args)} did not finish");
        }
        return (process.ExitCode, "");
    }

    private static async Task<DaemonClient> WaitHealth(DaemonClient probe, LiveEnv env, string address, int oldPid)
    {
        var deadline = DateTime.UtcNow.AddSeconds(25);
        while (DateTime.UtcNow < deadline)
        {
            try
            {
                var health = await probe.Get<JsonElement>("health", CancellationToken.None);
                if (health.TryGetProperty("ok", out var ok) && ok.GetBoolean() &&
                    health.GetProperty("pid").GetInt32() != oldPid)
                    return health.GetProperty("pid").GetInt32() > 0 ? await DaemonClient.Discover(Path.Combine(env.Package, "tools"),
                        CancellationToken.None) : probe;
            }
            catch (Exception) { }
            await Task.Delay(200);
        }
        throw new TimeoutException("new daemon did not become healthy");
    }

    // ── Scenario 1: parallel upload, concurrency 1/2/3 ─────────────────────────

    private sealed record UploadedTree(string BatchDirectory, string LocalRoot, string RemoteRoot);

    private static async Task<UploadedTree> ParallelUpload(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        Guid revision, string daemonInstance)
    {
        UploadedTree? last = null;
        foreach (int concurrency in new[] { 1, 2, 3 })
        {
            string token = NewToken();
            string batchDirectory = $"up-c{concurrency}-{token}";
            string localRoot = Path.Combine(env.Work, "up-" + batchDirectory);
            string tree = Path.Combine(localRoot, batchDirectory);
            WritePayload(Path.Combine(tree, "中文 名称.bin"), 1200 * 1024, 100 + concurrency);
            WritePayload(Path.Combine(tree, "with space.bin"), 1200 * 1024, 200 + concurrency);
            WritePayload(Path.Combine(tree, "树 目录", "嵌套 中文.bin"), 1200 * 1024, 300 + concurrency);
            WritePayload(Path.Combine(tree, "树 目录", "空 文件.bin"), 0, 0);
            Directory.CreateDirectory(Path.Combine(tree, "树 目录", "内层 空目录"));
            var entries = new[] { new TerminalFileEntry(batchDirectory, "directory", null, null) };
            var source = new ManagedFileBatchSource(ManagedFileEndpoint.Local, localRoot, entries, revision,
                daemonInstance);
            var planner = new LivePlannerApi(client, revision);
            var plan = await ReviewedPlan(planner, source, ManagedFileEndpoint.Remote(routeA),
                env.RemoteRoot, CancellationToken.None);
            Check(plan.Files.Length == 4 && plan.Directories.Length == 3,
                $"upload c={concurrency} plan: 4 files + 3 directories (got {plan.Files.Length}/{plan.Directories.Length})");
            Check(planner.VerifyCalls >= 2, $"upload c={concurrency} verified frozen routes before and after planning");
            var host = new LiveBatchHost(client, () => client, revision);
            var (run, stats) = await RunAndSample(client, plan, concurrency, host);
            Check(run.Rows.All(row => row.State == ManagedFileState.Succeeded) && run.Error == null,
                $"upload c={concurrency} every row succeeded ({string.Join(",", run.Rows.Select(row => row.State))}, error={run.Error ?? "-"})");
            Check(run.Completed == plan.ItemCount, $"upload c={concurrency} completed {run.Completed}/{plan.ItemCount}");
            Check(stats.MaxRunning <= concurrency,
                $"upload c={concurrency} daemon never exceeded chosen concurrency (max running={stats.MaxRunning})");
            if (concurrency == 1)
                Check(stats.MaxRunning == 1 && stats.TwoPlusMovingSamples == 0,
                    $"upload c=1 stayed serial on the daemon (maxRunning={stats.MaxRunning}, overlapSamples={stats.TwoPlusMovingSamples})");
            else
                Check(stats.TwoPlusMovingSamples > 0 && stats.MaxMoving >= 2,
                    $"upload c={concurrency} proved real overlap with bytes moving (overlapSamples={stats.TwoPlusMovingSamples}, maxMoving={stats.MaxMoving})");
            int hashOk = 0;
            foreach (var unit in plan.Files)
            {
                string expected = Sha256File(Local(localRoot, unit.RelativePath));
                string actual = await RemoteSha256(client, env.HostA, unit.Request.Path!);
                if (actual == expected) hashOk++;
                else Info($"upload hash mismatch {unit.Request.Path}: {actual} != {expected}");
            }
            Check(hashOk == plan.Files.Length,
                $"upload c={concurrency} remote SHA-256 matches all {plan.Files.Length} files (Chinese, spaces, nested, empty)");
            string emptyDir = ManagedFilePlanner.JoinRelative(true, env.RemoteRoot,
                batchDirectory + "/树 目录/内层 空目录");
            Check(await RemoteStat(client, env.HostA, emptyDir),
                $"upload c={concurrency} nested empty directory created on the daemon-hosted server");
            Info($"UPLOAD c={concurrency} maxRunning={stats.MaxRunning} maxMoving={stats.MaxMoving} " +
                $"overlapSamples={stats.TwoPlusMovingSamples} hashes={hashOk}/{plan.Files.Length} " +
                $"daemon={daemonInstance}");
            last = new UploadedTree(batchDirectory, localRoot, env.RemoteRoot);
        }
        return last!;
    }

    // ── Scenario 2: parallel download with pause/resume ────────────────────────

    private static async Task ParallelDownload(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        Guid revision, string daemonInstance, UploadedTree uploaded)
    {
        string localDestination = Path.Combine(env.Work, "down-" + NewToken());
        Directory.CreateDirectory(localDestination);
        var entries = new[] { new TerminalFileEntry(uploaded.BatchDirectory, "directory", null, null) };
        var source = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, entries, revision,
            daemonInstance);
        var planner = new LivePlannerApi(client, revision);
        var plan = await ReviewedPlan(planner, source, ManagedFileEndpoint.Local, localDestination,
            CancellationToken.None);
        Check(plan.Files.Length == 4 && plan.Directories.Length == 3,
            $"download plan: 4 files + 3 directories (got {plan.Files.Length}/{plan.Directories.Length})");
        var host = new LiveBatchHost(client, () => client, revision);
        var run = new ManagedFileBatchRun(plan, 2);
        run.Start(host);
        ManagedFileRow? pauseRow = null;
        var deadline = DateTime.UtcNow.AddSeconds(20);
        while (pauseRow == null && DateTime.UtcNow < deadline && !run.Execution.IsCompleted)
        {
            pauseRow = run.Rows.FirstOrDefault(row => row.State == ManagedFileState.Running &&
                row.Unit.Size is > 500_000 && (row.Transfer?.Bytes ?? 0) > 30_000);
            if (pauseRow == null) await Task.Delay(40);
        }
        Check(pauseRow != null, "download found a running file with real progress to pause");
        if (pauseRow == null) return;
        var pausedId = pauseRow.Id;
        string pausePath = $"/transfers/{pausedId:D}/pause";
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            [pausePath] = new { mode = "drop", method = "POST", times = 8 }
        } });
        run.PauseFile(pausedId);
        await WaitUntil(() => pauseRow.State == ManagedFileState.Paused, 20000, "download paused");
        Check(pauseRow.Transfer?.Status == "paused", $"download row paused in the daemon (status={pauseRow.Transfer?.Status})");
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(40));
        Check(ProxyCount(env, "POST", pausePath) == 1, "lost pause response produced exactly one pause POST");
        await ProxyCall(env, "reset", new { rules = true });
        Check(run.CanContinue && !run.Running, "download batch waits for the paused file while others finished");
        int doneBefore = run.Rows.Count(row => row.State == ManagedFileState.Succeeded);
        Check(doneBefore >= 1 && doneBefore < run.Rows.Count,
            $"download other files completed while one stayed paused ({doneBefore}/{run.Rows.Count})");
        string resumePath = $"/transfers/{pausedId:D}/resume";
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            [resumePath] = new { mode = "respond", status = 429, method = "POST", times = 1,
                body = "{\"error\":\"execution limit\",\"sftp_retry_after_secs\":1}",
                content_type = "application/json" }
        } });
        var retryWatch = System.Diagnostics.Stopwatch.StartNew();
        run.ResumeFile(pausedId, host);
        await WaitUntil(() => ProxyCount(env, "POST", resumePath) >= 1, 10000, "first resume POST");
        await Task.Delay(400);
        Check(ProxyCount(env, "POST", resumePath) == 1, "marked resume 429 did not immediately replay");
        ulong maxResumeOffset = pauseRow.Transfer?.ResumedFrom ?? 0;
        while (!run.Execution.IsCompleted)
        {
            if (pauseRow.Transfer?.ResumedFrom is { } offset) maxResumeOffset = Math.Max(maxResumeOffset, offset);
            await Task.Delay(50);
        }
        await run.Execution;
        Check(ProxyCount(env, "POST", resumePath) == 2 && retryWatch.ElapsedMilliseconds >= 900,
            "marked resume 429 retried once on the same transfer after backoff");
        await ProxyCall(env, "reset", new { rules = true });
        Check(run.Rows.All(row => row.State == ManagedFileState.Succeeded), "download all rows succeeded after resume");
        Check(maxResumeOffset > 0, $"download continued with a real resume offset > 0 ({maxResumeOffset} bytes)");
        Check(pauseRow.Id == pausedId && pauseRow.Transfer?.Status == "succeeded",
            "download resume reused the very same transfer_id");
        int hashOk = 0;
        foreach (var unit in plan.Files)
        {
            string localPath = unit.Request.LocalPath!;
            string expected = Sha256File(Local(uploaded.LocalRoot, unit.RelativePath));
            if (File.Exists(localPath) && Sha256File(localPath) == expected) hashOk++;
            else Info($"download mismatch {localPath}");
        }
        Check(hashOk == plan.Files.Length, $"download local SHA-256 matches all {plan.Files.Length} files");
        bool dirsOk = plan.PlanDirectoriesExist();
        Check(dirsOk, "download created the empty nested directories locally");
        Info($"DOWNLOAD maxResumeOffset={maxResumeOffset} hashes={hashOk}/{plan.Files.Length} paused={pauseRow.Unit.RelativePath}");
    }

    private static bool PlanDirectoriesExist(this ManagedFileBatchPlan plan)
    {
        if (!plan.DestinationDirectory.StartsWith('/'))
        {
            foreach (string directory in plan.Directories)
                if (!Directory.Exists(directory)) return false;
            return true;
        }
        return true;
    }

    // ── Helpers for single uploads used to seed remote fixtures ────────────────

    private static async Task UploadOne(LiveEnv env, DaemonClient client, SharedHostRoute route, Guid revision,
        string daemonInstance, string remoteDirectory, string name, byte[] content)
    {
        string localRoot = Path.Combine(env.Work, "seed-" + NewToken());
        Directory.CreateDirectory(localRoot);
        File.WriteAllBytes(Path.Combine(localRoot, name), content);
        // A single-file source does not conflict with existing remote files here: callers seed
        // into fresh directories or expect replace explicitly.
        var existing = await RemoteStat(client, route.Host.Name, remoteDirectory + "/" + name);
        var source = new ManagedFileBatchSource(ManagedFileEndpoint.Local, localRoot,
            [new TerminalFileEntry(name, "regular", (ulong)content.Length, null)], revision, daemonInstance);
        var planner = new LivePlannerApi(client, revision);
        var preview = await ManagedFilePlanner.BuildAsync(planner, source, ManagedFileEndpoint.Remote(route),
            remoteDirectory, CancellationToken.None);
        var plan = existing ? await ApproveOverwrite(planner, preview, name)
            : await ManagedFilePlanner.ConfirmAsync(planner, preview, new Dictionary<int, ManagedConflictChoice>(), CancellationToken.None);
        var host = new LiveBatchHost(client, () => client, revision);
        var (run, _) = await RunAndSample(client, plan, 1, host);
        if (!run.Rows.All(row => row.State == ManagedFileState.Succeeded))
            throw new IOException($"seed upload failed {name}: {run.Error ?? rowReason(run)}");
        static string rowReason(ManagedFileBatchRun run) =>
            string.Join(";", run.Rows.Select(row => $"{row.State}:{row.Error}"));
    }

    // ── Scenario 3: cross-host copy A→B and B→A ─────────────────────────────────

    private sealed record ExchangeTrees(string SourceDirectory, string SourceName, string TargetDirectory);

    private static async Task<ExchangeTrees> CrossHostCopy(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        SharedHostRoute routeB, Guid revision, string daemonInstance)
    {
        string token = NewToken();
        string sourceName = $"源 目录 {token}";
        string targetDirectory = $"{env.RemoteRoot}/目标 {token}";
        string sourceDirectory = $"{env.RemoteRoot}/{sourceName}";

        // Seed source tree on host A: ordinary files, nested directory with empty subdir, zero file, big file.
        string localSeedRoot = Path.Combine(env.Work, "exchange-src-" + token);
        WritePayload(Path.Combine(localSeedRoot, sourceName, "普通 文件.txt"), 64, 1);
        File.WriteAllText(Path.Combine(localSeedRoot, sourceName, "普通 文件.txt"), "common-content-from-A");
        File.WriteAllText(Path.Combine(localSeedRoot, sourceName, "同名 文件.txt"), "content-from-A");
        Directory.CreateDirectory(Path.Combine(localSeedRoot, sourceName, "目录 树", "空子目录"));
        File.WriteAllText(Path.Combine(localSeedRoot, sourceName, "目录 树", "嵌套.txt"), "nested-from-A");
        WritePayload(Path.Combine(localSeedRoot, sourceName, "空 文件.txt"), 0, 0);
        WritePayload(Path.Combine(localSeedRoot, sourceName, "大 文件.bin"), 800 * 1024, 77);
        var seedSource = new ManagedFileBatchSource(ManagedFileEndpoint.Local, localSeedRoot,
            [new TerminalFileEntry(sourceName, "directory", null, null)], revision, daemonInstance);
        var seedPlan = await ReviewedPlan(new LivePlannerApi(client, revision), seedSource,
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        var (seedRun, _) = await RunAndSample(client, seedPlan, 1, new LiveBatchHost(client, () => client, revision));
        Check(seedRun.Rows.All(row => row.State == ManagedFileState.Succeeded),
            "cross-host fixture uploaded to host A");

        // Destination directory and a same-named file with different content on host B.
        await client.MkdirExclusive(env.HostB, targetDirectory, CancellationToken.None);
        await UploadOne(env, client, routeB, revision, daemonInstance, targetDirectory, "同名 文件.txt",
            Encoding.UTF8.GetBytes("original-B-content"));
        string originalBHash = await RemoteSha256(client, env.HostB, targetDirectory + "/同名 文件.txt");

        // A → B exchange, recursive directory + multiple files + explicit overwrite.
        var exchangeSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), sourceDirectory,
            [
                new TerminalFileEntry("普通 文件.txt", "regular", null, null),
                new TerminalFileEntry("同名 文件.txt", "regular", null, null),
                new TerminalFileEntry("目录 树", "directory", null, null),
                new TerminalFileEntry("空 文件.txt", "regular", 0, null),
                new TerminalFileEntry("大 文件.bin", "regular", 800 * 1024, null)
            ], revision, daemonInstance);
        var planner = new LivePlannerApi(client, revision);
        var preview = await ManagedFilePlanner.BuildAsync(planner, exchangeSource, ManagedFileEndpoint.Remote(routeB),
            targetDirectory, CancellationToken.None);
        Check(preview.IsExchange && preview.Files.Length == 4 && preview.Directories.Length == 2,
            "exchange A→B previews four runnable files, two dirs and one skipped conflict");
        Check(preview.Preview!.Conflicts.Single() is { RelativePath: "同名 文件.txt", CanReplace: true },
            "exchange A→B reports exactly the conflicting file for explicit overwrite");
        var plan = await ApproveOverwrite(planner, preview, "同名 文件.txt");
        var exchangeHost = new LiveBatchHost(client, () => client, revision);
        var (exchangeRun, stats) = await RunAndSample(client, plan, 2, exchangeHost);
        Check(exchangeRun.Rows.All(row => row.State == ManagedFileState.Succeeded) && exchangeRun.Error == null,
            $"exchange A→B completed ({string.Join(",", exchangeRun.Rows.Select(row => row.State))}, error={exchangeRun.Error ?? "-"})");
        Check(stats.MaxRunning <= 2, $"exchange A→B honoured concurrency 2 (max running={stats.MaxRunning})");
        bool sawBothPhases = stats.Phases.Values.Any(phases => phases.Contains("downloading") && phases.Contains("uploading"));
        Check(sawBothPhases, "exchange reported both download and upload phases for one transfer_id");
        var bigUnit = plan.Files.Single(unit => unit.RelativePath == "大 文件.bin");
        bool bigPhases = stats.Phases.TryGetValue(bigUnit.Id, out var bigSet) && bigSet.Contains("downloading") && bigSet.Contains("uploading");
        Check(bigPhases, "the same transfer_id carried both download and upload phases");
        int exchangeHashes = 0;
        foreach (var unit in plan.Files)
        {
            string expected = await RemoteSha256(client, env.HostA, unit.Request.Path!);
            string actual = await RemoteSha256(client, env.HostB, unit.Request.DestinationPath!);
            if (actual == expected) exchangeHashes++;
            else Info($"exchange hash mismatch {unit.RelativePath}: {actual} != {expected}");
        }
        Check(exchangeHashes == plan.Files.Length, $"exchange A→B target SHA-256 matches source for all {plan.Files.Length} files");
        string replacedHash = await RemoteSha256(client, env.HostB, targetDirectory + "/同名 文件.txt");
        Check(replacedHash != originalBHash && replacedHash == await RemoteSha256(client, env.HostA, sourceDirectory + "/同名 文件.txt"),
            "exchange A→B overwrote the same-named destination file with the source content");
        Check(await RemoteStat(client, env.HostB, targetDirectory + "/目录 树/空子目录"),
            "exchange A→B created the nested empty directory on the destination host");
        Info($"EXCHANGE A->B files={plan.Files.Length} dirs={plan.Directories.Length} phases={string.Join(",", stats.Phases.Select(pair => pair.Key.ToString()[..8] + ":" + string.Join("/", pair.Value)))} hashes={exchangeHashes}/{plan.Files.Length}");

        // Cancel overwrite: a plan with an explicit replacement is never dispatched if not confirmed.
        var cancelSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), sourceDirectory,
            [new TerminalFileEntry("同名 文件.txt", "regular", null, null)], revision, daemonInstance);
        int postsBeforeCancel = ProxyCount(env, "POST", "/transfers");
        var cancelPlan = await ManagedFilePlanner.BuildAsync(new LivePlannerApi(client, revision), cancelSource,
            ManagedFileEndpoint.Remote(routeB), targetDirectory, CancellationToken.None);
        Check(cancelPlan.Preview!.Conflicts.Length == 1, "cancel-overwrite preview still marks the conflict");
        await Task.Delay(300);
        Check(ProxyCount(env, "POST", "/transfers") == postsBeforeCancel,
            "cancelled overwrite never dispatched a transfer POST");
        Check(await RemoteSha256(client, env.HostB, targetDirectory + "/同名 文件.txt") == replacedHash,
            "cancelled overwrite left the destination file unchanged");

        // B → A exchange.
        string reverseTarget = $"{env.RemoteRoot}/反向 目标 {token}";
        await client.MkdirExclusive(env.HostA, reverseTarget, CancellationToken.None);
        await UploadOne(env, client, routeA, revision, daemonInstance, reverseTarget, "同名 文件.txt",
            Encoding.UTF8.GetBytes("original-A-target"));
        string originalAHash = await RemoteSha256(client, env.HostA, reverseTarget + "/同名 文件.txt");
        var reverseSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeB), targetDirectory,
            [
                new TerminalFileEntry("同名 文件.txt", "regular", null, null),
                new TerminalFileEntry("普通 文件.txt", "regular", null, null),
                new TerminalFileEntry("目录 树", "directory", null, null)
            ], revision, daemonInstance);
        var reversePreview = await ManagedFilePlanner.BuildAsync(planner, reverseSource,
            ManagedFileEndpoint.Remote(routeA), reverseTarget, CancellationToken.None);
        Check(reversePreview.IsExchange && reversePreview.Preview!.Conflicts.Length == 1,
            "exchange B→A plan marks the same-named destination conflict");
        var reversePlan = await ApproveOverwrite(planner, reversePreview, "同名 文件.txt");
        var (reverseRun, reverseStats) = await RunAndSample(client, reversePlan, 1,
            new LiveBatchHost(client, () => client, revision));
        Check(reverseRun.Rows.All(row => row.State == ManagedFileState.Succeeded) && reverseRun.Error == null,
            $"exchange B→A completed ({reverseRun.Error ?? "-"})");
        int reverseHashes = 0;
        foreach (var unit in reversePlan.Files)
        {
            string expected = await RemoteSha256(client, env.HostB, unit.Request.Path!);
            string actual = await RemoteSha256(client, env.HostA, unit.Request.DestinationPath!);
            if (actual == expected) reverseHashes++;
        }
        Check(reverseHashes == reversePlan.Files.Length,
            $"exchange B→A target SHA-256 matches source for all {reversePlan.Files.Length} files");
        string overwrittenA = await RemoteSha256(client, env.HostA, reverseTarget + "/同名 文件.txt");
        Check(overwrittenA != originalAHash && overwrittenA == await RemoteSha256(client, env.HostB, targetDirectory + "/同名 文件.txt"),
            "exchange B→A overwrote the same-named destination file with the source content");
        Info($"EXCHANGE B->A files={reversePlan.Files.Length} hashes={reverseHashes}/{reversePlan.Files.Length}");

        // Destination approval rejection: plan first (listing host B is read-only and would be
        // blocked by the policy too), then put a policy on live-b and reject the pending card.
        string beforeRejectHash = await RemoteSha256(client, env.HostB, targetDirectory + "/普通 文件.txt");
        var rejectSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), sourceDirectory,
            [new TerminalFileEntry("普通 文件.txt", "regular", null, null)], revision, daemonInstance);
        var rejectPreview = await ManagedFilePlanner.BuildAsync(planner, rejectSource,
            ManagedFileEndpoint.Remote(routeB), targetDirectory, CancellationToken.None);
        var rejectPlan = await ApproveOverwrite(planner, rejectPreview, "普通 文件.txt");
        await PutPolicies(env,
            "[{\"name\":\"live-require-b\",\"hosts\":[\"live-b\"],\"requires_approval\":true}]");
        var rejectHost = new LiveBatchHost(client, () => client, revision);
        var rejectRun = new ManagedFileBatchRun(rejectPlan, 1);
        rejectRun.Start(rejectHost);
        bool rejected = false;
        var rejectDeadline = DateTime.UtcNow.AddSeconds(20);
        while (!rejected && DateTime.UtcNow < rejectDeadline && !rejectRun.Execution.IsCompleted)
        {
            try
            {
                var snapshot = await client.Review(CancellationToken.None);
                var pending = snapshot.Approvals.FirstOrDefault(item => item.Host == env.HostB ||
                    item.Command.Contains(env.HostB, StringComparison.Ordinal));
                if (pending != null)
                {
                    await client.Decide(pending.Id, false, CancellationToken.None);
                    rejected = true;
                    break;
                }
            }
            catch (Exception) { }
            await Task.Delay(150);
        }
        Check(rejected, "destination approval card appeared for live-b and was rejected");
        await rejectRun.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        Check(rejectRun.Rows.All(row => row.State == ManagedFileState.Failed),
            $"destination approval rejection left the row failed ({rejectRun.Rows[0].State}: {rejectRun.Rows[0].Error})");
        Check(!(await client.Transfers(CancellationToken.None)).Transfers.Any(item => item.TransferId == rejectPlan.Files[0].Id),
            "rejected exchange created no reservation/transfer record");
        await PutPolicies(env, "[]");
        Check(await RemoteSha256(client, env.HostB, targetDirectory + "/普通 文件.txt") == beforeRejectHash,
            "rejected exchange left the destination file untouched");

        // Connection route change: edit host A between preview and dispatch.
        var routeSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), sourceDirectory,
            [new TerminalFileEntry("普通 文件.txt", "regular", null, null)], revision, daemonInstance);
        var routePreview = await ManagedFilePlanner.BuildAsync(planner, routeSource,
            ManagedFileEndpoint.Remote(routeB), targetDirectory, CancellationToken.None);
        var routePlan = await ApproveOverwrite(planner, routePreview, "普通 文件.txt");
        var hostsBefore = await client.Hosts(CancellationToken.None);
        var originalA = hostsBefore.First(host => host.Name == env.HostA);
        var modifiedA = originalA with { Port = (originalA.Port ?? 22) + 1 };
        await client.SaveHost(originalA, modifiedA, null, null, CancellationToken.None);
        try
        {
            var routeHost = new LiveBatchHost(client, () => client, revision);
            var routeRun = new ManagedFileBatchRun(routePlan, 1);
            routeRun.Start(routeHost);
            await routeRun.Execution.WaitAsync(TimeSpan.FromSeconds(15));
            Check(routeRun.Rows.All(row => row.State == ManagedFileState.Waiting) &&
                routeRun.Error != null && routeRun.Error.Contains("配置已变化"),
                $"changed host route refused dispatch before any file was sent (error={routeRun.Error ?? "-"})");
            Check(!(await client.Transfers(CancellationToken.None)).Transfers.Any(item => item.TransferId == routePlan.Files[0].Id),
                "changed host route created no daemon transfer record");
        }
        finally
        {
            var hostsNow = await client.Hosts(CancellationToken.None);
            var changedA = hostsNow.First(host => host.Name == env.HostA);
            await client.SaveHost(changedA, originalA, null, null, CancellationToken.None);
        }
        var hostsRestored = await client.Hosts(CancellationToken.None);
        Check(SharedHostRoute.SameConnection(hostsRestored.First(host => host.Name == env.HostA), originalA),
            "host A route restored after the route-change test");
        return new ExchangeTrees(sourceDirectory, sourceName, targetDirectory);
    }

    // ── Scenario 4: TCP cut during destination upload + same-id resume ──────────

    private static async Task FaultCutAndResume(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        SharedHostRoute routeB, Guid revision, string daemonInstance)
    {
        string token = NewToken();
        string name = $"fault-src-{token}.bin";
        string localRoot = Path.Combine(env.Work, "fault-src-" + token);
        WritePayload(Path.Combine(localRoot, name), 2 * 1024 * 1024, 4242);
        string sourceHash = Sha256File(Path.Combine(localRoot, name));
        var seedPlan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, localRoot,
                [new TerminalFileEntry(name, "regular", 2UL * 1024 * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        var (seedRun, _) = await RunAndSample(client, seedPlan, 1, new LiveBatchHost(client, () => client, revision));
        Check(seedRun.Rows.All(row => row.State == ManagedFileState.Succeeded), "fault fixture uploaded to host A");

        string targetDirectory = $"{env.RemoteRoot}/fault-dst-{token}";
        await client.MkdirExclusive(env.HostB, targetDirectory, CancellationToken.None);
        byte[] originalBytes = Encoding.UTF8.GetBytes("ORIGINAL-BEFORE-FAULT-" + new string('x', 1500));
        await UploadOne(env, client, routeB, revision, daemonInstance, targetDirectory, name, originalBytes);
        string originalHash = await RemoteSha256(client, env.HostB, targetDirectory + "/" + name);

        var exchangeSource = new ManagedFileBatchSource(ManagedFileEndpoint.Remote(routeA), env.RemoteRoot,
            [new TerminalFileEntry(name, "regular", 2UL * 1024 * 1024, null)], revision, daemonInstance);
        var planner = new LivePlannerApi(client, revision);
        var preview = await ManagedFilePlanner.BuildAsync(planner, exchangeSource,
            ManagedFileEndpoint.Remote(routeB), targetDirectory, CancellationToken.None);
        var plan = await ApproveOverwrite(planner, preview, name);
        Check(plan.Files.Single().Request.Replace, "fault plan explicitly replaces the existing destination file");
        await RelayPost(env.RelayCtrlB, "/open");
        var host = new LiveBatchHost(client, () => client, revision);
        var run = new ManagedFileBatchRun(plan, 1);
        int postsBefore = ProxyCount(env, "POST", "/transfers");
        run.Start(host);
        var row = run.Rows[0];
        bool cut = false;
        var deadline = DateTime.UtcNow.AddSeconds(25);
        while (!cut && DateTime.UtcNow < deadline && !run.Execution.IsCompleted)
        {
            try
            {
                if (row.State == ManagedFileState.Running || row.State == ManagedFileState.Submitting)
                {
                    var snap = await client.TransferStatus(row.Id, CancellationToken.None);
                    if (snap.Status == "running" && snap.Phase == "uploading" && snap.Bytes > 100_000)
                    {
                        await RelayPost(env.RelayCtrlB, "/cut");
                        cut = true;
                        break;
                    }
                }
            }
            catch (Exception) { }
            await Task.Delay(40);
        }
        Check(cut, "observed the destination upload phase and cut its TCP relay mid-transfer");
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(30));
        if (row.State == ManagedFileState.Unknown)
            await run.ReconcileAsync(host);
        Check(row.State == ManagedFileState.Failed && row.Transfer?.Status == "failed",
            $"cut upload failed in the daemon (state={row.State}, status={row.Transfer?.Status}, error={row.Error})");
        // Re-open the relay only for the read-only checks and the explicit resume; the client
        // did not retry anything by itself while the relay refused connections.
        await RelayPost(env.RelayCtrlB, "/open");
        Check(await RemoteSha256(client, env.HostB, targetDirectory + "/" + name) == originalHash,
            "formal destination kept its original content while the upload was interrupted");
        string partPath = $"{targetDirectory}/.agent2ssh-{row.Id:D}.resume.part";
        Check(await RemoteStat(client, env.HostB, partPath),
            "daemon kept the resumable partial for the original transfer_id");
        var failedId = row.Id;
        DaemonClient? bound = client;
        var changed = new LiveBatchHost(client, () => bound, revision) { AfterPost = () => bound = null };
        run.ResumeFile(failedId, changed);
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        Check(run.HasUnknown && run.ExitItems().Any(e => e.TaskId == failedId.ToString("D") &&
            e.State == ManagedBatchExitState.Unknown), "binding changed after real resume response: exit retains original id");
        await run.ReconcileAsync(host).WaitAsync(TimeSpan.FromSeconds(60));
        Check(ProxyCount(env, "POST", $"/transfers/{failedId:D}/resume") == 1,
            "resume after binding change reconciled by GET without another POST");
        Check(row.State == ManagedFileState.Succeeded, $"resumed upload succeeded ({row.State}: {row.Error})");
        ulong finalOffset = row.Transfer?.ResumedFrom ?? 0;
        Check(finalOffset > 0, $"resumed upload continued from an offset > 0 ({finalOffset} bytes)");
        Check(row.Id == failedId, "resume reused the original transfer_id");
        string finalHash = await RemoteSha256(client, env.HostB, targetDirectory + "/" + name);
        Check(finalHash == sourceHash, "final destination SHA-256 equals the source after resume");
        Check(ProxyCount(env, "POST", "/transfers") == postsBefore + 1,
            "fault resume did not submit a second /transfers start request");
        Info($"FAULT-CUT failedId={failedId:D} resumeOffset={finalOffset} hashesOK={finalHash == sourceHash}");
    }

    // ── Scenario 5: lost receipt, duplicate start, unknown, marked 429 ──────────

    private static async Task ConcurrentLostReplies(LiveEnv env, DaemonClient client, SharedHostRoute route,
        Guid revision, string instance)
    {
        string tag = NewToken();
        string root = Path.Combine(env.Work, tag);
        var entries = Enumerable.Range(0, 3).Select(i =>
        {
            string name = $"proof-{tag}-{i}.bin";
            WritePayload(Path.Combine(root, name), 4096, i + 21);
            return new TerminalFileEntry(name, "regular", 4096, null);
        }).ToArray();
        var planner = new LivePlannerApi(client, revision);
        var source = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root, entries, revision, instance);
        var target = ManagedFileEndpoint.Remote(route);
        var plan = await ReviewedPlan(planner, source, target, env.RemoteRoot, CancellationToken.None);
        var original = route.Host;
        var changed = original with { Port = (original.Port ?? 22) + 1 };
        int checks = 0;
        var routeHost = new LiveBatchHost(client, () => client, revision)
        {
            BeforeRouteCheck = async () =>
            {
                if (++checks == 2) await client.SaveHost(original, changed, null, null, CancellationToken.None);
            }
        };
        var invalid = new ManagedFileBatchRun(plan, 1);
        await ProxyCall(env, "reset", new { rules = true });
        try
        {
            invalid.Start(routeHost);
            await invalid.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        }
        finally
        {
            if (checks >= 2) await client.SaveHost(changed, original, null, null, CancellationToken.None);
        }
        invalid.Start(routeHost);
        await invalid.Execution;
        Check(checks == 2 && invalid.Abandoned && invalid.Error?.Contains("配置已变化") == true &&
            ProxyCount(env, "POST", "/transfers") == 0, "worker route change stops whole plan even after host restored");

        string extra = $"bound-{tag}.bin";
        WritePayload(Path.Combine(root, extra), 4096, 45);
        var single = source with { Entries = [new TerminalFileEntry(extra, "regular", 4096, null)] };
        var startPlan = await ReviewedPlan(planner, single, target, env.RemoteRoot, CancellationToken.None);
        DaemonClient? bound = client;
        var binding = new LiveBatchHost(client, () => bound, revision) { AfterPost = () => bound = null };
        var uncertain = new ManagedFileBatchRun(startPlan, 1);
        uncertain.Start(binding);
        await uncertain.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        Check(uncertain.HasUnknown && uncertain.ExitItems().Single().State == ManagedBatchExitState.Unknown,
            "binding changed after real start response: exit retains unknown item");
        bound = client;
        await uncertain.ReconcileAsync(binding).WaitAsync(TimeSpan.FromSeconds(20));
        Check(uncertain.Rows[0].State == ManagedFileState.Succeeded && ProxyCount(env, "POST", "/transfers") == 1 &&
            await RemoteSha256(client, env.HostA, startPlan.Files[0].Request.Path!) == Sha256File(Path.Combine(root, extra)),
            "start recovered by original id without replay, remote hash matches");
        string first = $"/transfers/{plan.Files[0].Id:D}", second = $"/transfers/{plan.Files[1].Id:D}";
        var host = new LiveBatchHost(client, () => client, revision);
        await ProxyCall(env, "reset", new { rules = true });
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/transfers"] = new { mode = "drop", method = "POST", times = 2 },
            [first] = new { mode = "delay", method = "GET", seconds = 1, times = 1 },
            [second] = new { mode = "respond", method = "GET", status = 503, body = "unavailable", times = 12 }
        } });
        var run = new ManagedFileBatchRun(plan, 2);
        run.Start(host);
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(35));
        var listing = await client.ListRemoteTerminalFiles(env.HostA, env.RemoteRoot, CancellationToken.None);
        Check(ProxyCount(env, "POST", "/transfers") == 2 && ProxyCount(env, "GET", second) > 0 &&
            run.Rows[0].State == ManagedFileState.Succeeded && run.Rows[1].State == ManagedFileState.Unknown &&
            run.Rows[2].State == ManagedFileState.Waiting && !listing.Entries.Any(e => e.Name == entries[2].Name),
            "concurrent lost replies blocked third POST and remote file until both receipts are known");

        string dir = $"empty-{tag}";
        Directory.CreateDirectory(Path.Combine(root, dir));
        var empty = new ManagedFileBatchSource(ManagedFileEndpoint.Local, root,
            [new TerminalFileEntry(dir, "directory", null, null)], revision, instance);
        var mkdir = await ReviewedPlan(planner, empty, target, env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "reset", new { rules = true });
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/sftp/mkdir"] = new { mode = "drop", method = "POST", times = 1 }
        } });
        var directoryRun = new ManagedFileBatchRun(mkdir, 1);
        directoryRun.Start(host);
        await directoryRun.Execution.WaitAsync(TimeSpan.FromSeconds(30));
        await directoryRun.ReconcileAsync(host, planner);
        listing = await client.ListRemoteTerminalFiles(env.HostA, env.RemoteRoot, CancellationToken.None);
        Check(ProxyCount(env, "POST", "/sftp/mkdir") == 1 && listing.Entries.Any(e => e.Name == dir) &&
            directoryRun.HasUnknown && !directoryRun.CanContinue &&
            directoryRun.ExitItems().Single().State == ManagedBatchExitState.Unknown,
            "lost mkdir reply retained unknown exit entry after read-only directory inspection");
        await ProxyCall(env, "reset", new { rules = true });
    }

    private static async Task LostReplyAndUnknown(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        Guid revision, string daemonInstance)
    {
        string token = NewToken();

        // Lost reply after the daemon accepted and ran the upload: query the original ID, never resend.
        await ProxyCall(env, "reset", new { rules = true });
        string lostName = $"lost-{token}.bin";
        string localRoot = Path.Combine(env.Work, "lost-" + token);
        WritePayload(Path.Combine(localRoot, lostName), 700 * 1024, 515);
        string lostHash = Sha256File(Path.Combine(localRoot, lostName));
        var lostPlan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, localRoot,
                [new TerminalFileEntry(lostName, "regular", 700UL * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/transfers"] = new { mode = "drop", method = "POST", times = 1 }
        } });
        var lostHost = new LiveBatchHost(client, () => client, revision);
        var lostRun = new ManagedFileBatchRun(lostPlan, 1);
        lostRun.Start(lostHost);
        await lostRun.Execution.WaitAsync(TimeSpan.FromSeconds(30));
        Check(lostRun.Rows.All(row => row.State == ManagedFileState.Succeeded),
            $"lost POST reply reconciled to success via the original id ({lostRun.Rows[0].State}: {lostRun.Rows[0].Error})");
        Check(lostRun.Rows[0].Id == lostPlan.Files[0].Id, "lost reply kept the frozen transfer id");
        Check(await RemoteSha256(client, env.HostA, lostPlan.Files[0].Request.Path!) == lostHash,
            "lost reply upload content is intact on the server");
        Check(ProxyCount(env, "POST", "/transfers") == 1, "lost reply sent exactly one start POST (no automatic resend)");
        Check(ProxyCount(env, "GET", $"/transfers/{lostPlan.Files[0].Id:D}") >= 1,
            "lost reply queried GET /transfers/{id} for the original id");
        Info($"LOST-REPLY id={lostPlan.Files[0].Id:D} posts={ProxyCount(env, "POST", "/transfers")} gets={ProxyCount(env, "GET", $"/transfers/{lostPlan.Files[0].Id:D}")}");

        // Duplicate start click on the same plan: workspace dedupes and the daemon sees one POST.
        await ProxyCall(env, "reset", new { rules = true });
        string dupName = $"dup-{token}.bin";
        string dupRoot = Path.Combine(env.Work, "dup-" + token);
        WritePayload(Path.Combine(dupRoot, dupName), 128 * 1024, 616);
        var dupPlan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, dupRoot,
                [new TerminalFileEntry(dupName, "regular", 128UL * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/transfers"] = new { mode = "drop", method = "POST", times = 1 }
        } });
        var batches = new ManagedFileBatches { };
        var dupHost = new LiveBatchHost(client, () => client, revision);
        var first = batches.CreateAndStart(dupPlan, 1, dupHost);
        var second = batches.CreateAndStart(dupPlan, 1, dupHost);
        Check(ReferenceEquals(first, second), "duplicate start for the same plan returns the same run");
        await first.Execution.WaitAsync(TimeSpan.FromSeconds(30));
        Check(first.Rows.All(row => row.State == ManagedFileState.Succeeded) && ProxyCount(env, "POST", "/transfers") == 1,
            $"duplicate click on a lost-reply plan dispatched only once (posts={ProxyCount(env, "POST", "/transfers")})");

        // Unknown: a simulated 500 on the start POST leaves the outcome unknown; only query the id.
        await ProxyCall(env, "reset", new { rules = true });
        string unknownName = $"unknown-{token}.bin";
        string unknownRoot = Path.Combine(env.Work, "unknown-" + token);
        WritePayload(Path.Combine(unknownRoot, unknownName), 64 * 1024, 717);
        var unknownPlan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, unknownRoot,
                [new TerminalFileEntry(unknownName, "regular", 64UL * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/transfers"] = new { mode = "respond", status = 500, method = "POST", times = 1,
                body = "{\"error\":\"injected failure\"}", content_type = "application/json" }
        } });
        var unknownRun = new ManagedFileBatchRun(unknownPlan, 1);
        var unknownHost = new LiveBatchHost(client, () => client, revision);
        unknownRun.Start(unknownHost);
        await unknownRun.Execution.WaitAsync(TimeSpan.FromSeconds(30));
        Check(unknownRun.Rows[0].State == ManagedFileState.Unknown,
            $"injected 500 left the row unknown ({unknownRun.Rows[0].State}: {unknownRun.Rows[0].Error})");
        Check(!unknownRun.CanContinue, "unknown row is not offered continue/auto-resend");
        Check(ProxyCount(env, "POST", "/transfers") == 1, "unknown outcome did not resend the start POST");
        int postsBeforeResume = ProxyCount(env, "POST", "/transfers");
        unknownRun.ResumeFile(unknownRun.Rows[0].Id, unknownHost);
        await Task.Delay(150);
        Check(ProxyCount(env, "POST", "/transfers") == postsBeforeResume,
            "continue click on an unknown row did not dispatch again");
        await unknownRun.ReconcileAsync(unknownHost);
        Check(unknownRun.Rows[0].State == ManagedFileState.Unknown && ProxyCount(env, "POST", "/transfers") == 1,
            "reconcile only queried the original id and kept the unknown row");
        var exit = unknownRun.ExitItems().ToArray();
        Check(exit.Any(item => item.TaskId == unknownRun.Rows[0].Id.ToString("D") &&
            item.State == ManagedBatchExitState.Unknown), "exit state reports the unknown row as Unknown");
        await ProxyCall(env, "reset", new { rules = true });

        // Marked 429 before dispatch is the only retryable start failure: back off by server delay.
        string rateName = $"rate-{token}.bin";
        string rateRoot = Path.Combine(env.Work, "rate-" + token);
        WritePayload(Path.Combine(rateRoot, rateName), 64 * 1024, 818);
        var ratePlan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, rateRoot,
                [new TerminalFileEntry(rateName, "regular", 64UL * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/transfers"] = new { mode = "respond", status = 429, method = "POST", times = 1,
                body = "{\"error\":\"execution limit\",\"sftp_retry_after_secs\":1}",
                content_type = "application/json" }
        } });
        var rateRun = new ManagedFileBatchRun(ratePlan, 1);
        var rateWatch = System.Diagnostics.Stopwatch.StartNew();
        rateRun.Start(new LiveBatchHost(client, () => client, revision));
        await rateRun.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        rateWatch.Stop();
        Check(rateRun.Rows[0].State == ManagedFileState.Succeeded,
            $"marked 429 backed off and succeeded ({rateRun.Rows[0].State}: {rateRun.Rows[0].Error})");
        int ratePosts = ProxyCount(env, "POST", "/transfers");
        Check(ratePosts == 2, $"marked 429 retried once with the same id after the delay (posts={ratePosts})");
        Check(rateWatch.ElapsedMilliseconds >= 900, $"marked 429 waited for the server delay ({rateWatch.ElapsedMilliseconds} ms)");
        Info($"RATE429 posts={ratePosts} elapsedMs={rateWatch.ElapsedMilliseconds}");
        await ProxyCall(env, "reset", new { rules = true });
        Info($"UNKNOWN-500 posts={postsBeforeResume} unknownState={unknownRun.Rows[0].State}");
    }

    // ── Scenario 6: old daemon without managed capabilities ────────────────────

    private static async Task OldCapability(LiveEnv env, DaemonClient client, SharedHostRoute routeA, Guid revision,
        string daemonInstance)
    {
        var health = await client.Get<JsonElement>("health", CancellationToken.None);
        var node = JsonNode.Parse(health.GetRawText())!.AsObject();
        var capabilities = node["capabilities"]!.AsArray()
            .Select(item => item!.GetValue<string>())
            .Where(item => item is not ("sftp.managed_transfers" or "sftp.managed_exchange" or "sftp.mkdir_exclusive"))
            .ToArray();
        var replacement = new JsonArray(capabilities.Select(item => (JsonNode)JsonValue.Create(item)!).ToArray());
        node["capabilities"] = replacement;
        string stripped = node.ToJsonString();
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            ["/health"] = new { mode = "respond", status = 200, body = stripped, content_type = "application/json" }
        } });
        DaemonClient? oldClient = null;
        try
        {
            oldClient = await DaemonClient.Discover(Path.Combine(env.Package, "tools"), CancellationToken.None,
                allowStart: false);
            Check(!oldClient.Supports("sftp.managed_transfers") && !oldClient.Supports("sftp.managed_exchange") &&
                !oldClient.Supports("sftp.mkdir_exclusive"),
                "old-capability probe hides managed transfers, exchange and exclusive mkdir");
            var oldPlanner = new LivePlannerApi(oldClient, revision);
            string root = Path.Combine(env.Work, "old-" + NewToken());
            Directory.CreateDirectory(Path.Combine(root, "tree"));
            WritePayload(Path.Combine(root, "one.bin"), 32, 1);
            WritePayload(Path.Combine(root, "tree", "child.bin"), 32, 2);
            string errorText = "";
            try
            {
                await ManagedFilePlanner.BuildAsync(oldPlanner, new ManagedFileBatchSource(ManagedFileEndpoint.Local,
                    root, [new TerminalFileEntry("tree", "directory", null, null)], revision, daemonInstance),
                    ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
            }
            catch (IOException error) { errorText = error.Message; }
            Check(errorText.Contains("并行创建目录"),
                $"old daemon refuses directory planning with a clear reason ({errorText})");
        }
        finally
        {
            oldClient?.Dispose();
            await ProxyCall(env, "reset", new { rules = true });
            await client.Verify(CancellationToken.None);
        }
    }

    // ── Scenario 7: daemon restart boundary ────────────────────────────────────

    private static async Task DaemonRestart(LiveEnv env, DaemonClient client, SharedHostRoute routeA, Guid revision,
        string daemonInstance)
    {
        string token = NewToken();
        string name = $"restart-{token}.bin";
        string localRoot = Path.Combine(env.Work, "restart-" + token);
        WritePayload(Path.Combine(localRoot, name), 2 * 1024 * 1024, 919);
        var plan = await ReviewedPlan(new LivePlannerApi(client, revision),
            new ManagedFileBatchSource(ManagedFileEndpoint.Local, localRoot,
                [new TerminalFileEntry(name, "regular", 2UL * 1024 * 1024, null)], revision, daemonInstance),
            ManagedFileEndpoint.Remote(routeA), env.RemoteRoot, CancellationToken.None);
        await ProxyCall(env, "reset", new { rules = true });
        var host = new LiveBatchHost(client, () => env.CurrentClient, revision);
        var run = new ManagedFileBatchRun(plan, 1);
        run.Start(host);
        var row = run.Rows[0];
        await WaitUntil(() => row.State == ManagedFileState.Running && (row.Transfer?.Bytes ?? 0) > 30_000, 15000,
            "restart fixture transfer running");
        int postsBefore = ProxyCount(env, "POST", "/transfers");
        int oldPid = client.Pid;
        var stop = await RunCli(env, env.RealDaemonAddr, "daemon", "stop");
        if (IsAlive(oldPid))
        {
            try
            {
                using var process = System.Diagnostics.Process.GetProcessById(oldPid);
                process.Kill(true);
                process.WaitForExit(5000);
            }
            catch (Exception) { }
        }
        var start = await RunCli(env, env.RealDaemonAddr, "daemon", "start");
        if (start.ExitCode != 0) throw new IOException($"daemon restart failed: {start.Output}");
        DaemonClient newClient = client;
        var deadline = DateTime.UtcNow.AddSeconds(25);
        while (DateTime.UtcNow < deadline)
        {
            try
            {
                newClient = await DaemonClient.Discover(Path.Combine(env.Package, "tools"), CancellationToken.None);
                if (newClient.Pid != oldPid) break;
                newClient.Dispose();
                newClient = client;
                await Task.Delay(200);
            }
            catch (Exception) { await Task.Delay(200); }
        }
        Check(newClient.Pid != oldPid, $"daemon restarted with a new instance (old pid {oldPid}, new pid {newClient.Pid})");
        env.CurrentClient = newClient;
        await run.Execution.WaitAsync(TimeSpan.FromSeconds(20));
        Check(row.State == ManagedFileState.Unknown,
            $"running row became unknown after the daemon instance changed ({row.State}: {row.Error})");
        Check(row.Error != null && (row.Error.Contains("服务实例已变化") || row.Error.Contains("结果待确认")),
            $"row reports the restart boundary honestly ({row.Error})");
        Check(!run.CanContinue, "restart-unknown row is not auto-continued");
        bool oldRecordGone = false;
        try
        {
            await newClient.TransferStatus(row.Id, CancellationToken.None);
        }
        catch (DaemonApiException error) when (error.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            oldRecordGone = true;
        }
        catch (Exception) { }
        Check(oldRecordGone, "new daemon has no record of the old transfer id (old staging is not claimed recoverable)");
        await run.ReconcileAsync(host);
        Check(row.State == ManagedFileState.Unknown, "reconcile on the replaced instance leaves the row unknown");
        int postsAfter = ProxyCount(env, "POST", "/transfers");
        Check(postsAfter == postsBefore, $"restart did not resend the start request (postsBefore={postsBefore}, postsAfter={postsAfter})");
        Info($"RESTART oldPid={oldPid} newPid={newClient.Pid} postsBefore={postsBefore} postsAfter={postsAfter} state={row.State}");
        client.Dispose();
    }

    private static bool IsAlive(int pid)
    {
        try { using var process = System.Diagnostics.Process.GetProcessById(pid); return !process.HasExited; }
        catch (Exception) { return false; }
    }

    private static async Task SameHostCopy(LiveEnv env, DaemonClient client, SharedHostRoute routeA,
        SharedHostRoute routeB, Guid revision, string daemonInstance)
    {
        var ct = CancellationToken.None;
        string name = "b10-" + NewToken();
        string root = $"{env.RemoteRoot}/{name}";
        string from = $"{root}/from";
        string to = $"{root}/to";
        string other = $"{env.RemoteRoot}/{name}-other";
        var planner = new LivePlannerApi(client, revision);
        var origin = ManagedFileEndpoint.Remote(routeA);
        var peer = ManagedFileEndpoint.Remote(routeB);

        string local = Path.Combine(env.Work, name);
        var names = new[] { "keep.txt", "skip.txt", "replace.txt", "tree" };
        Directory.CreateDirectory(Path.Combine(local, "tree", "empty"));
        foreach (var file in names.Take(3)) File.WriteAllText(Path.Combine(local, file), $"new content {file}");
        File.WriteAllText(Path.Combine(local, "tree", "child.txt"), "nested content");
        await client.MkdirExclusive(env.HostA, root, ct);
        await client.MkdirExclusive(env.HostA, from, ct);
        await client.MkdirExclusive(env.HostA, to, ct);
        await client.MkdirExclusive(env.HostA, to + "/tree", ct);
        await client.MkdirExclusive(env.HostB, other, ct);

        var upload = new ManagedFileBatchSource(ManagedFileEndpoint.Local, local,
            WindowsTerminalFiles.List(local).Entries, revision, daemonInstance);
        var seeded = await ReviewedPlan(planner, upload, origin, from, ct);
        var (seed, _) = await RunAndSample(client, seeded, 2, new LiveBatchHost(client, () => client, revision));
        Check(seed.Rows.All(row => row.State == ManagedFileState.Succeeded), "bound local-to-SSH seeding succeeded");
        foreach (var file in names.Take(3))
            await UploadOne(env, client, routeA, revision, daemonInstance, to, file, Encoding.UTF8.GetBytes($"old {file}"));
        string keepHash = await RemoteSha256(client, env.HostA, to + "/keep.txt");
        string skipHash = await RemoteSha256(client, env.HostA, to + "/skip.txt");
        string beforeOverwrite = await RemoteSha256(client, env.HostA, to + "/replace.txt");

        var files = await client.ListRemoteTerminalFiles(env.HostA, from, ct, routeA.Expectation);
        var source = new ManagedFileBatchSource(origin, files.Path, files.Entries, revision, daemonInstance);
        int starts = ProxyCount(env, "POST", "/transfers");
        int mkdirs = ProxyCount(env, "POST", "/sftp/mkdir");
        async Task Refused(string destination, string reason)
        {
            try { await ManagedFilePlanner.BuildAsync(planner, source, origin, destination, ct); }
            catch (IOException error) when (error.Message.Contains(reason, StringComparison.Ordinal))
            {
                Check(true, $"same-host read-only rejection {destination}: {reason}");
                return;
            }
            Check(false, $"same-host rejection missing {reason} for {destination}");
        }
        await Refused(from + "/../from", "同一个目录");
        await Refused(from + "/tree/empty", "自身或其子目录");

        var draft = await ManagedFilePlanner.BuildAsync(planner, source, origin, to, ct);
        Check(draft.Preview!.Conflicts.Length == 3 && draft.Preview.Steps.Any(step => step.ReusedDirectory) &&
            draft.Directories.SequenceEqual([to + "/tree/empty"]), "same-host preview reports three conflicts, reuses directory and includes empty child");
        Check(ProxyCount(env, "POST", "/transfers") == starts && ProxyCount(env, "POST", "/sftp/mkdir") == mkdirs &&
            !await RemoteStat(client, env.HostA, to + "/tree/empty"), "cancelled preview and rejections caused zero transfer and mkdir writes");

        var original = (await client.Hosts(ct)).Single(host => host.Name == env.HostA);
        var changed = original with { Port = (original.Port ?? 22) + 1 };
        await client.SaveHost(original, changed, null, null, ct);
        try
        {
            bool rejected = false;
            try { await ManagedFilePlanner.ConfirmAsync(planner, draft, new Dictionary<int, ManagedConflictChoice>(), ct); }
            catch (IOException error) when (error.Message.Contains("配置已变化", StringComparison.Ordinal)) { rejected = true; }
            Check(rejected && ProxyCount(env, "POST", "/transfers") == starts &&
                ProxyCount(env, "POST", "/sftp/mkdir") == mkdirs, "changed route refused at confirmation without writes");
        }
        finally { await client.SaveHost(changed, original, null, null, ct); }

        var choices = draft.Preview.Conflicts.Select((conflict, index) => (conflict, index)).ToDictionary(
            row => row.index, row => row.conflict.RelativePath switch
            {
                "keep.txt" => ManagedConflictChoice.KeepBoth,
                "replace.txt" => ManagedConflictChoice.Replace,
                _ => ManagedConflictChoice.Skip
            });
        var plan = await ManagedFilePlanner.ConfirmAsync(planner, draft, choices, ct);
        Check(plan.Files.Length == 3 && plan.Files.All(file => file.Request.ExpectedRoutes?.Length == 1) &&
            plan.Files.Single(file => file.RelativePath == "replace.txt").Request.DirectoryCopy?.OverwriteHash == beforeOverwrite,
            "confirmation freezes three transfer IDs and an explicit versioned overwrite");
        string requestPath = "/transfers";
        await ProxyCall(env, "set", new { rules = new Dictionary<string, object>
        {
            [requestPath] = new { mode = "exact", method = "POST", times = 1 }
        }});
        var (run, _) = await RunAndSample(client, plan, 2, new LiveBatchHost(client, () => client, revision));
        Check(run.Rows.All(row => row.State == ManagedFileState.Succeeded), $"same-host queue finished after dropped start reply: {string.Join("; ", run.Rows.Select(row => $"{row.State}/{row.Error}"))}");
        Check(ProxyCount(env, "POST", requestPath) == starts + plan.Files.Length &&
            ProxyCount(env, "POST", "/sftp/mkdir") == mkdirs + 1,
            "one POST per confirmed ID, one empty-directory mkdir, no lost-reply replay");
        Check(await RemoteStat(client, env.HostA, to + "/tree/empty") &&
            await RemoteSha256(client, env.HostA, to + "/keep.txt") == keepHash &&
            await RemoteSha256(client, env.HostA, to + "/skip.txt") == skipHash,
            "empty directory created and original keep/skip files preserved");
        foreach (var file in plan.Files)
        {
            string hash = await RemoteSha256(client, env.HostA, file.Request.Path);
            string actual = await RemoteSha256(client, env.HostA, file.Request.DestinationPath!);
            var receipt = await client.TransferStatus(file.Id, ct);
            Check(hash == actual && receipt.Status == "succeeded" && receipt.TransferId == file.Id && receipt.Sha256 == hash,
                $"same-host receipt and destination SHA-256 match for {file.RelativePath}");
        }
        await ProxyCall(env, "reset", new { rules = true });

        var cross = await ReviewedPlan(planner, source, peer, other, ct);
        var (crossRun, _) = await RunAndSample(client, cross, 2, new LiveBatchHost(client, () => client, revision));
        Check(crossRun.Rows.All(row => row.State == ManagedFileState.Succeeded) &&
            cross.Files.All(file => file.Request.ExpectedRoutes?.Length == 2) &&
            await RemoteSha256(client, env.HostA, from + "/replace.txt") ==
                await RemoteSha256(client, env.HostB, other + "/replace.txt"),
            "cross-host exchange preserved distinct routes and content");
        string localTarget = Path.Combine(env.Work, name + "-download");
        Directory.CreateDirectory(localTarget);
        var download = await ReviewedPlan(planner, source, ManagedFileEndpoint.Local, localTarget, ct);
        var (downloadRun, _) = await RunAndSample(client, download, 2, new LiveBatchHost(client, () => client, revision));
        Check(downloadRun.Rows.All(row => row.State == ManagedFileState.Succeeded) &&
            File.Exists(Path.Combine(localTarget, "tree", "child.txt")) &&
            Sha256File(Path.Combine(localTarget, "replace.txt")) == await RemoteSha256(client, env.HostA, from + "/replace.txt"),
            "bound SSH-to-local download succeeded with canonical local paths");
    }
    private static async Task<int> Main(string[] args)
    {
        if (args.Length < 1) throw new ArgumentException("package directory required");
        string package = Path.GetFullPath(args[0]);
        string configDir = Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR")
            ?? throw new InvalidOperationException("AGENT2SSH_CONFIG_DIR missing");
        var env = new LiveEnv
        {
            Package = package,
            Work = Environment.GetEnvironmentVariable("LIVE_WORK") ?? Path.GetTempPath(),
            ConfigDir = configDir,
            EvidenceDir = Environment.GetEnvironmentVariable("LIVE_EVIDENCE") ?? "",
            HostA = Environment.GetEnvironmentVariable("LIVE_HOST_A") ?? "live-a",
            HostB = Environment.GetEnvironmentVariable("LIVE_HOST_B") ?? "live-b",
            RemoteRoot = Environment.GetEnvironmentVariable("LIVE_REMOTE_ROOT") ?? "/tmp",
            ProxyCtrl = Environment.GetEnvironmentVariable("LIVE_PROXY_CTRL")
                ?? throw new InvalidOperationException("LIVE_PROXY_CTRL missing"),
            RelayCtrlA = Environment.GetEnvironmentVariable("LIVE_RELAY_CTRL_A") ?? "",
            RelayCtrlB = Environment.GetEnvironmentVariable("LIVE_RELAY_CTRL_B")
                ?? throw new InvalidOperationException("LIVE_RELAY_CTRL_B missing"),
            RealDaemonAddr = Environment.GetEnvironmentVariable("LIVE_REAL_DAEMON_ADDR")
                ?? throw new InvalidOperationException("LIVE_REAL_DAEMON_ADDR missing"),
            Cli = Path.Combine(package, "tools", "agent2ssh.exe")
        };
        Directory.CreateDirectory(env.Work);
        var client = await DaemonClient.Discover(Path.Combine(package, "tools"), CancellationToken.None);
        env.CurrentClient = client;
        env.DaemonEndpoint = client.Endpoint;
        try
        {
            Info($"daemon pid={client.Pid} endpoint={client.Endpoint}");
            foreach (string capability in new[]
            {
                "sftp.managed_transfers", "sftp.managed_exchange", "sftp.mkdir_exclusive", "sftp.metadata",
                "sftp.file_ops", "sftp.transfer_receipts"
            })
                Check(client.Supports(capability), $"capability {capability} advertised");

            var hosts = await client.Hosts(CancellationToken.None);
            var proxies = await client.Proxies(CancellationToken.None);
            var routeA = SharedHostRoute.Create(env.HostA, hosts, proxies) ??
                throw new InvalidOperationException("host A route missing");
            var routeB = SharedHostRoute.Create(env.HostB, hosts, proxies) ??
                throw new InvalidOperationException("host B route missing");
            var revision = Guid.NewGuid();
            string daemonInstance = $"{client.Endpoint.AbsoluteUri.TrimEnd('/')}#pid={client.Pid}";

            if (args.Contains("--b10", StringComparer.Ordinal))
                await SameHostCopy(env, client, routeA, routeB, revision, daemonInstance);
            else
            {
                var uploaded = await ParallelUpload(env, client, routeA, revision, daemonInstance);
                await ParallelDownload(env, client, routeA, revision, daemonInstance, uploaded);
                await CrossHostCopy(env, client, routeA, routeB, revision, daemonInstance);
                await FaultCutAndResume(env, client, routeA, routeB, revision, daemonInstance);
                await ConcurrentLostReplies(env, client, routeA, revision, daemonInstance);
                await LostReplyAndUnknown(env, client, routeA, revision, daemonInstance);
                await OldCapability(env, client, routeA, revision, daemonInstance);
                await DaemonRestart(env, client, routeA, revision, daemonInstance);
            }

            if (!string.IsNullOrEmpty(env.EvidenceDir))
            {
                Directory.CreateDirectory(env.EvidenceDir);
                var record = new
                {
                    passed = Failures.Count == 0,
                    checks = Checks,
                    metrics = Metrics,
                    finished_at = DateTimeOffset.Now.ToString("O")
                };
                await File.WriteAllTextAsync(Path.Combine(env.EvidenceDir, "live-result.json"),
                    JsonSerializer.Serialize(record, new JsonSerializerOptions
                    {
                        WriteIndented = true,
                        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping
                    }));
            }
            if (Failures.Count > 0)
            {
                Console.WriteLine($"LIVE FAILURES {Failures.Count}: {string.Join(" | ", Failures)}");
                return 1;
            }
            Console.WriteLine("PASS ALL MANAGED FILE BATCH LIVE CHECKS");
            return 0;
        }
        finally
        {
            client.Dispose();
            if (!ReferenceEquals(env.CurrentClient, client)) env.CurrentClient.Dispose();
        }
    }
}
